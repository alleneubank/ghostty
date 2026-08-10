//! Session-directory persistence for terminal scrollback.
//!
//! On-disk layout (GHOSTSNP codec + product store):
//!
//! ```text
//! …/ghostty/session/{session_id}/
//!   manifest          # exact-size tiny binary: version, generation, dims, file fingerprints, timestamp
//!   ready.gsnp        # envelope…TERMINAL…SCREEN…CONTINUATION…READY (atomic rename)
//!   history.primary   # append-only PAGE records, oldest→newest
//! ```
//!
//! Capture uses upstream `terminal.snapshot` record codecs only (no private
//! cell packing). Steady-state appends encode only new complete history
//! pages via `page.encode` + `pagePreservingState`. Active/terminal state is
//! rewritten as a READY prefix on its own interval.
//!
//! Requirements and decisions: `src/termio/SPEC.md`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const terminalpkg = @import("../terminal/main.zig");
const snapshot = terminalpkg.snapshot;
const Terminal = terminalpkg.Terminal;
const Screen = terminalpkg.Screen;
const ScreenKey = terminalpkg.ScreenSet.Key;

const global = @import("../global.zig");

extern "c" fn setenv(name: ?[*:0]const u8, value: ?[*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: ?[*:0]const u8) c_int;

const log = std.log.scoped(.persisted_scrollback);

fn ioContext() std.Io {
    return if (@import("builtin").is_test) std.testing.io else global.io();
}

fn wallClockSeconds() i64 {
    var tv: std.c.timeval = undefined;
    _ = std.c.gettimeofday(&tv, null);
    return @intCast(tv.sec);
}

fn envGet(key: [*:0]const u8) ?[:0]const u8 {
    const value = std.c.getenv(key) orelse return null;
    return std.mem.span(value);
}

pub const default_stale_session_retention_days: u32 = 7;
pub const max_stale_session_retention_days: u32 = 365;
pub const stale_session_retention_seconds: i64 = retentionSecondsFromDays(default_stale_session_retention_days);
pub const stale_session_cleanup_interval_ms: u64 = 60 * 60 * 1000;
const stale_session_close_cleanup_min_interval_seconds: i64 = 5 * 60;
const write_telemetry_report_interval_seconds: i64 = 60;

var stale_session_cleanup_running: std.atomic.Value(bool) = .init(false);
var stale_session_close_cleanup_last_timestamp: std.atomic.Value(i64) = .init(0);
var write_telemetry_bytes: std.atomic.Value(u64) = .init(0);
var write_telemetry_last_report_timestamp: std.atomic.Value(i64) = .init(0);
var write_telemetry_active_sessions: std.atomic.Value(usize) = .init(0);

/// Product session-store layout version. Independent of GHOSTSNP wire version
/// inside `ready.gsnp` / PAGE records. Fail-closed exact match only.
pub const store_version: u16 = 1;

/// Manifest magic for the GHOSTSNP-backed session store. Mismatch ⇒ reject.
const magic_manifest = "GSSM";
const Digest = snapshot.record.PrefixDigest;
const manifest_size: usize = 4 + 2 + 8 + 2 + 2 + 4 + 8 + 8 + @sizeOf(Digest) + 8 + @sizeOf(Digest);

pub const file_ready = "ready.gsnp";
pub const file_history_primary = "history.primary";
pub const file_manifest = "manifest";

pub const ready_file_max_size: usize = 64 * 1024 * 1024;

pub fn retentionSecondsFromDays(days: u32) i64 {
    const clamped_days: i64 = @intCast(@min(days, max_stale_session_retention_days));
    return clamped_days * 24 * 60 * 60;
}

pub const Limits = struct {
    /// Cap for the primary history PAGE log file only.
    history: usize,
    ready: usize = ready_file_max_size,
};

pub const Manifest = struct {
    generation: u64 = 0,
    cols: u16 = 0,
    rows: u16 = 0,
    history_pages_primary: u32 = 0,
    timestamp: i64 = 0,
    ready_size: u64 = 0,
    ready_digest: Digest = std.mem.zeroes(Digest),
    history_size: u64 = 0,
    history_digest: Digest = std.mem.zeroes(Digest),

    fn encode(self: Manifest, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(magic_manifest);
        try writer.writeInt(u16, store_version, .little);
        try writer.writeInt(u64, self.generation, .little);
        try writer.writeInt(u16, self.cols, .little);
        try writer.writeInt(u16, self.rows, .little);
        try writer.writeInt(u32, self.history_pages_primary, .little);
        try writer.writeInt(u64, @bitCast(self.timestamp), .little);
        try writer.writeInt(u64, self.ready_size, .little);
        try writer.writeAll(&self.ready_digest);
        try writer.writeInt(u64, self.history_size, .little);
        try writer.writeAll(&self.history_digest);
    }

    fn decode(reader: *std.Io.Reader) !Manifest {
        if (reader.bufferedLen() != manifest_size) return error.InvalidManifest;
        var magic_buf: [4]u8 = undefined;
        try reader.readSliceAll(&magic_buf);
        if (!std.mem.eql(u8, &magic_buf, magic_manifest)) return error.InvalidManifest;
        const version = try readInt(reader, u16);
        if (version != store_version) return error.UnsupportedStoreVersion;
        return .{
            .generation = try readInt(reader, u64),
            .cols = try readInt(reader, u16),
            .rows = try readInt(reader, u16),
            .history_pages_primary = try readInt(reader, u32),
            .timestamp = @bitCast(try readInt(reader, u64)),
            .ready_size = try readInt(reader, u64),
            .ready_digest = try readDigest(reader),
            .history_size = try readInt(reader, u64),
            .history_digest = try readDigest(reader),
        };
    }
};

const FileFingerprint = struct {
    size: u64,
    digest: Digest,
};

fn digestBytes(bytes: []const u8) Digest {
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update(bytes);
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn emptyFingerprint() FileFingerprint {
    return .{ .size = 0, .digest = digestBytes(&.{}) };
}

fn readInt(reader: *std.Io.Reader, comptime T: type) std.Io.Reader.Error!T {
    var buf: [@sizeOf(T)]u8 = undefined;
    try reader.readSliceAll(&buf);
    return std.mem.readInt(T, &buf, .little);
}

fn readDigest(reader: *std.Io.Reader) std.Io.Reader.Error!Digest {
    var digest: Digest = undefined;
    try reader.readSliceAll(&digest);
    return digest;
}

/// How to update one history PAGE log.
pub const HistoryWrite = union(enum) {
    none,
    /// Concatenated PAGE records to append (oldest→newest within the batch).
    append: []const u8,
    /// Full file replacement (oldest→newest).
    replace: []const u8,

    pub fn deinit(self: HistoryWrite, alloc: Allocator) void {
        switch (self) {
            .none => {},
            .append, .replace => |bytes| alloc.free(bytes),
        }
    }
};

/// Pre-serialized capture ready for `publish`.
pub const Capture = struct {
    manifest: Manifest,
    /// When non-null, atomically replace `ready.gsnp`.
    ready: ?[]const u8 = null,
    history_primary: HistoryWrite = .none,

    pub fn deinit(self: *Capture, alloc: Allocator) void {
        if (self.ready) |bytes| alloc.free(bytes);
        self.history_primary.deinit(alloc);
        self.* = undefined;
    }
};

pub const PublishProgress = struct {
    manifest_written: bool = false,
    ready_written: bool = false,
    history_primary_written: bool = false,
    history_primary_size_after: u64 = 0,
};

/// Bytes loaded from a session directory for restore.
pub const Loaded = struct {
    manifest: Manifest,
    ready_bytes: []u8,
    history_primary: []u8,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        alloc.free(self.ready_bytes);
        alloc.free(self.history_primary);
        self.* = undefined;
    }
};

/// Live session-id registry for stale-dir GC. Count is kept in sync for
/// telemetry; the id list is the authority for which dirs must not be deleted.
var registered_sessions_mu: std.Io.Mutex = .init;
var registered_session_ids: std.ArrayListUnmanaged([]u8) = .empty;

pub fn registerActiveSessionId(session_id: []const u8) Allocator.Error!void {
    const gpa = std.heap.page_allocator;
    const copy = try gpa.dupe(u8, session_id);
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    registered_session_ids.append(gpa, copy) catch {
        gpa.free(copy);
        return error.OutOfMemory;
    };
    _ = write_telemetry_active_sessions.fetchAdd(1, .monotonic);
}

pub fn unregisterActiveSessionId(session_id: []const u8) void {
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    var removed = false;
    var i: usize = registered_session_ids.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, registered_session_ids.items[i], session_id)) {
            const removed_copy = registered_session_ids.swapRemove(i);
            std.heap.page_allocator.free(removed_copy);
            removed = true;
            break;
        }
    }
    if (!removed) return;
    const previous = write_telemetry_active_sessions.fetchSub(1, .monotonic);
    if (previous == 0) write_telemetry_active_sessions.store(0, .monotonic);
}

