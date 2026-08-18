//! Benchmarks the persist store's GHOSTSNP composition, not the standalone
//! snapshot codec (`+terminal-snapshot`).
//!
//! Persist pays encode plus a fail-closed verify on every READY rewrite and
//! history batch. This bench times those paths against a full FINISH snapshot
//! of the same terminal so store-shape decisions stay empirical.
//!
//! ## Input
//!
//! `--data` names a pre-generated VT byte stream (for example from
//! `ghostty-gen ascii`). The stream is fed to a terminal during setup,
//! outside the timed region. Reuse the same file and dimensions when
//! comparing revisions.
//!
//! ## Modes
//!
//! * `noop` establishes process and setup overhead.
//! * `ready-publish` is today's READY path: `encodeReady` (encode + hydrate).
//! * `history-publish` is today's history path: `encodeHistoryPagesAll`
//!   (encode + hydrate).
//! * `history-encode` encodes the PAGE log and skips verify.
//! * `history-framing` encodes the PAGE log and verifies with `page.discard`
//!   only (proposed write-path floor).
//! * `finish-encode` encodes one complete GHOSTSNP snapshot through FINISH.
//! * `report` prints page counts and encoded sizes. Not a timing mode.
//!
//! ## Examples
//!
//!     zig build -Demit-bench -Doptimize=ReleaseFast -Demit-macos-app=false
//!     ghostty-gen ascii | head -c 1000000 > /tmp/ascii-1m.vt
//!     ghostty-bench +persisted-scrollback --mode=report --data=/tmp/ascii-1m.vt
//!     hyperfine --warmup 2 --runs 6 \
//!       'ghostty-bench +persisted-scrollback --mode=history-publish --loops=5 --data=/tmp/ascii-1m.vt' \
//!       'ghostty-bench +persisted-scrollback --mode=history-framing --loops=5 --data=/tmp/ascii-1m.vt' \
//!       'ghostty-bench +persisted-scrollback --mode=finish-encode --loops=5 --data=/tmp/ascii-1m.vt'

const PersistedScrollback = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminalpkg = @import("../terminal/main.zig");
const persist = @import("../termio/persisted_scrollback.zig");
const snapshot = terminalpkg.snapshot;
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const Terminal = terminalpkg.Terminal;
const Screen = terminalpkg.Screen;
const global = @import("../global.zig");

const log = std.log.scoped(.@"persisted-scrollback-bench");

alloc: Allocator,
opts: Options,
terminal: ?Terminal = null,
finish: std.Io.Writer.Allocating,

pub const Options = struct {
    _arena: ?std.heap.ArenaAllocator = null,

    mode: Mode = .report,
    loops: u32 = 1,
    @"terminal-rows": u16 = 24,
    @"terminal-cols": u16 = 80,
    @"max-scrollback": usize = 64 * 1024 * 1024,
    data: ?[]const u8 = null,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    noop,
    @"ready-publish",
    @"history-publish",
    @"history-encode",
    @"history-framing",
    @"finish-encode",
    report,
};

pub fn create(alloc: Allocator, opts: Options) !*PersistedScrollback {
    const ptr = try alloc.create(PersistedScrollback);
    errdefer alloc.destroy(ptr);
    ptr.* = .{
        .alloc = alloc,
        .opts = opts,
        .finish = .init(alloc),
    };
    return ptr;
}

pub fn destroy(self: *PersistedScrollback, alloc: Allocator) void {
    if (self.terminal) |*t| t.deinit(self.alloc);
    self.finish.deinit();
    alloc.destroy(self);
}

pub fn benchmark(self: *PersistedScrollback) Benchmark {
    return .init(self, .{
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .@"ready-publish" => stepReadyPublish,
            .@"history-publish" => stepHistoryPublish,
            .@"history-encode" => stepHistoryEncode,
            .@"history-framing" => stepHistoryFraming,
            .@"finish-encode" => stepFinishEncode,
            .report => stepReport,
        },
        .setupFn = setup,
        .teardownFn = teardown,
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    self.setupImpl() catch |err| {
        log.warn("failed to prepare persisted-scrollback bench err={}", .{err});
        return error.BenchmarkFailed;
    };
}

fn setupImpl(self: *PersistedScrollback) !void {
    if (self.terminal) |*t| t.deinit(self.alloc);
    self.terminal = null;
    self.terminal = try Terminal.init(global.io(), self.alloc, .{
        .cols = self.opts.@"terminal-cols",
        .rows = self.opts.@"terminal-rows",
        .max_scrollback_bytes = self.opts.@"max-scrollback",
        .max_scrollback_lines = null,
    });
    try loadCorpus(self);

    self.finish.shrinkRetainingCapacity(0);
    try snapshot.encode(
        self.alloc,
        &self.finish.writer,
        &self.terminal.?,
        .{ .continuation = .ground },
    );
}

fn teardown(ptr: *anyopaque) void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    if (self.terminal) |*t| t.deinit(self.alloc);
    self.terminal = null;
    self.finish.shrinkRetainingCapacity(0);
}

fn loadCorpus(self: *PersistedScrollback) !void {
    const data_file = try options.dataFile(self.opts.data) orelse return;
    defer data_file.close(global.io());

    var stream = self.terminal.?.vtStream();
    defer stream.deinit();

    var read_buf: [64 * 1024]u8 align(std.atomic.cache_line) = undefined;
    var file_reader = data_file.reader(global.io(), &read_buf);
    const reader = &file_reader.interface;

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&buf) catch
            return file_reader.err orelse error.ReadFailed;
        if (n == 0) return;
        stream.nextSlice(buf[0..n]);
    }
}

