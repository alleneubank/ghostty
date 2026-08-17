//! Structure-aware PAGE builder for encode/decode tests and AFL.
//!
//! Input is a short header plus a bytecode of page mutations. The oracle is:
//! if `page.encode` succeeds, `page.decode` must succeed. Illegal pages that
//! fail encode (wide-cell pairs, table-count mismatch) are skipped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pagepkg = @import("../page.zig");
const TerminalPage = pagepkg.Page;
const codec = @import("page.zig");
const record = @import("record.zig");
const stylepkg = @import("../style.zig");
const hyperlinkpkg = @import("../hyperlink.zig");

pub const header_len: usize = 2;

/// Build a native page from the first two input bytes.
///
/// byte0 low nibble: columns in 1..=12
/// byte0 high nibble: extra capacity columns in 0..=4
/// byte1: rows in 1..=6
pub fn initPage(input: []const u8) !TerminalPage {
    if (input.len < header_len) return error.ShortInput;

    const cols: u16 = @as(u16, input[0] & 0x0f) % 12 + 1;
    const extra: u16 = @as(u16, input[0] >> 4) % 5;
    const rows: u16 = @as(u16, input[1]) % 6 + 1;
    var page = try TerminalPage.init(.{
        .cols = cols + extra,
        .rows = rows,
        .styles = 16,
        .hyperlink_bytes = 1024,
        .grapheme_bytes = 256,
        .string_bytes = 512,
    });
    page.size.cols = cols;
    return page;
}