/// Caller owns the returned slice and each inner string (`alloc`).
pub fn snapshotRegisteredSessionIds(alloc: Allocator) Allocator.Error![]const []const u8 {
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |s| alloc.free(s);
        out.deinit(alloc);
    }
    try out.ensureTotalCapacity(alloc, registered_session_ids.items.len);
    for (registered_session_ids.items) |sid| {
        const copy = try alloc.dupe(u8, sid);
        out.appendAssumeCapacity(copy);
    }
    return try out.toOwnedSlice(alloc);
}

pub fn freeSessionIdSnapshot(alloc: Allocator, ids: []const []const u8) void {
    for (ids) |sid| alloc.free(sid);
    alloc.free(ids);
}

fn recordWriteTelemetry(bytes: usize) void {
    _ = write_telemetry_bytes.fetchAdd(bytes, .monotonic);
    const now = wallClockSeconds();
    const last = write_telemetry_last_report_timestamp.load(.monotonic);
    if (now - last < write_telemetry_report_interval_seconds) return;
    if (write_telemetry_last_report_timestamp.cmpxchgStrong(last, now, .monotonic, .monotonic) != null)
        return;
    const total = write_telemetry_bytes.swap(0, .monotonic);
    log.debug(
        "write rate total_bytes_per_minute={} sessions_active={}",
        .{ total, write_telemetry_active_sessions.load(.monotonic) },
    );
}

// ── Encode (upstream snapshot records) ─────────────────────────────────

/// Count complete history pages older than the active-area top page.
pub fn countHistoryPages(screen: *const Screen) usize {
    var count: usize = 0;
    var node = screen.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) count += 1;
    return count;
}

/// Encode the READY prefix with the primary screen and any captured alternate
/// screen. Alternate content is flattened into primary scrollback by restore;
/// it is not resumed as an active TUI surface.
pub fn encodeReady(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();

    var stream: snapshot.record.Writer = .init(alloc, &output.writer);
    defer stream.deinit();

    try snapshot.envelope.encode(stream.writer());
    try snapshot.terminal.encodePrimaryWithAlternate(term, &stream);

    const primary = term.screens.get(.primary) orelse term.screens.active;
    try snapshot.screen.encode(primary, .primary, &stream);
    if (term.screens.active_key == .alternate) {
        if (term.screens.get(.alternate)) |alternate| {
            try snapshot.screen.encode(alternate, .alternate, &stream);
        }
    }

    try snapshot.continuation.encode(continuation, &stream);
    try snapshot.checkpoint.encode(.ready, &stream);

    return try output.toOwnedSlice();
}

/// Encode `take` newest history pages as concatenated PAGE records
/// (oldest→newest within the batch). Uses `pagePreservingState`.
pub fn encodeHistoryPagesAppend(
    alloc: Allocator,
    screen: *const Screen,
    take: usize,
) ![]u8 {
    if (take == 0) return try alloc.dupe(u8, &.{});

    // Collect newest `take` nodes (index 0 = newest).
    var nodes: std.ArrayListUnmanaged(*terminalpkg.PageList.List.Node) = .empty;
    defer nodes.deinit(alloc);

    var node: ?*terminalpkg.PageList.List.Node = screen.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) {
        if (nodes.items.len >= take) break;
        try nodes.append(alloc, current);
    }
    if (nodes.items.len == 0) return try alloc.dupe(u8, &.{});

    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    var stream: snapshot.record.Writer = .init(alloc, &output.writer);
    defer stream.deinit();

    // Encode oldest-of-batch first so the file is oldest→newest.
    var i = nodes.items.len;
    while (i > 0) {
        i -= 1;
        var preserved = try nodes.items[i].pagePreservingState(screen.alloc);
        defer preserved.deinit();
        try snapshot.page.encode(preserved.page(), &stream);
    }

    return try output.toOwnedSlice();
}

/// Encode all history pages oldest→newest (full rewrite).
pub fn encodeHistoryPagesAll(
    alloc: Allocator,
    screen: *const Screen,
) ![]u8 {
    return encodeHistoryPagesAppend(alloc, screen, countHistoryPages(screen));
}

pub const EncodedHistory = struct {
    bytes: []u8,
    pages: usize,
};

/// Encode the newest complete history pages that fit within `limit` bytes.
///
/// Page records are ordered oldest→newest in the returned file. The encoded
/// size is monotonic as older pages are added, so a bounded binary search
/// avoids repeatedly rewriting every candidate prefix.
pub fn encodeHistoryPagesUpToLimit(
    alloc: Allocator,
    screen: *const Screen,
    limit: usize,
) !EncodedHistory {
    const total_pages = countHistoryPages(screen);
    var best = try alloc.alloc(u8, 0);
    errdefer alloc.free(best);
    var best_pages: usize = 0;
    var low: usize = 0;
    var high: usize = total_pages;

    while (low < high) {
        const take = low + (high - low + 1) / 2;
        const candidate = try encodeHistoryPagesAppend(alloc, screen, take);
        if (candidate.len <= limit) {
            alloc.free(best);
            best = candidate;
            best_pages = take;
            low = take;
        } else {
            alloc.free(candidate);
            high = take - 1;
        }
    }

    return .{ .bytes = best, .pages = best_pages };
}

pub fn freeContinuation(alloc: Allocator, value: snapshot.Continuation) void {
    switch (value) {
        .ground => {},
        .bytes => |bytes| alloc.free(bytes),
    }
}

/// Read continuation bytes from a live stream writer callback.
/// On any failure returns `.ground` (valid empty continuation).
pub fn continuationFromWriter(
    alloc: Allocator,
    writeFn: *const fn (*anyopaque, *std.Io.Writer) anyerror!void,
    ctx: *anyopaque,
) snapshot.Continuation {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    writeFn(ctx, &buf.writer) catch return .ground;
    const bytes = buf.written();
    if (bytes.len == 0) return .ground;
    const owned = alloc.dupe(u8, bytes) catch return .ground;
    return .{ .bytes = owned };
}

// ── Publish / load ─────────────────────────────────────────────────────

pub fn publish(session_dir: []const u8, capture: Capture) !PublishProgress {
    var progress: PublishProgress = .{};
    try publishWithProgress(session_dir, capture, &progress);
    return progress;
}

