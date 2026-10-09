//! VT feed for persist-path snapshot tests and AFL.
//!
//! Input is a mode byte, an optional scrollback extra byte, and a VT
//! payload. The mode selects primary history (regular scrollback), an
//! alt-screen TUI, or both — the same surfaces persist capture encodes.
//!
//! Regular scrollback is padded until at least one complete primary
//! history page exists. A TUI is `CSI ?1049h` plus the payload. Persist
//! restore flattens a captured alternate frame into primary; exiting alt
//! before encode captures primary only.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Terminal = @import("../Terminal.zig");
const TerminalStream = @import("../stream_terminal.zig").Stream;
const TerminalScreen = @import("../Screen.zig");
const TerminalPageList = @import("../PageList.zig");

const codec = @import("snapshot.zig");
const continuation = @import("continuation.zig");
const envelope = @import("envelope.zig");
const history = @import("history.zig");
const page = @import("page.zig");
const record = @import("record.zig");
const screen = @import("screen.zig");
const snapshot_terminal = @import("terminal.zig");
const checkpoint = @import("checkpoint.zig");

pub const header_len: usize = 1;

/// First payload byte that selects bytecode ops instead of raw VT.
/// US (0x1F) is almost unused as a leading payload byte in the evolved
/// snapshot corpus, so existing raw seeds keep their meaning.
pub const structured_marker: u8 = 0x1F;

pub const Mode = packed struct(u8) {
    cols_bits: u3 = 0,
    rows_bits: u2 = 0,
    exit_alt: bool = false,
    pad_scrollback: bool = false,
    enter_alt: bool = false,
};

pub fn modeFromByte(byte: u8) Mode {
    return @bitCast(byte);
}

pub fn cols(mode: Mode) u16 {
    // Wide enough that a standard page holds fewer rows, so padding can
    // complete a history page without printing thousands of lines.
    return 80 + @as(u16, mode.cols_bits) * 16;
}

pub fn rows(mode: Mode) u16 {
    return 16 + @as(u16, mode.rows_bits) * 4;
}

pub fn parse(input: []const u8) struct { Mode, u8, []const u8 } {
    if (input.len == 0) return .{ .{}, 0, &.{} };
    const mode = modeFromByte(input[0]);
    if (mode.pad_scrollback and input.len > 1) {
        return .{ mode, input[1], input[2..] };
    }
    return .{ mode, 0, input[1..] };
}

/// Print enough primary lines to finish `1 + extra%4` pages above the
/// viewport. One native page also holds the active area, so history PAGE
/// records only exist after that page is full.
pub fn scrollbackLineCount(term: *const Terminal, extra: u8) usize {
    const first = term.screens.active.pages.pages.first orelse return 32;
    const per_page: usize = first.capacity().rows;
    const pages: usize = 1 + extra % 4;
    return per_page * pages + term.rows + 1;
}

pub fn feed(
    term: *const Terminal,
    stream: *TerminalStream,
    mode: Mode,
    extra: u8,
    payload: []const u8,
) void {
    if (mode.pad_scrollback) padScrollback(stream, scrollbackLineCount(term, extra));
    if (mode.enter_alt) stream.nextSlice("\x1b[?1049h\x1b[2J\x1b[H");
    if (payload.len > 0 and payload[0] == structured_marker)
        applyVtOps(stream, payload[1..])
    else
        stream.nextSlice(payload);
    if (mode.enter_alt and mode.exit_alt) stream.nextSlice("\x1b[?1049l");
}

pub fn padScrollback(stream: *TerminalStream, n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 1) stream.nextSlice("scrollback line\r\n");
}