fn primary(self: *PersistedScrollback) *const Screen {
    const term = &self.terminal.?;
    return term.screens.get(.primary) orelse term.screens.active;
}

fn encodeHistoryUnverified(self: *PersistedScrollback) ![]u8 {
    const screen = self.primary();
    var nodes: std.ArrayListUnmanaged(*terminalpkg.PageList.List.Node) = .empty;
    defer nodes.deinit(self.alloc);

    var node: ?*terminalpkg.PageList.List.Node = screen.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) {
        try nodes.append(self.alloc, current);
    }

    var output: std.Io.Writer.Allocating = .init(self.alloc);
    errdefer output.deinit();
    var stream: snapshot.record.Writer = .init(self.alloc, &output.writer);
    defer stream.deinit();

    const header: snapshot.history.Header = .{
        .key = .primary,
        .page_count = std.math.cast(u32, nodes.items.len) orelse
            return error.HistoryTooLarge,
    };
    {
        const payload = stream.begin(.history);
        errdefer stream.cancel();
        try header.encode(payload);
        try stream.finish();
    }
    for (nodes.items) |current| {
        var preserved = try current.pagePreservingState(screen.alloc);
        defer preserved.deinit();
        try snapshot.page.encode(preserved.page(), &stream);
    }
    return output.toOwnedSlice();
}

fn verifyHistoryHydrate(alloc: Allocator, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        var decoder: snapshot.history.Decoder = undefined;
        try decoder.init(&reader);
        for (0..decoder.header.page_count) |_| {
            var decoded = try snapshot.page.decode(&reader, alloc);
            decoded.deinit();
        }
    }
}

fn verifyHistoryFraming(bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        var decoder: snapshot.history.Decoder = undefined;
        try decoder.init(&reader);
        for (0..decoder.header.page_count) |_| {
            try snapshot.page.discard(&reader);
        }
    }
}

fn stepNoop(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        std.mem.doNotOptimizeAway(&self.terminal);
    }
}

fn stepReadyPublish(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    const term = &self.terminal.?;
    for (0..self.opts.loops) |_| {
        const bytes = persist.encodeReady(self.alloc, term, .ground) catch |err| {
            log.warn("ready-publish failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        std.mem.doNotOptimizeAway(bytes);
        self.alloc.free(bytes);
    }
}

fn stepHistoryPublish(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        const bytes = persist.encodeHistoryPagesAll(self.alloc, self.primary()) catch |err| {
            log.warn("history-publish failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        std.mem.doNotOptimizeAway(bytes);
        self.alloc.free(bytes);
    }
}

fn stepHistoryEncode(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        const bytes = self.encodeHistoryUnverified() catch |err| {
            log.warn("history-encode failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        std.mem.doNotOptimizeAway(bytes);
        self.alloc.free(bytes);
    }
}

fn stepHistoryFraming(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        const bytes = self.encodeHistoryUnverified() catch |err| {
            log.warn("history-framing encode failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        defer self.alloc.free(bytes);
        verifyHistoryFraming(bytes) catch |err| {
            log.warn("history-framing verify failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        std.mem.doNotOptimizeAway(bytes);
    }
}

fn stepFinishEncode(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    const term = &self.terminal.?;
    for (0..self.opts.loops) |_| {
        self.finish.shrinkRetainingCapacity(0);
        snapshot.encode(
            self.alloc,
            &self.finish.writer,
            term,
            .{ .continuation = .ground },
        ) catch |err| {
            log.warn("finish-encode failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        std.mem.doNotOptimizeAway(self.finish.written());
    }
}

fn stepReport(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PersistedScrollback = @ptrCast(@alignCast(ptr));
    const term = &self.terminal.?;
    const screen = self.primary();
    const pages = persist.countHistoryPages(screen);

    const ready = persist.encodeReady(self.alloc, term, .ground) catch |err| {
        log.warn("report ready failed err={}", .{err});
        return error.BenchmarkFailed;
    };
    defer self.alloc.free(ready);

    const history = persist.encodeHistoryPagesAll(self.alloc, screen) catch |err| {
        log.warn("report history failed err={}", .{err});
        return error.BenchmarkFailed;
    };
    defer self.alloc.free(history);

    verifyHistoryHydrate(self.alloc, history) catch |err| {
        log.warn("report hydrate failed err={}", .{err});
        return error.BenchmarkFailed;
    };
    verifyHistoryFraming(history) catch |err| {
        log.warn("report framing failed err={}", .{err});
        return error.BenchmarkFailed;
    };

    std.debug.print(
        "persisted-scrollback cols={d} rows={d} history_pages={d} ready_bytes={d} history_bytes={d} finish_bytes={d}\n",
        .{
            self.opts.@"terminal-cols",
            self.opts.@"terminal-rows",
            pages,
            ready.len,
            history.len,
            self.finish.written().len,
        },
    );
}

test PersistedScrollback {
    const testing = std.testing;
    const impl: *PersistedScrollback = try .create(testing.allocator, .{});
    defer impl.destroy(testing.allocator);
    const bench = impl.benchmark();
    _ = try bench.run(.once);
}