pub fn publishWithProgress(
    session_dir: []const u8,
    capture: Capture,
    progress: *PublishProgress,
) !void {
    if (capture.ready) |ready| {
        if (ready.len > ready_file_max_size) {
            log.warn(
                "persisted scrollback: rejecting oversized ready file size={} cap={}",
                .{ ready.len, ready_file_max_size },
            );
            return error.ReadyTooLarge;
        }
    }

    try ensureSessionDir(session_dir);
    var dir = try openSessionDir(session_dir);
    defer dir.close(ioContext());

    var manifest = capture.manifest;

    // READY first so a mid-publish crash still leaves a renderable checkpoint;
    // in-memory watermarks advance only after the full publish succeeds. The
    // manifest fingerprints below make any such partial publish fail closed
    // instead of combining same-count files from different generations.
    if (capture.ready) |ready| {
        recordWriteTelemetry(try writeFileAtomic(&dir, file_ready, ready));
        progress.ready_written = true;
        manifest.ready_size = ready.len;
        manifest.ready_digest = digestBytes(ready);
    } else {
        const fingerprint = try fingerprintFile(&dir, file_ready);
        manifest.ready_size = fingerprint.size;
        manifest.ready_digest = fingerprint.digest;
    }

    try applyHistoryWrite(&dir, file_history_primary, capture.history_primary, progress);

    const history_fingerprint = fingerprintFile(&dir, file_history_primary) catch |err| switch (err) {
        error.FileNotFound => emptyFingerprint(),
        else => return err,
    };
    manifest.history_size = history_fingerprint.size;
    manifest.history_digest = history_fingerprint.digest;

    // Manifest last so a present generation implies READY/history were written.
    var man_buf: [manifest_size]u8 = undefined;
    var man_writer: std.Io.Writer = .fixed(&man_buf);
    try manifest.encode(&man_writer);
    recordWriteTelemetry(try writeFileAtomic(&dir, file_manifest, man_writer.buffered()));
    progress.manifest_written = true;
}

fn applyHistoryWrite(
    dir: *std.Io.Dir,
    name: []const u8,
    write: HistoryWrite,
    progress: *PublishProgress,
) !void {
    switch (write) {
        .none => {
            progress.history_primary_size_after = fileSize(dir, name) catch 0;
        },
        .replace => |bytes| {
            recordWriteTelemetry(try writeFileAtomic(dir, name, bytes));
            progress.history_primary_written = true;
            progress.history_primary_size_after = @intCast(bytes.len);
        },
        .append => |bytes| {
            if (bytes.len == 0) {
                progress.history_primary_size_after = fileSize(dir, name) catch 0;
                return;
            }
            const size_after = try appendFile(dir, name, bytes);
            recordWriteTelemetry(bytes.len);
            progress.history_primary_written = true;
            progress.history_primary_size_after = size_after;
        },
    }
}

pub fn load(
    alloc: Allocator,
    session_dir: []const u8,
    limits: Limits,
) !Loaded {
    var dir = try openSessionDir(session_dir);
    defer dir.close(ioContext());

    const man_bytes = try readFileCapped(alloc, &dir, file_manifest, 256);
    defer alloc.free(man_bytes);
    var man_reader: std.Io.Reader = .fixed(man_bytes);
    const manifest = try Manifest.decode(&man_reader);

    const ready_bytes = try readFileCapped(alloc, &dir, file_ready, limits.ready);
    errdefer alloc.free(ready_bytes);

    const ready_digest = digestBytes(ready_bytes);
    if (ready_bytes.len != manifest.ready_size or
        !std.mem.eql(u8, &ready_digest, &manifest.ready_digest))
    {
        return error.ReadyManifestMismatch;
    }

    const history_primary = readFileCapped(alloc, &dir, file_history_primary, limits.history) catch |err| switch (err) {
        error.FileNotFound => try alloc.alloc(u8, 0),
        else => return err,
    };
    errdefer alloc.free(history_primary);

    const history_digest = digestBytes(history_primary);
    if (history_primary.len != manifest.history_size or
        !std.mem.eql(u8, &history_digest, &manifest.history_digest))
    {
        return error.HistoryManifestMismatch;
    }

    const history_pages = try countHistoryPageRecords(history_primary);
    if (history_pages != manifest.history_pages_primary) {
        return error.HistoryManifestMismatch;
    }

    return .{
        .manifest = manifest,
        .ready_bytes = ready_bytes,
        .history_primary = history_primary,
    };
}

fn countHistoryPageRecords(bytes: []const u8) !u32 {
    var count: u32 = 0;
    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        try snapshot.page.discard(&reader);
        count = std.math.add(u32, count, 1) catch return error.HistoryPageCountOverflow;
    }
    return count;
}

/// Restore a Terminal from loaded session bytes.
///
/// Uses `Decoder.ready` for the READY prefix, then prepends history PAGE
/// records newest→oldest via `history.decodePage`. Caller owns the Terminal
/// and must replay `continuation` into the surface stream once after the
/// Terminal is at its final address.
pub const Restored = struct {
    terminal: ?Terminal,
    continuation: snapshot.Continuation,
    history_rows: std.EnumMap(ScreenKey, u64),
    timestamp: i64,

    pub fn deinit(self: *Restored, alloc: Allocator) void {
        if (self.terminal) |*term| term.deinit(alloc);
        freeContinuation(alloc, self.continuation);
        self.* = undefined;
    }

    pub fn toOwnedTerminal(self: *Restored) Terminal {
        const term = self.terminal orelse unreachable;
        self.terminal = null;
        return term;
    }
};

pub fn restore(
    alloc: Allocator,
    io_: std.Io,
    loaded: *const Loaded,
    options: snapshot.DecodeOptions,
) !Restored {
    var ready_reader: std.Io.Reader = .fixed(loaded.ready_bytes);
    var decoder: snapshot.Decoder = .init(&ready_reader);
    var decoded = try decoder.ready(alloc, io_, options);
    // Abandon decoder after READY; history lives in separate files.
    errdefer decoded.deinit(alloc);

    var terminal = decoded.toOwned();
    errdefer terminal.deinit(alloc);

    // Apply primary history (file is oldest→newest; prepend wants newest first).
    try applyHistoryPagesNewestFirst(
        alloc,
        loaded.history_primary,
        terminal.screens.get(.primary) orelse terminal.screens.active,
    );

    // Flatten the captured alternate frame into primary content before
    // removing the inactive screen. This preserves the old session behavior:
    // the relaunch starts a shell on primary, while the prior TUI remains
    // reachable as ordinary scrollback.
    if (terminal.screens.get(.alternate)) |alternate| {
        const primary = terminal.screens.get(.primary) orelse unreachable;
        try snapshot.screen.append(primary, alternate);
        terminal.screens.remove(alloc, .alternate);
    }
    terminal.screens.switchTo(.primary);
    resetFlattenedPrimaryRuntime(&terminal);
    terminal.scrolling_region = .{
        .top = 0,
        .bottom = terminal.rows - 1,
        .left = 0,
        .right = terminal.cols - 1,
    };

    const cont = decoded.continuation;
    decoded.continuation = .ground;

    return .{
        .terminal = terminal,
        .continuation = cont,
        .history_rows = decoded.history_rows,
        .timestamp = loaded.manifest.timestamp,
    };
}