/// Emit VT from a compact opcode stream. Incomplete trailing ops are ignored.
///
///  0 raw n bytes (n=0 means min(16, remaining))
///  1 print one byte
///  2 CSI cursor (A/B/C/D/H/d/G)
///  3 SGR
///  4 OSC 8 hyperlink start/end
///  5 ED/EL including kitty scroll_complete (22)
///  6 DECSET/DECRST
///  7 REP
///  8 CUP
///  9 DECSTBM
/// 10 IL/DL/ICH/DCH
/// 11 Kitty APC
/// 12 OSC 52/133/5522
/// 13 DCS / incomplete CSI
/// 14 C1 byte
/// 15 CR/LF/TAB/BS
pub fn applyVtOps(stream: *TerminalStream, ops: []const u8) void {
    var i: usize = 0;
    var buf: [96]u8 = undefined;
    while (i < ops.len) {
        const op = ops[i] & 0x0f;
        i += 1;
        switch (op) {
            0 => {
                const narg = take(ops, &i, 1) orelse return;
                var n: usize = narg[0];
                if (n == 0) n = 16;
                n = @min(n, ops.len - i);
                stream.nextSlice(ops[i..][0..n]);
                i += n;
            },
            1 => {
                const args = take(ops, &i, 1) orelse return;
                const ch: u8 = if (args[0] < 0x20) 'x' else args[0];
                stream.nextSlice(&.{ch});
            },
            2 => {
                const args = take(ops, &i, 1) orelse return;
                const cmds = [_]u8{ 'A', 'B', 'C', 'D', 'H', 'd', 'G' };
                const cmd = cmds[args[0] % cmds.len];
                const n: u16 = 1 + @as(u16, args[0]);
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d}{c}", .{ n, cmd }) catch continue;
                stream.nextSlice(slice);
            },
            3 => {
                const args = take(ops, &i, 1) orelse return;
                const f = args[0];
                if (f == 0) {
                    stream.nextSlice("\x1b[0m");
                    continue;
                }
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d};{d};38;5;{d};48;5;{d}m", .{
                    @as(u8, if (f & 1 != 0) 1 else 22),
                    @as(u8, if (f & 2 != 0) 3 else 23),
                    f,
                    255 -% f,
                }) catch continue;
                stream.nextSlice(slice);
            },
            4 => {
                const args = take(ops, &i, 1) orelse return;
                if (args[0] == 0) {
                    stream.nextSlice("\x1b]8;;\x1b\\");
                } else if (args[0] & 1 != 0) {
                    stream.nextSlice("\x1b]8;id=fuzz;https://example.invalid/session\x07");
                } else {
                    stream.nextSlice("\x1b]8;;https://example.invalid\x07");
                }
            },
            5 => {
                const args = take(ops, &i, 1) orelse return;
                const cmds = [_]u8{ 'J', 'K' };
                const params = [_]u8{ 0, 1, 2, 3, 22 };
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d}{c}", .{
                    params[args[0] % params.len],
                    cmds[(args[0] >> 4) % cmds.len],
                }) catch continue;
                stream.nextSlice(slice);
            },
            6 => {
                const args = take(ops, &i, 1) orelse return;
                const modes = [_]u16{ 1049, 25, 7, 6, 47, 1047, 1048, 2026, 2027, 2004, 1000, 1002, 1003, 1006 };
                const n = modes[args[0] % modes.len];
                const flag: u8 = if (args[0] & 16 != 0) 'l' else 'h';
                const slice = std.fmt.bufPrint(&buf, "\x1b[?{d}{c}", .{ n, flag }) catch continue;
                stream.nextSlice(slice);
            },
            7 => {
                const args = take(ops, &i, 2) orelse return;
                const n: u16 = 1 + @as(u16, args[0]) + (@as(u16, args[1] % 8) * 256);
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d}b", .{n}) catch continue;
                stream.nextSlice(slice);
            },
            8 => {
                const args = take(ops, &i, 2) orelse return;
                const slice = std.fmt.bufPrint(
                    &buf,
                    "\x1b[{d};{d}H",
                    .{ 1 + args[0] % 50, 1 + args[1] % 80 },
                ) catch continue;
                stream.nextSlice(slice);
            },
            9 => {
                const args = take(ops, &i, 2) orelse return;
                const top = 1 + args[0] % 20;
                const bot = top + 1 + args[1] % 20;
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d};{d}r", .{ top, bot }) catch continue;
                stream.nextSlice(slice);
            },
            10 => {
                const args = take(ops, &i, 1) orelse return;
                const cmds = [_]u8{ 'L', 'M', '@', 'P' };
                const slice = std.fmt.bufPrint(&buf, "\x1b[{d}{c}", .{
                    1 + args[0] % 8,
                    cmds[args[0] % cmds.len],
                }) catch continue;
                stream.nextSlice(slice);
            },
            11 => {
                const args = take(ops, &i, 1) orelse return;
                const templates = [_][]const u8{
                    "\x1b_Ga=p,i=1;\x1b\\",
                    "\x1b_G;=\x1b_G_G;t\x1b\\",
                    "\x1b_Ga=t,f=24,s=1,v=1,m=1;AAAA\x1b\\",
                    "\x1b_Ga=q,s=1,v=1,t=d;\x1b\\",
                };
                stream.nextSlice(templates[args[0] % templates.len]);
            },
            12 => {
                const args = take(ops, &i, 1) orelse return;
                const templates = [_][]const u8{
                    "\x1b]52;c;AGhlbGxv\x07",
                    "\x1b]133;A\x07",
                    "\x1b]133;C\x07",
                    "\x1b]5522;type=read\x07",
                    "\x1b]8;;https://example.invalid/x\x07",
                };
                stream.nextSlice(templates[args[0] % templates.len]);
            },
            13 => {
                const args = take(ops, &i, 1) orelse return;
                const templates = [_][]const u8{
                    "\x1bP+q544e\x1b\\",
                    "\x1bP$qm\x1b\\",
                    "\x1b[",
                    "\x1b]",
                    "\x1b",
                };
                stream.nextSlice(templates[args[0] % templates.len]);
            },
            14 => {
                const args = take(ops, &i, 1) orelse return;
                stream.nextSlice(&.{0x80 +% (args[0] % 32)});
            },
            15 => {
                const args = take(ops, &i, 1) orelse return;
                const templates = [_][]const u8{ "\r", "\n", "\t", "\x08", "\r\n" };
                stream.nextSlice(templates[args[0] % templates.len]);
            },
            else => {},
        }
    }
}