/// Apply a bytecode of mutations. Incomplete trailing ops are ignored.
///
/// Integrity is paused so intermediate wide/style/hyperlink states can
/// exist. `encode` is the gate: illegal pages fail encode and are skipped.
pub fn applyOps(page: *TerminalPage, ops: []const u8) void {
    page.pauseIntegrityChecks(true);
    defer page.pauseIntegrityChecks(false);

    var last_style: ?stylepkg.Id = null;
    var last_link: ?hyperlinkpkg.Id = null;
    var i: usize = 0;
    while (i < ops.len) {
        const op = ops[i] & 0x0f;
        i += 1;
        switch (op) {
            0 => { // cell x y ch
                const args = take(ops, &i, 3) orelse return;
                setCell(page, args[1] % page.size.rows, args[0] % page.size.cols, args[2]);
            },
            1 => { // style x y flags
                const args = take(ops, &i, 3) orelse return;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                const id = page.styles.add(page.memory, .{
                    .flags = .{
                        .bold = args[2] & 1 != 0,
                        .italic = args[2] & 2 != 0,
                        .faint = args[2] & 4 != 0,
                        .inverse = args[2] & 8 != 0,
                    },
                    .fg_color = if (args[2] & 16 != 0) .{ .palette = args[2] } else .none,
                }) catch continue;
                // `add` already holds the cell ref. Same-cell restyle
                // drops that extra so the count cannot climb past u16.
                if (at.cell.style_id == id) {
                    page.styles.release(page.memory, id);
                } else {
                    at.cell.style_id = id;
                    at.row.styled = true;
                }
                last_style = id;
            },
            2 => { // reserved: was "release last style without clearing"
            },
            3 => { // hyperlink x y
                const args = take(ops, &i, 2) orelse return;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                const id = page.insertHyperlink(.{
                    .id = .{ .implicit = @as(u32, args[0]) << 8 | args[1] | 1 },
                    .uri = "https://example.invalid",
                }) catch continue;
                // `insertHyperlink` already holds the cell ref;
                // `setHyperlink` does not increment.
                if (page.lookupHyperlink(at.cell) == id) {
                    page.hyperlink_set.release(page.memory, id);
                    last_link = id;
                    continue;
                }
                page.setHyperlink(at.row, at.cell, id) catch continue;
                last_link = id;
            },
            4 => { // reserved: was "release last hyperlink without clearing"
            },
            5 => { // grapheme x y
                const args = take(ops, &i, 2) orelse return;
                const x: usize = args[0] % page.size.cols;
                const y: usize = args[1] % page.size.rows;
                setCell(page, y, x, 'e');
                const at = page.getRowAndCell(x, y);
                page.setGraphemes(at.row, at.cell, &.{0x0301}) catch {};
            },
            6 => { // wide pair x y
                const args = take(ops, &i, 2) orelse return;
                const x: usize = args[0] % page.size.cols;
                const y: usize = args[1] % page.size.rows;
                if (x + 1 >= page.size.cols) continue;
                setCell(page, y, x, 'W');
                setCell(page, y, x + 1, 0);
                const first = page.getRowAndCell(x, y);
                first.cell.wide = .wide;
                const tail = page.getRowAndCell(x + 1, y);
                tail.cell.wide = .spacer_tail;
            },
            7 => { // shrink logical columns
                if (page.size.cols <= 1) continue;
                const last = page.size.cols - 1;
                for (0..page.size.rows) |y| setCell(page, y, last, 0);
                page.size.cols -= 1;
            },
            8 => { // wrap flags on row y
                const args = take(ops, &i, 1) orelse return;
                const row = page.getRow(args[0] % page.size.rows);
                row.wrap = true;
                row.wrap_continuation = args[0] & 1 != 0;
            },
            9 => { // fill row y with ch
                const args = take(ops, &i, 2) orelse return;
                const y: usize = args[0] % page.size.rows;
                const ch: u21 = if (args[1] == 0) 'x' else args[1];
                for (0..page.size.cols) |x| setCell(page, y, x, ch);
            },
            10 => { // reuse last style at x y
                const args = take(ops, &i, 2) orelse return;
                const id = last_style orelse continue;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                if (at.cell.style_id == id) continue;
                if (id >= page.styles.layout.cap) continue;
                if (page.styles.refCount(page.memory, id) == 0) continue;
                page.styles.use(page.memory, id);
                at.cell.style_id = id;
                at.row.styled = true;
            },
            11 => { // reuse last hyperlink at x y
                const args = take(ops, &i, 2) orelse return;
                const id = last_link orelse continue;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                if (page.lookupHyperlink(at.cell) == id) continue;
                if (id >= page.hyperlink_set.layout.cap) continue;
                if (page.hyperlink_set.refCount(page.memory, id) == 0) continue;
                page.hyperlink_set.use(page.memory, id);
                page.setHyperlink(at.row, at.cell, id) catch {
                    page.hyperlink_set.release(page.memory, id);
                    continue;
                };
            },
            12 => { // underline/strike/overline/blink style x y flags
                const args = take(ops, &i, 3) orelse return;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                const underline_tag: u3 = @truncate(args[2] % 6);
                const id = page.styles.add(page.memory, .{
                    .flags = .{
                        .underline = @enumFromInt(underline_tag),
                        .strikethrough = args[2] & 8 != 0,
                        .overline = args[2] & 16 != 0,
                        .blink = args[2] & 32 != 0,
                    },
                    .bg_color = if (args[2] & 64 != 0) .{ .palette = args[2] } else .none,
                }) catch continue;
                attachStyle(page, at.row, at.cell, id, &last_style);
            },
            13 => { // RGB fg style x y r g b
                const args = take(ops, &i, 5) orelse return;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                const id = page.styles.add(page.memory, .{
                    .fg_color = .{ .rgb = .{ .r = args[2], .g = args[3], .b = args[4] } },
                }) catch continue;
                attachStyle(page, at.row, at.cell, id, &last_style);
            },
            14 => { // hyperlink x y kind — uri table, optional explicit id
                const args = take(ops, &i, 3) orelse return;
                const at = page.getRowAndCell(args[0] % page.size.cols, args[1] % page.size.rows);
                const uris = [_][]const u8{
                    "https://example.invalid",
                    "https://example.invalid/session",
                    "file:///tmp/x",
                    "https://example.invalid/#",
                };
                const uri = uris[(args[2] >> 1) % uris.len];
                const id = page.insertHyperlink(.{
                    .id = if (args[2] & 1 != 0)
                        .{ .explicit = "id" }
                    else
                        .{ .implicit = @as(u32, args[0]) << 8 | args[1] | 1 },
                    .uri = uri,
                }) catch continue;
                if (page.lookupHyperlink(at.cell) == id) {
                    page.hyperlink_set.release(page.memory, id);
                    last_link = id;
                    continue;
                }
                page.setHyperlink(at.row, at.cell, id) catch continue;
                last_link = id;
            },
            15 => { // grapheme cluster x y kind
                const args = take(ops, &i, 3) orelse return;
                const x: usize = args[0] % page.size.cols;
                const y: usize = args[1] % page.size.rows;
                const cps: []const u21 = switch (args[2] % 4) {
                    0 => &.{0x0301},
                    1 => &.{ 0x0301, 0x0302 },
                    2 => &.{0x0308},
                    else => &.{ 0x20E3, 0xFE0F },
                };
                setCell(page, y, x, 'e');
                const at = page.getRowAndCell(x, y);
                page.setGraphemes(at.row, at.cell, cps) catch {};
            },
            else => {},
        }
    }
}

/// Encode a framed PAGE. Failure means the page is not a legal snapshot.
pub fn encodePage(alloc: Allocator, page: *const TerminalPage) ![]u8 {
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    errdefer encoded.deinit();
    var stream: record.Writer = .init(alloc, &encoded.writer);
    defer stream.deinit();
    try codec.encode(page, &stream);
    return encoded.toOwnedSlice();
}

/// Decode bytes produced by `encodePage`. Failure is the persist framing defect.
pub fn decodePage(alloc: Allocator, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoded = try codec.decode(&reader, alloc);
    decoded.deinit();
}