/// The alternate screen's content is restored as ordinary primary scrollback,
/// so its application-owned input modes must not survive into the new shell.
/// Keep the terminal's configured defaults, but discard transient TUI state.
fn resetFlattenedPrimaryRuntime(term: *Terminal) void {
    term.modes.reset();
    term.flags.shell_redraws_prompt = .true;
    term.flags.modify_other_keys_2 = false;
    term.flags.mouse_event = .none;
    term.flags.mouse_format = .x10;
    term.flags.mouse_shift_capture = .null;
    term.flags.password_input = false;
    term.mouse_shape = .text;
    term.status_display = .main;
    term.previous_char = null;
}

fn applyHistoryPagesNewestFirst(
    alloc: Allocator,
    bytes: []const u8,
    screen: *Screen,
) !void {
    if (bytes.len == 0) return;

    // Collect PAGE record offsets, then apply newest→oldest.
    var offsets: std.ArrayListUnmanaged(usize) = .empty;
    defer offsets.deinit(alloc);

    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        const start = reader.seek;
        // Peek via page.Decoder init + discard payload by finishing decode into temp?
        // Cheaper: use page.discard which consumes one PAGE record.
        try offsets.append(alloc, start);
        try snapshot.page.discard(&reader);
    }

    var i = offsets.items.len;
    while (i > 0) {
        i -= 1;
        var page_reader: std.Io.Reader = .fixed(bytes[offsets.items[i]..]);
        _ = snapshot.history.decodePage(&page_reader, alloc, screen) catch |err| switch (err) {
            error.MaxSizeExceeded, error.MaxLinesExceeded => break,
            else => |e| return e,
        };
    }
}

// ── Session paths / cleanup ────────────────────────────────────────────

pub fn isValidSessionId(session_id: []const u8) bool {
    if (session_id.len == 0 or session_id.len > 128) return false;
    for (session_id) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            else => return false,
        }
    }
    return true;
}

pub fn sessionDirPath(alloc: Allocator, session_id: []const u8) ![]u8 {
    if (!isValidSessionId(session_id)) return error.InvalidSessionId;
    if (envGet("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(alloc, &.{
            xdg, "ghostty", "session", session_id,
        });
    }
    const home = envGet("HOME") orelse return error.HomeNotFound;
    if (home.len == 0) return error.HomeNotFound;
    return try std.fs.path.join(alloc, &.{
        home, ".local", "state", "ghostty", "session", session_id,
    });
}

pub fn ensureSessionDir(session_dir: []const u8) !void {
    if (std.fs.path.isAbsolute(session_dir)) {
        var root = try std.Io.Dir.openDirAbsolute(ioContext(), "/", .{});
        defer root.close(ioContext());
        return try root.createDirPath(ioContext(), session_dir[1..]);
    }
    return try std.Io.Dir.cwd().createDirPath(ioContext(), session_dir);
}

fn sessionBaseDir(alloc: Allocator) ![]u8 {
    if (envGet("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(alloc, &.{
            xdg, "ghostty", "session",
        });
    }
    const home = envGet("HOME") orelse return error.HomeNotFound;
    if (home.len == 0) return error.HomeNotFound;
    return try std.fs.path.join(alloc, &.{
        home, ".local", "state", "ghostty", "session",
    });
}

pub fn sessionIdIsActive(session_id: []const u8, active_session_ids: []const []const u8) bool {
    for (active_session_ids) |active_session_id| {
        if (std.mem.eql(u8, session_id, active_session_id)) return true;
    }
    return false;
}

fn registeredSessionIdIsActiveLocked(session_id: []const u8) bool {
    for (registered_session_ids.items) |active_session_id| {
        if (std.mem.eql(u8, active_session_id, session_id)) return true;
    }
    return false;
}

fn sessionMtimeSeconds(dir: *std.Io.Dir) !i64 {
    const names = [_][]const u8{ file_manifest, file_ready, file_history_primary };
    for (names) |name| {
        const stat = dir.statFile(ioContext(), name, .{}) catch continue;
        return stat.mtime.toSeconds();
    }
    return error.FileNotFound;
}

pub fn cleanupStaleSessions(
    alloc: Allocator,
    retention_seconds: i64,
    active_session_ids: []const []const u8,
) !void {
    const base = try sessionBaseDir(alloc);
    defer alloc.free(base);

    var dir = std.Io.Dir.openDirAbsolute(ioContext(), base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(ioContext());

    const now = wallClockSeconds();
    var iter = dir.iterate();
    while (try iter.next(ioContext())) |entry| {
        if (entry.kind != .directory) continue;

        // Hold the registry lock through the active check and delete. New
        // surfaces register before opening their session directory, so they
        // either become visible here or wait until this decision is complete.
        registered_sessions_mu.lockUncancelable(ioContext());
        defer registered_sessions_mu.unlock(ioContext());
        if (sessionIdIsActive(entry.name, active_session_ids) or
            registeredSessionIdIsActiveLocked(entry.name)) continue;

        var sub = dir.openDir(ioContext(), entry.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                log.warn("stale session cleanup: cannot open dir={s} err={}", .{ entry.name, err });
                continue;
            },
        };
        defer sub.close(ioContext());

        const mtime_sec = sessionMtimeSeconds(&sub) catch {
            // Unknown layouts may belong to an older unreleased build that is
            // still running. Never delete them here: a replacement store may
            // ignore them, but must not turn another live writer's next flush
            // into FileNotFound.
            log.debug("stale session cleanup: skip unrecognized dir={s}", .{entry.name});
            continue;
        };

        if (now - mtime_sec > retention_seconds) {
            dir.deleteTree(ioContext(), entry.name) catch |err| {
                log.warn("stale session cleanup: delete expired dir={s} err={}", .{ entry.name, err });
            };
        }
    }
}

pub fn cleanupStaleSessionsGuarded(
    alloc: Allocator,
    retention_seconds: i64,
    active_session_ids: []const []const u8,
) !bool {
    if (stale_session_cleanup_running.swap(true, .acq_rel)) return false;
    defer stale_session_cleanup_running.store(false, .release);
    try cleanupStaleSessions(alloc, retention_seconds, active_session_ids);
    return true;
}

pub fn cleanupStaleSessionsOnClose(
    alloc: Allocator,
    retention_seconds: i64,
    active_session_ids: []const []const u8,
) !bool {
    // Empty active set while another surface still holds publish telemetry means
    // a sibling Termio is mid-flight — never sweep in that window (would race
    // final flush and delete live session dirs).
    if (active_session_ids.len == 0 and write_telemetry_active_sessions.load(.monotonic) > 0) {
        return false;
    }
    const now = wallClockSeconds();
    const last = stale_session_close_cleanup_last_timestamp.load(.monotonic);
    if (now - last < stale_session_close_cleanup_min_interval_seconds) return false;
    if (stale_session_close_cleanup_last_timestamp.cmpxchgStrong(last, now, .monotonic, .monotonic) != null)
        return false;
    return cleanupStaleSessionsGuarded(alloc, retention_seconds, active_session_ids);
}

pub fn dupeOptional(alloc: Allocator, value: ?[]const u8) Allocator.Error!?[]u8 {
    const v = value orelse return null;
    return try alloc.dupe(u8, v);
}

pub fn historyFileSize(session_dir: []const u8) !usize {
    var dir = try openSessionDir(session_dir);
    defer dir.close(ioContext());
    return @intCast(try fileSize(&dir, file_history_primary));
}

// ── FS helpers ─────────────────────────────────────────────────────────

fn openSessionDir(path: []const u8) !std.Io.Dir {
    if (std.fs.path.isAbsolute(path))
        return try std.Io.Dir.openDirAbsolute(ioContext(), path, .{})
    else
        return try std.Io.Dir.cwd().openDir(ioContext(), path, .{});
}