fn take(ops: []const u8, i: *usize, n: usize) ?[]const u8 {
    if (i.* + n > ops.len) return null;
    const slice = ops[i.*..][0..n];
    i.* += n;
    return slice;
}

pub fn countHistoryPages(screen_ptr: *const TerminalScreen) usize {
    var n: usize = 0;
    var node = screen_ptr.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) n += 1;
    return n;
}

/// READY prefix: envelope, TERMINAL, SCREEN(s), CONTINUATION, READY.
pub fn encodeReady(alloc: Allocator, term: *const Terminal) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    var stream: record.Writer = .init(alloc, &output.writer);
    defer stream.deinit();

    try envelope.encode(stream.writer());
    try snapshot_terminal.encodePrimaryWithAlternate(term, &stream);
    const primary = term.screens.get(.primary) orelse term.screens.active;
    try screen.encode(primary, .primary, &stream);
    if (term.screens.active_key == .alternate) {
        if (term.screens.get(.alternate)) |alternate| {
            try screen.encode(alternate, .alternate, &stream);
        }
    }
    try continuation.encode(.ground, &stream);
    try checkpoint.encode(.ready, &stream);
    return output.toOwnedSlice();
}

/// Primary history as one GHOSTSNP HISTORY sequence (newest→oldest).
/// Empty when no complete history page exists.
pub fn encodeHistory(alloc: Allocator, screen_ptr: *const TerminalScreen) ![]u8 {
    var nodes: std.ArrayListUnmanaged(*TerminalPageList.List.Node) = .empty;
    defer nodes.deinit(alloc);

    var node = screen_ptr.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) {
        try nodes.append(alloc, current);
    }
    if (nodes.items.len == 0) return try alloc.dupe(u8, &.{});

    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    var stream: record.Writer = .init(alloc, &output.writer);
    defer stream.deinit();

    const header: history.Header = .{
        .key = .primary,
        .page_count = std.math.cast(u32, nodes.items.len) orelse
            return error.PageCountOverflow,
    };
    {
        const payload = stream.begin(.history);
        errdefer stream.cancel();
        try header.encode(payload);
        try stream.finish();
    }
    for (nodes.items) |current| {
        var preserved = try current.pagePreservingState(screen_ptr.alloc);
        defer preserved.deinit();
        try page.encode(preserved.page(), &stream);
    }
    return output.toOwnedSlice();
}

pub fn restoreReady(
    alloc: Allocator,
    io_: std.Io,
    bytes: []const u8,
) !codec.Decoded {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoder: codec.Decoder = .init(&reader);
    return decoder.ready(alloc, io_, .{
        .max_continuation_bytes = 1024 * 1024,
    }) catch return error.UnrestorableSnapshot;
}

