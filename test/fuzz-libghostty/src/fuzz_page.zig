const std = @import("std");
const ghostty_vt = @import("ghostty-vt");
const mem = @import("mem.zig");

/// Structure-aware PAGE encode → decode. Input is page_gen bytecode.
/// A successful encode that fails to decode is the persist framing defect.
var fuzz_alloc: mem.FuzzAllocator(16 * 1024 * 1024) = .{};

pub export fn zig_fuzz_init() callconv(.c) void {
    fuzz_alloc.init();
}

pub export fn zig_fuzz_test(
    buf: [*]const u8,
    len: usize,
) callconv(.c) void {
    fuzz_alloc.reset();
    const alloc = fuzz_alloc.allocator();
    const input = buf[0..len];

    var page = ghostty_vt.snapshot.page_gen.initPage(input) catch return;
    defer page.deinit();
    ghostty_vt.snapshot.page_gen.applyOps(&page, input[ghostty_vt.snapshot.page_gen.header_len..]);
    const bytes = ghostty_vt.snapshot.page_gen.encodePage(alloc, &page) catch return;
    defer alloc.free(bytes);
    ghostty_vt.snapshot.page_gen.decodePage(alloc, bytes) catch
        @panic("encoded PAGE failed to decode");
}