fn fileSize(dir: *std.Io.Dir, name: []const u8) !u64 {
    const stat = try dir.statFile(ioContext(), name, .{});
    return @intCast(stat.size);
}

fn fingerprintFile(dir: *std.Io.Dir, name: []const u8) !FileFingerprint {
    var file = try dir.openFile(ioContext(), name, .{});
    defer file.close(ioContext());

    var reader_buf: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(ioContext(), &reader_buf);
    const reader = &file_reader.interface;
    var chunk: [64 * 1024]u8 = undefined;
    var hasher = std.crypto.hash.Blake3.init(.{});
    var size: u64 = 0;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err|
            return file_reader.err orelse err;
        if (n == 0) break;
        hasher.update(chunk[0..n]);
        size += n;
    }

    var digest: Digest = undefined;
    hasher.final(&digest);
    return .{ .size = size, .digest = digest };
}

fn writeFileAtomic(dir: *std.Io.Dir, name: []const u8, data: []const u8) !usize {
    const tmp_name = try std.fmt.allocPrint(
        std.heap.page_allocator,
        "{s}.{d}.tmp",
        .{ name, wallClockSeconds() },
    );
    defer std.heap.page_allocator.free(tmp_name);

    try dir.writeFile(ioContext(), .{ .sub_path = tmp_name, .data = data });
    try std.Io.Dir.rename(dir.*, tmp_name, dir.*, name, ioContext());
    return data.len;
}

fn appendFile(dir: *std.Io.Dir, name: []const u8, data: []const u8) !u64 {
    // Append PAGE bytes at end without rewriting the whole log.
    const io = ioContext();
    var file = dir.openFile(io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => try dir.createFile(io, name, .{}),
        else => return err,
    };
    defer file.close(io);

    const stat = try file.stat(io);
    const start: u64 = @intCast(stat.size);
    try file.writePositionalAll(io, data, start);
    return start + data.len;
}

fn readFileCapped(alloc: Allocator, dir: *std.Io.Dir, name: []const u8, cap: usize) ![]u8 {
    var file = try dir.openFile(ioContext(), name, .{});
    defer file.close(ioContext());
    const stat = try file.stat(ioContext());
    const size: usize = @intCast(stat.size);
    if (size > cap) return error.FileTooLarge;
    const buf = try alloc.alloc(u8, size);
    errdefer alloc.free(buf);
    var reader_buf: [4096]u8 = undefined;
    var file_reader = file.reader(ioContext(), &reader_buf);
    try file_reader.interface.readSliceAll(buf);
    return buf;
}

// ── Tests ──────────────────────────────────────────────────────────────

test "isValidSessionId rejects path traversal" {
    const testing = std.testing;
    try testing.expect(isValidSessionId("abc-123_XYZ"));
    try testing.expect(!isValidSessionId(""));
    try testing.expect(!isValidSessionId("../etc"));
    try testing.expect(!isValidSessionId("a/b"));
    try testing.expect(!isValidSessionId("a.b"));
}

test "retention seconds clamps configured days" {
    const testing = std.testing;
    try testing.expectEqual(@as(i64, 7 * 24 * 60 * 60), retentionSecondsFromDays(7));
    try testing.expectEqual(
        @as(i64, @intCast(max_stale_session_retention_days)) * 24 * 60 * 60,
        retentionSecondsFromDays(10_000),
    );
}

test "manifest encode decode roundtrip" {
    const testing = std.testing;
    const original: Manifest = .{
        .generation = 42,
        .cols = 80,
        .rows = 24,
        .history_pages_primary = 3,
        .timestamp = 1_700_000_000,
    };
    var buf: [manifest_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try original.encode(&writer);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    const decoded = try Manifest.decode(&reader);
    try testing.expectEqual(original.generation, decoded.generation);
    try testing.expectEqual(original.cols, decoded.cols);
    try testing.expectEqual(original.rows, decoded.rows);
    try testing.expectEqual(original.history_pages_primary, decoded.history_pages_primary);
    try testing.expectEqual(original.timestamp, decoded.timestamp);
}

test "manifest rejects replaced legacy alternate-history layout" {
    const testing = std.testing;

    var legacy: [34]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&legacy);
    try writer.writeAll(magic_manifest);
    try writer.writeInt(u16, store_version, .little);
    try writer.writeInt(u64, 42, .little);
    try writer.writeInt(u16, 80, .little);
    try writer.writeInt(u16, 24, .little);
    try writer.writeInt(u32, 3, .little);
    try writer.writeInt(u32, 1, .little);
    try writer.writeInt(u64, @bitCast(@as(i64, 1_700_000_000)), .little);

    var reader: std.Io.Reader = .fixed(&legacy);
    try testing.expectError(error.InvalidManifest, Manifest.decode(&reader));
}

test "ready restore flattens alternate screen into primary scrollback" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);
    try term.printString("primary line\r\n");
    _ = try term.switchScreen(.alternate);
    term.modes.set(.alt_screen_legacy, true);
    term.modes.set(.alt_screen, true);
    term.modes.set(.alt_screen_save_cursor_clear_enter, true);
    term.modes.set(.mouse_event_any, true);
    term.modes.set(.mouse_format_sgr, true);
    term.modes.set(.focus_event, true);
    term.modes.set(.bracketed_paste, true);
    term.modes.set(.synchronized_output, true);
    term.flags.mouse_event = .any;
    term.flags.mouse_format = .sgr;
    term.flags.mouse_shift_capture = .true;
    term.scrolling_region = .{
        .top = 1,
        .bottom = 3,
        .left = 2,
        .right = 10,
    };
    try term.setAttribute(.{ .@"256_bg" = 123 });
    try term.printString("ALT FRAME");
    try term.setAttribute(.unset);

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 20,
            .rows = 5,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_term = &restored.terminal.?;
    try testing.expectEqual(@as(?*Screen, null), restored_term.screens.get(.alternate));
    try testing.expectEqual(ScreenKey.primary, restored_term.screens.active_key);
    try testing.expect(!restored_term.modes.values.alt_screen_legacy);
    try testing.expect(!restored_term.modes.values.alt_screen);
    try testing.expect(!restored_term.modes.values.alt_screen_save_cursor_clear_enter);
    try testing.expectEqual(.none, restored_term.flags.mouse_event);
    try testing.expectEqual(.x10, restored_term.flags.mouse_format);
    try testing.expectEqual(.null, restored_term.flags.mouse_shift_capture);
    try testing.expect(!restored_term.modes.get(.mouse_event_any));
    try testing.expect(!restored_term.modes.get(.mouse_format_sgr));
    try testing.expect(!restored_term.modes.get(.focus_event));
    try testing.expect(!restored_term.modes.get(.bracketed_paste));
    try testing.expect(!restored_term.modes.get(.synchronized_output));
    try testing.expectEqual(@as(@TypeOf(restored_term.scrolling_region.top), 0), restored_term.scrolling_region.top);
    try testing.expectEqual(
        @as(@TypeOf(restored_term.scrolling_region.bottom), 4),
        restored_term.scrolling_region.bottom,
    );
    try testing.expectEqual(@as(@TypeOf(restored_term.scrolling_region.left), 0), restored_term.scrolling_region.left);
    try testing.expectEqual(
        @as(@TypeOf(restored_term.scrolling_region.right), 19),
        restored_term.scrolling_region.right,
    );

    const body = try restored_term.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "primary line") != null);
    try testing.expect(std.mem.indexOf(u8, body, "ALT FRAME") != null);

    var found_colored_alt = false;
    const total_rows = restored_term.screens.active.pages.scrollbar().total;
    for (0..total_rows) |y| {
        const cell = restored_term.screens.active.pages.getCell(.{
            .screen = .{ .x = 0, .y = @intCast(y) },
        }) orelse continue;
        if (cell.cell.codepoint() == 'A' and cell.cell.style_id != 0) {
            found_colored_alt = true;
            break;
        }
    }
    try testing.expect(found_colored_alt);

    // The native cursor cache must remain valid after the appended rows move
    // the primary page boundary.
    try restored_term.printString("after restore\r\n");
    const after_restore = try restored_term.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(after_restore);
    try testing.expect(std.mem.indexOf(u8, after_restore, "after restore") != null);
}