/// Apply HISTORY sequences newest-batch-first; pages inside each sequence
/// stay newest→oldest. Limit errors stop the apply; other decode errors
/// are unrestorable.
pub fn restoreHistory(
    alloc: Allocator,
    bytes: []const u8,
    screen_ptr: *TerminalScreen,
) !void {
    if (bytes.len == 0) return;

    var starts: std.ArrayListUnmanaged(usize) = .empty;
    defer starts.deinit(alloc);
    var walk: std.Io.Reader = .fixed(bytes);
    while (walk.seek < bytes.len) {
        try starts.append(alloc, walk.seek);
        var decoder: history.Decoder = undefined;
        decoder.init(&walk) catch return error.UnrestorableSnapshot;
        for (0..decoder.header.page_count) |_| {
            page.discard(&walk) catch return error.UnrestorableSnapshot;
        }
    }

    var i = starts.items.len;
    while (i > 0) {
        i -= 1;
        var reader: std.Io.Reader = .fixed(bytes[starts.items[i]..]);
        var decoder: history.Decoder = undefined;
        decoder.init(&reader) catch return error.UnrestorableSnapshot;
        for (0..decoder.header.page_count) |_| {
            _ = history.decodePage(&reader, alloc, screen_ptr, .{}) catch |err| switch (err) {
                error.MaxSizeExceeded, error.MaxLinesExceeded => return,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.UnrestorableSnapshot,
            };
        }
    }
}

pub fn flattenAlternate(alloc: Allocator, term: *Terminal) !void {
    const alternate = term.screens.get(.alternate) orelse return;
    const primary = term.screens.get(.primary) orelse return;
    screen.append(primary, alternate) catch return error.UnrestorableSnapshot;
    term.screens.remove(alloc, .alternate);
}

/// Encode then restore the persist READY + history path.
/// Resource exhaustion is recoverable to the fuzz caller. Every other encode
/// or decode failure is an unrestorable persistence defect.
pub fn persistRoundtrip(
    alloc: Allocator,
    io_: std.Io,
    term: *const Terminal,
) error{ UnrestorableSnapshot, OutOfMemory }!void {
    const ready = encodeReady(alloc, term) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnrestorableSnapshot,
    };
    defer alloc.free(ready);

    var decoded = restoreReady(alloc, io_, ready) catch
        return error.UnrestorableSnapshot;
    defer decoded.deinit(alloc);

    var restored = decoded.toOwned();
    defer restored.deinit(alloc);

    const primary = term.screens.get(.primary) orelse term.screens.active;
    const history_bytes = encodeHistory(alloc, primary) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnrestorableSnapshot,
    };
    defer alloc.free(history_bytes);
    try restoreHistory(
        alloc,
        history_bytes,
        restored.screens.get(.primary) orelse restored.screens.active,
    );
    try flattenAlternate(alloc, &restored);
}

test "persistRoundtrip propagates READY and history allocation failures" {
    const testing = std.testing;
    var term = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 16,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();
    padScrollback(&stream, scrollbackLineCount(&term, 0));

    var baseline = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    const baseline_alloc = baseline.allocator();
    const ready = try encodeReady(baseline_alloc, &term);
    defer baseline_alloc.free(ready);
    var decoded = try restoreReady(baseline_alloc, testing.io, ready);
    defer decoded.deinit(baseline_alloc);
    var restored = decoded.toOwned();
    defer restored.deinit(baseline_alloc);

    // The next allocation is the first allocation in encodeHistory.
    const history_fail_index = baseline.alloc_index;
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const history_bytes = try encodeHistory(baseline_alloc, primary);
    defer baseline_alloc.free(history_bytes);
    try testing.expect(history_bytes.len > 0);

    // Writer allocation failures surface from encodeReady as WriteFailed, so
    // the public roundtrip contract reports them as an unrestorable snapshot.
    var ready_failure = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });
    try testing.expectError(
        error.UnrestorableSnapshot,
        persistRoundtrip(ready_failure.allocator(), testing.io, &term),
    );
    try testing.expect(ready_failure.has_induced_failure);

    var history_failure = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = history_fail_index,
    });
    try testing.expectError(
        error.OutOfMemory,
        persistRoundtrip(history_failure.allocator(), testing.io, &term),
    );
    try testing.expect(history_failure.has_induced_failure);
}

fn expectPersistRoundtrip(alloc: Allocator, io_: std.Io, term: *const Terminal) !void {
    const ready = try encodeReady(alloc, term);
    defer alloc.free(ready);
    var decoded = try restoreReady(alloc, io_, ready);
    defer decoded.deinit(alloc);
    var restored = decoded.toOwned();
    defer restored.deinit(alloc);
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const history_bytes = try encodeHistory(alloc, primary);
    defer alloc.free(history_bytes);
    try restoreHistory(
        alloc,
        history_bytes,
        restored.screens.get(.primary) orelse restored.screens.active,
    );
    try flattenAlternate(alloc, &restored);
}