fn attachStyle(
    page: *TerminalPage,
    row: *pagepkg.Row,
    cell: *pagepkg.Cell,
    id: stylepkg.Id,
    last_style: *?stylepkg.Id,
) void {
    // `add` already holds the cell ref. Same-cell restyle drops that extra.
    if (cell.style_id == id) {
        page.styles.release(page.memory, id);
    } else {
        cell.style_id = id;
        row.styled = true;
    }
    last_style.* = id;
}

fn setCell(page: *TerminalPage, y: usize, x: usize, ch: u21) void {
    const at = page.getRowAndCell(x, y);
    switch (at.cell.wide) {
        .wide => if (x + 1 < page.size.cols) wipeCell(page, y, x + 1),
        .spacer_tail => if (x > 0) wipeCell(page, y, x - 1),
        else => {},
    }
    wipeCell(page, y, x);
    const dest = page.getRowAndCell(x, y);
    dest.cell.* = if (ch == 0) .{} else .init(ch);
    page.updateRowGraphemeFlag(dest.row);
    page.updateRowHyperlinkFlag(dest.row);
}

fn wipeCell(page: *TerminalPage, y: usize, x: usize) void {
    const at = page.getRowAndCell(x, y);
    if (at.cell.hasGrapheme()) page.clearGrapheme(at.cell);
    if (at.cell.hyperlink) page.clearHyperlink(at.cell);
    at.cell.* = .{};
}

fn take(ops: []const u8, i: *usize, n: usize) ?[]const u8 {
    if (i.* + n > ops.len) return null;
    const slice = ops[i.*..][0..n];
    i.* += n;
    return slice;
}

test "page_gen encode decode property" {
    const testing = std.testing;
    var prng = std.Random.DefaultPrng.init(0x70616765);
    var buf: [64]u8 = undefined;
    var case: usize = 0;
    while (case < 64) : (case += 1) {
        prng.fill(&buf);
        var page = initPage(&buf) catch continue;
        defer page.deinit();
        applyOps(&page, buf[header_len..]);
        const bytes = encodePage(testing.allocator, &page) catch continue;
        defer testing.allocator.free(bytes);
        try decodePage(testing.allocator, bytes);
    }
}

test "page_gen repeated hyperlink insert does not overflow ref count" {
    const testing = std.testing;

    // AFL havoc: the same insert op on one cell. insertHyperlink/add already
    // holds a ref; a matching setHyperlink must not keep bumping past u16.
    const repeats: usize = std.math.maxInt(u16) + 2;
    const ops = try testing.allocator.alloc(u8, repeats * 3);
    defer testing.allocator.free(ops);
    var off: usize = 0;
    while (off < ops.len) : (off += 3) {
        ops[off] = 3;
        ops[off + 1] = 0;
        ops[off + 2] = 0;
    }

    var page = try initPage(&.{ 0x04, 0x02 });
    defer page.deinit();
    applyOps(&page, ops);

    const at = page.getRowAndCell(0, 0);
    const id = page.lookupHyperlink(at.cell).?;
    try testing.expect(page.hyperlink_set.refCount(page.memory, id) > 0);

    const bytes = encodePage(testing.allocator, &page) catch return;
    defer testing.allocator.free(bytes);
    try decodePage(testing.allocator, bytes);
}

test "page_gen overwrite clears grapheme hyperlink and wide pair" {
    const testing = std.testing;
    var page = try initPage(&.{ 0x04, 0x02 });
    defer page.deinit();

    applyOps(&page, &.{
        0,   0, 0, 'e',
        5,   0, 0, 3,
        1,   0, 6, 2,
        0,   0, 0, 0,
        'x', 0, 1, 0,
        'y', 0, 2, 0,
        'z', 0, 3, 0,
        'w',
    });

    const bytes = try encodePage(testing.allocator, &page);
    defer testing.allocator.free(bytes);
    try decodePage(testing.allocator, bytes);
}

test "page_gen underline rgb explicit-link and grapheme cluster encode" {
    const testing = std.testing;
    var page = try initPage(&.{ 0x04, 0x02 });
    defer page.deinit();

    applyOps(&page, &.{
        12, 0, 0, 1 | 8 | 16, // underline + strike + overline at 0,0
        13, 1, 0, 0x11, 0x22, 0x33, // RGB fg at 1,0
        14, 2, 0, 1, // explicit-id hyperlink at 2,0
        15, 3, 0, 1, // two combining marks at 3,0
    });

    const bytes = try encodePage(testing.allocator, &page);
    defer testing.allocator.free(bytes);
    try decodePage(testing.allocator, bytes);
}

test "page_gen AFL hyperlink refcount crash encodes" {
    const testing = std.testing;
    const input = @embedFile("testdata/fuzz-page-link-refcount.bin");
    var page = initPage(input) catch return;
    defer page.deinit();
    applyOps(&page, input[header_len..]);
    const bytes = encodePage(testing.allocator, &page) catch return;
    defer testing.allocator.free(bytes);
    try decodePage(testing.allocator, bytes);
}