test "ready restore ignores inactive alternate screen" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    _ = try term.switchScreen(.alternate);
    try term.printString("stale alternate");
    _ = try term.switchScreen(.primary);
    try term.printString("primary only");

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 20,
            .rows = 5,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "primary only") != null);
    try testing.expect(std.mem.indexOf(u8, body, "stale alternate") == null);
}

test "ready restore flattens alternate without manufacturing scrollback" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 0,
    });
    defer term.deinit(alloc);

    try term.printString("primary content");
    _ = try term.switchScreen(.alternate);
    try term.printString("alternate content");

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 20,
            .rows = 5,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_screen = restored.terminal.?.screens.active;
    try testing.expectEqual(restored_screen.pages.rows, restored_screen.pages.scrollbar().total);
    const body = try restored_screen.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "alternate content") != null);
    try restored.terminal.?.printString("after restore");
    restored_screen.assertIntegrity();
}

test "ready restore preserves visible 256-color grid" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 96,
        .rows = 24,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    // Exercise the persisted visible alternate path directly: this is the
    // surface that previously came back blank after relaunch.
    _ = try term.switchScreen(.alternate);
    var label: [16]u8 = undefined;
    for (0..256) |color| {
        try term.setAttribute(.{ .@"256_bg" = @intCast(color) });
        const text = try std.fmt.bufPrint(&label, " {d:0>3} ", .{color});
        try term.printString(text);
        if ((color + 1) % 16 == 0) try term.printString("\r\n");
    }
    try term.setAttribute(.unset);

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 96,
            .rows = 24,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_screen = restored.terminal.?.screens.active;
    const body = try restored_screen.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "255") != null);

    var styled_cells: usize = 0;
    const total_rows = restored_screen.pages.scrollbar().total;
    for (0..total_rows) |y| {
        for (0..restored_screen.pages.cols) |x| {
            const cell = restored_screen.pages.getCell(.{
                .screen = .{ .x = @intCast(x), .y = @intCast(y) },
            }) orelse continue;
            if (cell.cell.style_id != 0) styled_cells += 1;
        }
    }
    try testing.expect(styled_cells >= 256);
}

test "ready restore keeps primary color-grid scrollback with flattened alternate UI" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 96,
        .rows = 24,
        .max_scrollback_bytes = 16 * 1024 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    var sgr: [32]u8 = undefined;
    var label: [16]u8 = undefined;
    for (0..256) |color| {
        const sequence = try std.fmt.bufPrint(&sgr, "\x1b[48;5;{d}m", .{color});
        stream.nextSlice(sequence);
        const text = try std.fmt.bufPrint(&label, " {d:0>3} ", .{color});
        stream.nextSlice(text);
        if ((color + 1) % 16 == 0) stream.nextSlice("\x1b[0m\r\n");
    }

    // Push the complete grid out of the active area so it is represented by
    // primary PAGE records, matching a user who scrolls past the grid before
    // launching a full-screen alternate-screen application.
    for (0..1024) |row| {
        var line: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&line, "PRIMARY-FILLER-{d:0>3}\r\n", .{row});
        stream.nextSlice(text);
    }

    _ = try term.switchScreen(.alternate);
    stream.nextSlice("\x1b[2J\x1b[HClaude Code v2.1.226\r\n");
    stream.nextSlice("alternate UI should flatten into restored primary\r\n");

    const primary = term.screens.get(.primary).?;
    const history_pages = countHistoryPages(primary);
    try testing.expect(history_pages > 0);
    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    const history = try encodeHistoryPagesAll(alloc, primary);
    defer alloc.free(history);

    // Exercise the on-disk boundary in two publishes: the background-shaped
    // READY-only checkpoint first, then the final history publication that
    // must make the previously pending primary pages loadable.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_rel = "ghostty/session/grid-with-alternate";
    try tmp.dir.createDirPath(io_, session_rel);
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, session_rel });
    defer alloc.free(session_path);

    const ready_only = try alloc.dupe(u8, ready);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 96,
            .rows = 24,
            .history_pages_primary = 0,
            .timestamp = 1_700_000_000,
        },
        .ready = ready_only,
    });
    alloc.free(ready_only);

    const ready_final = try alloc.dupe(u8, ready);
    const history_final = try alloc.dupe(u8, history);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 96,
            .rows = 24,
            .history_pages_primary = @intCast(history_pages),
            .timestamp = 1_700_000_001,
        },
        .ready = ready_final,
        .history_primary = .{ .replace = history_final },
    });
    alloc.free(ready_final);
    alloc.free(history_final);

    var loaded = try load(alloc, session_path, .{ .history = 16 * 1024 * 1024 });
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_screen = restored.terminal.?.screens.active;
    const body = try restored_screen.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "PRIMARY-FILLER-000") != null);
    try testing.expect(std.mem.indexOf(u8, body, "PRIMARY-FILLER-1023") != null);
    try testing.expect(std.mem.indexOf(u8, body, "Claude Code v2.1.226") != null);
    try testing.expect(std.mem.indexOf(u8, body, " 000 ") != null);
    try testing.expect(std.mem.indexOf(u8, body, " 255 ") != null);

    const viewport = try restored_screen.dumpStringAlloc(alloc, .{ .viewport = .{} });
    defer alloc.free(viewport);
    try testing.expect(std.mem.indexOf(u8, viewport, "Claude Code v2.1.226") != null);
    try testing.expect(std.mem.indexOf(u8, viewport, " 000 ") == null);

    var palette_by_label = [_]?u8{null} ** 256;
    const total_rows = restored_screen.pages.scrollbar().total;
    for (0..total_rows) |row| {
        for (0..(restored_screen.pages.cols - 4)) |col| {
            const first = restored_screen.pages.getCell(.{
                .screen = .{ .x = @intCast(col), .y = @intCast(row) },
            }) orelse continue;
            if (first.cell.codepoint() != ' ') continue;

            var value: usize = 0;
            var valid = true;
            for (1..4) |offset| {
                const digit = restored_screen.pages.getCell(.{
                    .screen = .{ .x = @intCast(col + offset), .y = @intCast(row) },
                }) orelse {
                    valid = false;
                    break;
                };
                const codepoint = digit.cell.codepoint();
                if (codepoint < '0' or codepoint > '9') {
                    valid = false;
                    break;
                }
                value = value * 10 + (codepoint - '0');
            }
            if (!valid or value >= 256) continue;
            const trailing = restored_screen.pages.getCell(.{
                .screen = .{ .x = @intCast(col + 4), .y = @intCast(row) },
            }) orelse continue;
            if (trailing.cell.codepoint() != ' ') continue;

            switch (first.style().bg_color) {
                .palette => |palette| palette_by_label[value] = @intCast(palette),
                else => {},
            }
        }
    }
    for (palette_by_label, 0..) |palette, expected| {
        try testing.expect(palette != null);
        try testing.expectEqual(@as(u8, @intCast(expected)), palette.?);
    }

    try restored.terminal.?.resize(alloc, .{
        .cols = 96,
        .rows = 31,
        .cell_size_px = .{ .width = 8, .height = 16 },
    });
    const resized_viewport = try restored.terminal.?.screens.active.dumpStringAlloc(
        alloc,
        .{ .viewport = .{} },
    );
    defer alloc.free(resized_viewport);
    try testing.expect(std.mem.indexOf(u8, resized_viewport, "Claude Code v2.1.226") != null);

    var restored_stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&restored.terminal.?),
    });
    defer restored_stream.deinit();
    restored_stream.nextSlice("Last login: restored\r\n# prompt\r\n$ ");
    const after_startup = try restored.terminal.?.screens.active.dumpStringAlloc(
        alloc,
        .{ .screen = .{} },
    );
    defer alloc.free(after_startup);
    try testing.expect(std.mem.indexOf(u8, after_startup, "PRIMARY-FILLER-000") != null);
    try testing.expect(std.mem.indexOf(u8, after_startup, "Claude Code v2.1.226") != null);
    try testing.expect(std.mem.indexOf(u8, after_startup, " 000 ") != null);
    try testing.expect(std.mem.indexOf(u8, after_startup, " 255 ") != null);
}