test "vt_feed pad completes at least one history page" {
    const testing = std.testing;
    var term = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 16,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();

    const mode: Mode = .{ .pad_scrollback = true };
    feed(&term, &stream, mode, 0, "tail\r\n");
    try testing.expect(countHistoryPages(term.screens.get(.primary).?) >= 1);
    try expectPersistRoundtrip(testing.allocator, testing.io, &term);
}

fn feedFuzzInput(alloc: Allocator, io_: std.Io, input: []const u8) !void {
    const parsed = parse(input);
    const mode = parsed[0];
    const extra = parsed[1];
    const payload = parsed[2];
    var term = try Terminal.init(io_, alloc, .{
        .cols = cols(mode),
        .rows = rows(mode),
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    feed(&term, &stream, mode, extra, payload);
    try expectPersistRoundtrip(alloc, io_, &term);
}

test "vt_feed fuzz kitty padding-only APC does not overflow" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        @embedFile("testdata/fuzz-kitty-padding.bin"),
    );
}

test "vt_feed fuzz ED after SGR does not release a stale style id" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        @embedFile("testdata/fuzz-style-reload.bin"),
    );
}

test "vt_feed fuzz hyperlink after page grow keeps ref counts" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        @embedFile("testdata/fuzz-hyperlink-grow.bin"),
    );
}

test "vt_feed alt TUI is captured on the alternate screen" {
    const testing = std.testing;
    var term = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 16,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();

    const mode: Mode = .{ .enter_alt = true };
    feed(&term, &stream, mode, 0, "\x1b[7m MENU \x1b[0m\r\nitem\r\n");
    try testing.expectEqual(.alternate, term.screens.active_key);
    try expectPersistRoundtrip(testing.allocator, testing.io, &term);
}

test "vt_feed scrollback then TUI then exit returns to primary" {
    const testing = std.testing;
    var term = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 16,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();

    const mode: Mode = .{
        .pad_scrollback = true,
        .enter_alt = true,
        .exit_alt = true,
    };
    feed(&term, &stream, mode, 0, "tui body\r\n");
    try testing.expectEqual(.primary, term.screens.active_key);
    try testing.expect(countHistoryPages(term.screens.get(.primary).?) >= 1);
    try expectPersistRoundtrip(testing.allocator, testing.io, &term);
}

test "vt_feed scrollback then stay in TUI" {
    const testing = std.testing;
    var term = try Terminal.init(testing.io, testing.allocator, .{
        .cols = 80,
        .rows = 16,
        .max_scrollback_bytes = 4 * 1024 * 1024,
    });
    defer term.deinit(testing.allocator);
    var stream = term.vtStream();
    defer stream.deinit();

    const mode: Mode = .{ .pad_scrollback = true, .enter_alt = true };
    feed(&term, &stream, mode, 0, "\x1b[Hvim-like\r\n");
    try testing.expectEqual(.alternate, term.screens.active_key);
    try testing.expect(countHistoryPages(term.screens.get(.primary).?) >= 1);
    try expectPersistRoundtrip(testing.allocator, testing.io, &term);
}

test "vt_feed structured marker emits OSC8 SGR and persist roundtrips" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        &.{
            0, // mode: primary, no pad
            structured_marker,
            1, 'A', // print A so REP has a base
            4, 2, // OSC 8 start
            3, 3, // SGR
            1, 'x',
            5, 2, // ED 2
            4, 0, // OSC 8 end
        },
    );
}

test "vt_feed structured ED22 after REP persist roundtrips" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        &.{
            0,
            structured_marker,
            1,
            'A',
            7, 20, 0, // REP ~21
            4, 1, // OSC 8 explicit id
            2, 11, // CUU
            5, 4, // ED 22 (params[4] == 22)
            1, 'B',
            4, 0,
        },
    );
}

test "vt_feed structured kitty APC persist roundtrips" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        &.{
            0,
            structured_marker,
            11, 1, // nested _G padding template
            11, 0,
        },
    );
}

test "vt_feed structured CSI param 255 does not overflow" {
    const testing = std.testing;
    try feedFuzzInput(
        testing.allocator,
        testing.io,
        @embedFile("testdata/fuzz-vt-ops-csi-overflow.bin"),
    );
}

test "vt_feed structured random ops persist roundtrip" {
    const testing = std.testing;
    var prng = std.Random.DefaultPrng.init(0x76746664);
    var buf: [80]u8 = undefined;
    var case: usize = 0;
    while (case < 32) : (case += 1) {
        prng.fill(&buf);
        buf[0] = 0; // mode
        buf[1] = structured_marker;
        try feedFuzzInput(testing.allocator, testing.io, &buf);
    }
}
