const builtin = @import("builtin");
const std = @import("std");
const ghostty_vt = @import("ghostty-vt");
const mem = @import("mem.zig");
const Terminal = ghostty_vt.Terminal;
const snapshot = ghostty_vt.snapshot;
const vt_feed = snapshot.vt_feed;

/// Feed regular scrollback and/or an alt-screen TUI into a Terminal, then
/// encode READY + history the way persist capture does. Any non-resource
/// encode or decode failure is an unrestorable-snapshot defect.
var fuzz_alloc: mem.FuzzAllocator(64 * 1024 * 1024) = .{};

pub export fn zig_fuzz_init() callconv(.c) void {
    fuzz_alloc.init();
}

pub export fn zig_fuzz_test(
    buf: [*]const u8,
    len: usize,
) callconv(.c) void {
    if (len == 0) return;

    fuzz_alloc.reset();
    const alloc = fuzz_alloc.allocator();
    const input = buf[0..len];
    const parsed = vt_feed.parse(input);
    const mode = parsed[0];
    const extra = parsed[1];
    const payload = parsed[2];

    const argv0 = "ghostty-fuzz";
    const argv0_windows = argv0_windows: {
        var argv0_windows_buf: [std.unicode.calcUtf16LeLen(argv0) catch unreachable]u16 = undefined;
        _ = std.unicode.utf8ToUtf16Le(&argv0_windows_buf, argv0) catch unreachable;
        break :argv0_windows argv0_windows_buf;
    };
    var threaded: std.Io.Threaded = .init(alloc, .{
        .argv0 = .init(.{ .vector = if (builtin.target.os.tag == .windows)
            &argv0_windows
        else
            &.{argv0} }),
    });
    defer threaded.deinit();

    var t = Terminal.init(threaded.io(), alloc, .{
        .cols = vt_feed.cols(mode),
        .rows = vt_feed.rows(mode),
        .max_scrollback_bytes = 4 * 1024 * 1024,
    }) catch return;
    defer t.deinit(alloc);

    var stream: ghostty_vt.TerminalStream = t.vtStream();
    defer stream.deinit();
    vt_feed.feed(&t, &stream, mode, extra, payload);

    vt_feed.persistRoundtrip(alloc, threaded.io(), &t) catch |err| switch (err) {
        error.UnrestorableSnapshot => @panic("persist snapshot failed to encode or decode"),
        error.OutOfMemory => {},
    };
}