test "ready restore preserves complete alternate frame after primary content" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 32,
        .rows = 12,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    // Make the primary screen long enough to exercise the boundary between
    // persisted shell content and the flattened alternate frame.
    for (0..24) |row| {
        var label: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&label, "PRIMARY-{d:0>2}\r\n", .{row});
        try term.printString(text);
    }

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    _ = try term.switchScreen(.alternate);
    // Paint one styled row per physical row instead of scrolling. This is a
    // deterministic stand-in for a full-screen TUI such as asciiquarium.
    for (0..12) |row| {
        var cup: [32]u8 = undefined;
        const cursor = try std.fmt.bufPrint(&cup, "\x1b[{d};1H", .{row + 1});
        stream.nextSlice(cursor);
        try term.setAttribute(.{ .@"256_bg" = @intCast(row + 1) });

        if (row == 11) {
            var full_width: [32]u8 = undefined;
            @memset(&full_width, '.');
            @memcpy(full_width[0..6], "ALT-11");
            try term.printString(&full_width);
        } else {
            var label: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&label, "ALT-{d:0>2}", .{row});
            try term.printString(text);
        }
    }
    try term.setAttribute(.unset);

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 32,
            .rows = 12,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_screen = restored.terminal.?.screens.active;
    try testing.expectEqual(terminalpkg.ScreenSet.Key.primary, restored.terminal.?.screens.active_key);
    try testing.expectEqual(terminalpkg.PageList.Viewport.active, restored_screen.pages.viewport);

    const body = try restored_screen.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);

    var previous_alt: usize = 0;
    for (0..12) |row| {
        var label: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&label, "ALT-{d:0>2}", .{row});
        const index = std.mem.indexOfPos(u8, body, previous_alt, text) orelse
            return error.TestUnexpectedResult;
        previous_alt = index + text.len;
    }

    const primary_marker = std.mem.indexOf(u8, body, "PRIMARY-00") orelse
        return error.TestUnexpectedResult;
    const first_alt = std.mem.indexOf(u8, body, "ALT-00") orelse
        return error.TestUnexpectedResult;
    try testing.expect(primary_marker < first_alt);

    const viewport = try restored_screen.dumpStringAlloc(alloc, .{ .viewport = .{} });
    defer alloc.free(viewport);
    for (0..12) |row| {
        var label: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&label, "ALT-{d:0>2}", .{row});
        try testing.expect(std.mem.indexOf(u8, viewport, text) != null);
    }

    var styled_alt_rows: usize = 0;
    const total_rows = restored_screen.pages.scrollbar().total;
    for (0..total_rows) |row| {
        const cell = restored_screen.pages.getCell(.{
            .screen = .{ .x = 0, .y = @intCast(row) },
        }) orelse continue;
        if (cell.cell.codepoint() == 'A' and cell.cell.style_id != 0) {
            styled_alt_rows += 1;
        }
    }
    try testing.expectEqual(@as(usize, 12), styled_alt_rows);

    // Surface startup resizes the restored terminal to the live window size
    // before the shell is ready. The flattened frame must remain the visible
    // viewport through that transition, not merely remain somewhere in the
    // primary page list.
    try restored.terminal.?.resize(alloc, .{
        .cols = 32,
        .rows = 14,
        .cell_size_px = .{ .width = 8, .height = 16 },
    });
    const resized_viewport = try restored.terminal.?.screens.active.dumpStringAlloc(
        alloc,
        .{ .viewport = .{} },
    );
    defer alloc.free(resized_viewport);
    for (0..12) |row| {
        var label: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&label, "ALT-{d:0>2}", .{row});
        try testing.expect(std.mem.indexOf(u8, resized_viewport, text) != null);
    }

    // A shell's first login output must not make the restored frame vanish
    // from the visible history immediately after the resize.
    var restored_stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&restored.terminal.?),
    });
    defer restored_stream.deinit();
    restored_stream.nextSlice("Last login: restored\r\ndirenv: unloading\r\n# prompt\r\n$ ");
    const after_startup = try restored.terminal.?.screens.active.dumpStringAlloc(
        alloc,
        .{ .screen = .{} },
    );
    defer alloc.free(after_startup);
    // The first shell line naturally consumes the last row of the restored
    // frame. Earlier rows must remain visible; the frame must not be erased
    // wholesale by starting the shell at the stale pre-append cursor.
    try testing.expect(std.mem.indexOf(u8, after_startup, "ALT-00") != null);
    try testing.expect(std.mem.indexOf(u8, after_startup, "ALT-10") != null);
}

test "primary history restore preserves colored rows" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 24,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    for (0..128) |i| {
        try term.setAttribute(.{ .@"256_bg" = if (i == 64) 123 else 0 });
        try term.printString(if (i == 64) "COLOR GRID SENTINEL" else "color grid row");
        try term.printString("\r\n");
    }
    try term.setAttribute(.unset);

    const primary = term.screens.get(.primary).?;
    const ready = try encodeReady(alloc, &term, .ground);
    const history = try encodeHistoryPagesAll(alloc, primary);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 24,
            .rows = 5,
            .history_pages_primary = @intCast(countHistoryPages(primary)),
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = ready,
        .history_primary = history,
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_screen = restored.terminal.?.screens.active;
    const body = try restored_screen.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "COLOR GRID SENTINEL") != null);

    var found_colored_history = false;
    const total_rows = restored_screen.pages.scrollbar().total;
    for (0..total_rows) |y| {
        const cell = restored_screen.pages.getCell(.{
            .screen = .{ .x = 0, .y = @intCast(y) },
        }) orelse continue;
        if (cell.cell.codepoint() == 'C' and cell.cell.style_id != 0) {
            found_colored_history = true;
            break;
        }
    }
    try testing.expect(found_colored_history);
}

test "load rejects same-count mixed-generation files" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{
        tmp_base,
        "ghostty/session/mixed-generation",
    });
    defer alloc.free(session_path);

    const ready = try alloc.dupe(u8, "ready-v1");
    const history = try alloc.dupe(u8, "history-v1");
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1 },
        .ready = ready,
        .history_primary = .{ .replace = history },
    });
    alloc.free(ready);
    alloc.free(history);

    var dir = try std.Io.Dir.openDirAbsolute(io_, session_path, .{});
    defer dir.close(io_);
    try dir.writeFile(io_, .{ .sub_path = file_ready, .data = "ready-v2" });
    try testing.expectError(
        error.ReadyManifestMismatch,
        load(alloc, session_path, .{ .history = 1024 }),
    );

    try dir.writeFile(io_, .{ .sub_path = file_ready, .data = "ready-v1" });
    try dir.writeFile(io_, .{ .sub_path = file_history_primary, .data = "history-v2" });
    try testing.expectError(
        error.HistoryManifestMismatch,
        load(alloc, session_path, .{ .history = 1024 }),
    );
}

test "ready encode and restore roundtrip empty history" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("hello ready\r\n");

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_rel = "ghostty/session/roundtrip-ready";
    try tmp.dir.createDirPath(io_, session_rel);
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, session_rel });
    defer alloc.free(session_path);

    const ready_owned = try alloc.dupe(u8, ready);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = ready_owned,
    });
    alloc.free(ready_owned);

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_term = restored.terminal orelse unreachable;
    try testing.expectEqual(@as(u16, 20), restored_term.cols);
    try testing.expectEqual(@as(u16, 5), restored_term.rows);
    try testing.expectEqual(@as(i64, 100), restored.timestamp);
}

test "publish rejects oversized ready before writing history or manifest" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{
        tmp_base,
        "ghostty/session/oversized-ready",
    });
    defer alloc.free(session_path);

    const ready = try alloc.alloc(u8, ready_file_max_size + 1);
    @memset(ready, 0);
    const history = try alloc.dupe(u8, "history");

    var capture: Capture = .{
        .manifest = .{ .generation = 1 },
        .ready = ready,
        .history_primary = .{ .replace = history },
    };
    defer capture.deinit(alloc);

    var progress: PublishProgress = .{};
    try testing.expectError(
        error.ReadyTooLarge,
        publishWithProgress(session_path, capture, &progress),
    );
    try testing.expect(!progress.ready_written);
    try testing.expect(!progress.history_primary_written);

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(io_, session_path, .{}),
    );
}

test "history page encode restore roundtrip" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 256 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    var line_buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        const line = try std.fmt.bufPrint(&line_buf, "L{d:0>3}\r\n", .{i});
        stream.nextSlice(line);
    }

    const primary = term.screens.get(.primary) orelse term.screens.active;
    const hist_pages = countHistoryPages(primary);
    if (hist_pages == 0) return;

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    const history = try encodeHistoryPagesAll(alloc, primary);
    defer alloc.free(history);

    const capped = try encodeHistoryPagesUpToLimit(alloc, primary, history.len - 1);
    defer alloc.free(capped.bytes);
    try testing.expect(capped.bytes.len <= history.len - 1);
    try testing.expect(capped.pages < hist_pages);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_rel = "ghostty/session/roundtrip-hist";
    try tmp.dir.createDirPath(io_, session_rel);
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, session_rel });
    defer alloc.free(session_path);

    const ready_owned = try alloc.dupe(u8, ready);
    const hist_owned = try alloc.dupe(u8, history);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 10,
            .rows = 3,
            .history_pages_primary = @intCast(hist_pages),
            .timestamp = 200,
        },
        .ready = ready_owned,
        .history_primary = .{ .replace = hist_owned },
    });
    alloc.free(ready_owned);
    alloc.free(hist_owned);

    var loaded = try load(alloc, session_path, .{ .history = 16 * 1024 * 1024 });
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const restored_term = restored.terminal orelse unreachable;
    try testing.expect(countHistoryPages(
        restored_term.screens.get(.primary) orelse restored_term.screens.active,
    ) > 0);

    var session_dir = try std.Io.Dir.openDirAbsolute(io_, session_path, .{});
    defer session_dir.close(io_);
    var mismatch_manifest: [manifest_size]u8 = undefined;
    var mismatch_writer: std.Io.Writer = .fixed(&mismatch_manifest);
    try (Manifest{
        .generation = 1,
        .cols = 10,
        .rows = 3,
        .history_pages_primary = @intCast(hist_pages - 1),
        .timestamp = 200,
    }).encode(&mismatch_writer);
    try session_dir.writeFile(io_, .{
        .sub_path = file_manifest,
        .data = mismatch_writer.buffered(),
    });
    try testing.expectError(
        error.HistoryManifestMismatch,
        load(alloc, session_path, .{ .history = 16 * 1024 * 1024 }),
    );

    const capped_ready = try alloc.dupe(u8, ready);
    const capped_history = try alloc.dupe(u8, capped.bytes);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 10,
            .rows = 3,
            .history_pages_primary = @intCast(capped.pages),
            .timestamp = 201,
        },
        .ready = capped_ready,
        .history_primary = .{ .replace = capped_history },
    });
    alloc.free(capped_ready);
    alloc.free(capped_history);

    const ready_only = try alloc.dupe(u8, ready);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 3,
            .cols = 10,
            .rows = 3,
            .history_pages_primary = @intCast(capped.pages),
            .timestamp = 202,
        },
        .ready = ready_only,
    });
    alloc.free(ready_only);

    var saturated_loaded = try load(alloc, session_path, .{ .history = 16 * 1024 * 1024 });
    defer saturated_loaded.deinit(alloc);
    try testing.expectEqual(capped.pages, @as(usize, saturated_loaded.manifest.history_pages_primary));
    try testing.expectEqual(capped.pages, try countHistoryPageRecords(saturated_loaded.history_primary));
}

test "sessionDirPath uses XDG_STATE_HOME" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const prev = envGet("XDG_STATE_HOME");
    _ = setenv("XDG_STATE_HOME", "/tmp/ghostty-test-state", 1);
    defer {
        if (prev) |v| {
            _ = setenv("XDG_STATE_HOME", v.ptr, 1);
        } else {
            _ = unsetenv("XDG_STATE_HOME");
        }
    }
    const path = try sessionDirPath(alloc, "sid-1");
    defer alloc.free(path);
    try testing.expectEqualStrings("/tmp/ghostty-test-state/ghostty/session/sid-1", path);
}

test "stale cleanup preserves unrecognized session layouts" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    const legacy_rel = "ghostty/session/legacy-surface";
    try tmp.dir.createDirPath(io_, legacy_rel);
    try tmp.dir.writeFile(io_, .{
        .sub_path = "ghostty/session/legacy-surface/screen",
        .data = "legacy snapshot",
    });

    const previous = envGet("XDG_STATE_HOME");
    const previous_copy = if (previous) |value|
        try alloc.dupeZ(u8, value)
    else
        null;
    defer {
        if (previous_copy) |value| {
            _ = setenv("XDG_STATE_HOME", value.ptr, 1);
            alloc.free(value);
        } else {
            _ = unsetenv("XDG_STATE_HOME");
        }
    }
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    try cleanupStaleSessions(alloc, 0, &.{});
    try tmp.dir.access(io_, "ghostty/session/legacy-surface/screen", .{});
}

test "active session registry tracks registered ids" {
    const testing = std.testing;
    const alloc = testing.allocator;

    try registerActiveSessionId("surface-a");
    defer unregisterActiveSessionId("surface-a");
    try registerActiveSessionId("surface-b");
    defer unregisterActiveSessionId("surface-b");

    const snap = try snapshotRegisteredSessionIds(alloc);
    defer freeSessionIdSnapshot(alloc, snap);
    try testing.expect(sessionIdIsActive("surface-a", snap));
    try testing.expect(sessionIdIsActive("surface-b", snap));
    try testing.expect(!sessionIdIsActive("surface-c", snap));
}
