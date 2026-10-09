//! Session-directory persistence for terminal scrollback.
//!
//! On-disk layout (GHOSTSNP codec + product store):
//!
//! ```text
//! …/ghostty/session/{session_id}/
//!   manifest          # atomic commit pointer: generation, slots, fingerprints
//!   ready.{0,1}.gsnp  # alternating READY checkpoints
//!   history.{0,1}     # HISTORY + PAGE newest→oldest; active epoch appends
//! ```
//!
//! Capture uses upstream `terminal.snapshot` record codecs only (no private
//! cell packing). Steady-state appends encode only new complete history
//! pages as a HISTORY sequence via `page.encode` + `pagePreservingState`.
//! Active/terminal state is rewritten as a READY prefix on its own interval.
//!
//! Requirements and decisions: `src/termio/SPEC.md`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const terminalpkg = @import("../terminal/main.zig");
const snapshot = terminalpkg.snapshot;
const Terminal = terminalpkg.Terminal;
const Screen = terminalpkg.Screen;
const ScreenKey = terminalpkg.ScreenSet.Key;
const LimitedAllocator = @import("../datastruct/main.zig").LimitedAllocator;

const global = @import("../global.zig");

extern "c" fn setenv(name: ?[*:0]const u8, value: ?[*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: ?[*:0]const u8) c_int;

const log = std.log.scoped(.persisted_scrollback);
threadlocal var io_context_override: ?std.Io = null;

fn ioContext() std.Io {
    if (io_context_override) |io_| return io_;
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
const stale_session_cleanup_max_entries: usize = 4_096;
const stale_session_cleanup_max_session_entries: usize = 32;
const session_lock_namespace = ".locks";
const session_cleanup_namespace = ".cleanup";
const write_telemetry_report_interval_seconds: i64 = 60;

var write_telemetry_bytes: std.atomic.Value(u64) = .init(0);
var write_telemetry_last_report_timestamp: std.atomic.Value(i64) = .init(0);
var write_telemetry_active_sessions: std.atomic.Value(usize) = .init(0);

/// Serializes tests that temporarily replace the process-global state root.
/// This is public only so Termio's integration tests share the same boundary.
pub const TestEnvironmentGuard = struct {
    allocator: Allocator,
    io: std.Io,
    previous_xdg_state_home: ?[:0]u8,

    pub fn init(allocator: Allocator, io: std.Io) !TestEnvironmentGuard {
        test_environment_mutex.lockUncancelable(io);
        errdefer test_environment_mutex.unlock(io);

        return .{
            .allocator = allocator,
            .io = io,
            .previous_xdg_state_home = if (envGet("XDG_STATE_HOME")) |value|
                try allocator.dupeZ(u8, value)
            else
                null,
        };
    }

    pub fn deinit(self: *TestEnvironmentGuard) void {
        if (self.previous_xdg_state_home) |value| {
            _ = setenv("XDG_STATE_HOME", value.ptr, 1);
            self.allocator.free(value);
        } else {
            _ = unsetenv("XDG_STATE_HOME");
        }
        test_environment_mutex.unlock(self.io);
        self.* = undefined;
    }
};

var test_environment_mutex: std.Io.Mutex = .init;

/// Product session-store layout version. Independent of GHOSTSNP wire version
/// inside READY slots / PAGE records. Fail-closed exact match only.
pub const store_version: u16 = 1;

/// Manifest magic for the GHOSTSNP-backed session store. Mismatch ⇒ reject.
const magic_manifest = "GSSM";
// Manifest fingerprints are store-level BLAKE3 values, independent of the
// snapshot codec's record framing and digest helpers.
const Digest = [std.crypto.hash.Blake3.digest_length]u8;
const manifest_size: usize = 4 + 2 + 8 + 1 + 1 + 2 + 2 + 4 + 8 + 8 + @sizeOf(Digest) + 8 + @sizeOf(Digest);

const Slot = enum(u8) {
    zero = 0,
    one = 1,

    fn other(self: Slot) Slot {
        return if (self == .zero) .one else .zero;
    }

    fn readyFile(self: Slot) []const u8 {
        return if (self == .zero) "ready.0.gsnp" else "ready.1.gsnp";
    }

    fn historyFile(self: Slot) []const u8 {
        return if (self == .zero) "history.0" else "history.1";
    }
};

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
    ready_slot: Slot = .zero,
    history_slot: Slot = .zero,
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
        try writer.writeByte(@intFromEnum(self.ready_slot));
        try writer.writeByte(@intFromEnum(self.history_slot));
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
        const generation = try readInt(reader, u64);
        const ready_slot = std.enums.fromInt(Slot, try readInt(reader, u8)) orelse
            return error.InvalidManifest;
        const history_slot = std.enums.fromInt(Slot, try readInt(reader, u8)) orelse
            return error.InvalidManifest;
        return .{
            .generation = generation,
            .ready_slot = ready_slot,
            .history_slot = history_slot,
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

pub const FileFingerprint = struct {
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
    /// One HISTORY sequence to append (oldest batch first on disk).
    append: []const u8,
    /// Full file replacement (HISTORY + PAGE newest→oldest).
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
    /// When non-null, atomically write the inactive READY slot.
    ready: ?[]const u8 = null,
    history_primary: HistoryWrite = .none,
    /// Required for append so publication can extend the already-validated
    /// BLAKE3 state without rereading the committed history prefix.
    history_fingerprint: ?FileFingerprint = null,
    /// A READY-only or append capture derived from an established generation
    /// must not silently manufacture a new empty generation if its commit
    /// pointer disappears or becomes corrupt between capture and publish.
    requires_committed_manifest: bool = false,

    pub fn deinit(self: *Capture, alloc: Allocator) void {
        if (self.ready) |bytes| alloc.free(bytes);
        self.history_primary.deinit(alloc);
        self.* = undefined;
    }
};

pub const PublishProgress = struct {
    manifest_committed: bool = false,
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

const PublishInterruption = enum {
    after_data_files,
    after_manifest_replace,
};

const RegisteredSessionOwner = enum {
    surface,
    cleanup,
};

const RegisteredSession = struct {
    root: []u8,
    id: []u8,
    owner: RegisteredSessionOwner,
};

/// Live per-id ownership registry. Cleanup publishes a transient owner before
/// filesystem work so a new surface cannot register in the check/delete gap.
var registered_sessions_mu: std.Io.Mutex = .init;
var registered_sessions: std.ArrayListUnmanaged(RegisteredSession) = .empty;

fn sessionIdsEqual(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn registeredSessionIndexLocked(root: []const u8, session_id: []const u8) ?usize {
    for (registered_sessions.items, 0..) |registered, index| {
        if (std.mem.eql(u8, registered.root, root) and
            sessionIdsEqual(registered.id, session_id)) return index;
    }
    return null;
}

fn registerSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
    owner: RegisteredSessionOwner,
) !void {
    const gpa = std.heap.page_allocator;
    const root = try sessionBaseDir(gpa, persisted_scrollback_root);
    defer gpa.free(root);
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    if (registeredSessionIndexLocked(root, session_id)) |index| {
        return if (registered_sessions.items[index].owner == .cleanup and owner == .surface)
            error.SessionCleanupInProgress
        else
            error.SessionAlreadyActive;
    }

    const root_copy = try gpa.dupe(u8, root);
    errdefer gpa.free(root_copy);
    const id_copy = try gpa.dupe(u8, session_id);
    registered_sessions.append(gpa, .{
        .root = root_copy,
        .id = id_copy,
        .owner = owner,
    }) catch {
        gpa.free(id_copy);
        return error.OutOfMemory;
    };
    if (owner == .surface)
        _ = write_telemetry_active_sessions.fetchAdd(1, .monotonic);
}

fn unregisterSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
    owner: RegisteredSessionOwner,
) void {
    const gpa = std.heap.page_allocator;
    const root = sessionBaseDir(gpa, persisted_scrollback_root) catch return;
    defer gpa.free(root);
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    const index = registeredSessionIndexLocked(root, session_id) orelse return;
    if (registered_sessions.items[index].owner != owner) return;

    const removed = registered_sessions.swapRemove(index);
    gpa.free(removed.root);
    std.heap.page_allocator.free(removed.id);
    if (owner == .surface) {
        const previous = write_telemetry_active_sessions.fetchSub(1, .monotonic);
        if (previous == 0) write_telemetry_active_sessions.store(0, .monotonic);
    }
}

pub fn registerActiveSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) !void {
    try registerSessionId(persisted_scrollback_root, session_id, .surface);
}

pub fn registerActiveSessionIdRetrying(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
    attempt_count: usize,
    retry_delay_ms: i64,
) !void {
    std.debug.assert(attempt_count > 0);
    for (0..attempt_count) |attempt| {
        return registerActiveSessionId(persisted_scrollback_root, session_id) catch |err| switch (err) {
            error.SessionCleanupInProgress => {
                if (attempt + 1 == attempt_count) return err;
                try std.Io.sleep(
                    ioContext(),
                    .fromMilliseconds(retry_delay_ms),
                    .awake,
                );
                continue;
            },
            else => return err,
        };
    }
    unreachable;
}

pub fn unregisterActiveSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) void {
    unregisterSessionId(persisted_scrollback_root, session_id, .surface);
}

fn registerCleanupSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) !void {
    try registerSessionId(persisted_scrollback_root, session_id, .cleanup);
}

fn unregisterCleanupSessionId(
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) void {
    unregisterSessionId(persisted_scrollback_root, session_id, .cleanup);
}

/// Caller owns the returned slice and each inner string (`alloc`).
pub fn snapshotRegisteredSessionIds(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
) ![]const []const u8 {
    const root = try sessionBaseDir(alloc, persisted_scrollback_root);
    defer alloc.free(root);
    registered_sessions_mu.lockUncancelable(ioContext());
    defer registered_sessions_mu.unlock(ioContext());
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |s| alloc.free(s);
        out.deinit(alloc);
    }
    try out.ensureTotalCapacity(alloc, registered_sessions.items.len);
    for (registered_sessions.items) |registered| {
        if (registered.owner != .surface or
            !std.mem.eql(u8, registered.root, root)) continue;
        const copy = try alloc.dupe(u8, registered.id);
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

pub const HistoryPageInspection = struct {
    pending_pages: usize,
    inspected_pages: usize,
    previous_found: bool,
    oldest_serial: ?u64,
    newest_serial: ?u64,
};

/// Inspect only pages newer than `previous_newest_serial`. A steady capture
/// therefore visits O(new pages); a missing marker reports an epoch break and
/// lets the caller choose a full rewrite.
pub fn inspectHistoryPagesSince(
    screen: *const Screen,
    previous_newest_serial: ?u64,
) HistoryPageInspection {
    const active_top = screen.pages.getTopLeft(.active).node;
    const newest = active_top.prev;
    const oldest_serial = if (newest != null) screen.pages.pages.first.?.serial else null;

    var pending_pages: usize = 0;
    var inspected_pages: usize = 0;
    var node = newest;
    while (node) |current| : (node = current.prev) {
        inspected_pages += 1;
        if (previous_newest_serial) |previous| {
            if (current.serial == previous) return .{
                .pending_pages = pending_pages,
                .inspected_pages = inspected_pages,
                .previous_found = true,
                .oldest_serial = oldest_serial,
                .newest_serial = if (newest) |value| value.serial else null,
            };
        }
        pending_pages += 1;
    }

    return .{
        .pending_pages = pending_pages,
        .inspected_pages = inspected_pages,
        .previous_found = previous_newest_serial == null,
        .oldest_serial = oldest_serial,
        .newest_serial = if (newest) |value| value.serial else null,
    };
}

/// Encode the READY prefix with the primary screen and any captured alternate
/// screen. Alternate content is flattened into primary scrollback by restore;
/// it is not resumed as an active TUI surface.
pub fn encodeReady(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
) ![]u8 {
    return encodeReadyWithLimit(
        alloc,
        term,
        continuation,
        ready_file_max_size,
    );
}

fn encodeReadyWithLimit(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
    limit: usize,
) ![]u8 {
    return encodeReadyWithLimits(alloc, term, continuation, limit, limit);
}

fn encodeReadyWithLimits(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
    output_limit: usize,
    scratch_limit: usize,
) ![]u8 {
    var output_limiter: LimitedAllocator = .init(alloc, output_limit);
    var scratch_limiter: LimitedAllocator = .init(alloc, scratch_limit);
    var output: std.Io.Writer.Allocating = .init(output_limiter.allocator());
    errdefer output.deinit();

    var stream: snapshot.record.Writer = .init(
        scratch_limiter.allocator(),
        &output.writer,
    );
    defer stream.deinit();

    const encode_error: ?anyerror = encode: {
        snapshot.envelope.encode(stream.writer()) catch |err| break :encode err;
        snapshot.terminal.encodePrimaryWithAlternate(term, &stream) catch |err| break :encode err;

        const primary = term.screens.get(.primary) orelse term.screens.active;
        snapshot.screen.encode(primary, .primary, &stream) catch |err| break :encode err;
        if (term.screens.active_key == .alternate) {
            if (term.screens.get(.alternate)) |alternate| {
                snapshot.screen.encode(alternate, .alternate, &stream) catch |err| break :encode err;
            }
        }

        snapshot.continuation.encode(continuation, &stream) catch |err| break :encode err;
        snapshot.checkpoint.encode(.ready, &stream) catch |err| break :encode err;
        break :encode null;
    };
    if (encode_error) |err| {
        if (output_limiter.limit_exceeded or scratch_limiter.limit_exceeded)
            return error.ReadyTooLarge;
        return err;
    }

    const owned = output.toOwnedSlice() catch |err| {
        if (output_limiter.limit_exceeded or scratch_limiter.limit_exceeded)
            return error.ReadyTooLarge;
        return err;
    };
    if (owned.len > output_limit) {
        alloc.free(owned);
        return error.ReadyTooLarge;
    }
    errdefer alloc.free(owned);
    try verifyReadyPrefix(alloc, owned);
    return owned;
}

/// Encode one complete GHOSTSNP snapshot through FINISH for epoch/quit.
///
/// Uses the same visible-alternate rule as READY: an allocated but inactive
/// alternate screen is omitted so restore cannot flatten stale TUI content.
pub fn encodeFinish(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
) ![]u8 {
    return encodeFinishWithLimits(alloc, term, continuation, ready_file_max_size, ready_file_max_size);
}

fn encodeFinishWithLimits(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
    output_limit: usize,
    scratch_limit: usize,
) ![]u8 {
    var output_limiter: LimitedAllocator = .init(alloc, output_limit);
    var scratch_limiter: LimitedAllocator = .init(alloc, scratch_limit);
    var output: std.Io.Writer.Allocating = .init(output_limiter.allocator());
    errdefer output.deinit();

    var stream: snapshot.record.Writer = .init(
        scratch_limiter.allocator(),
        &output.writer,
    );
    defer stream.deinit();

    const encode_error: ?anyerror = encode: {
        snapshot.envelope.encode(stream.writer()) catch |err| break :encode err;
        snapshot.terminal.encodePrimaryWithAlternate(term, &stream) catch |err| break :encode err;

        const primary = term.screens.get(.primary) orelse term.screens.active;
        snapshot.screen.encode(primary, .primary, &stream) catch |err| break :encode err;
        const include_alternate = term.screens.active_key == .alternate;
        if (include_alternate) {
            if (term.screens.get(.alternate)) |alternate| {
                snapshot.screen.encode(alternate, .alternate, &stream) catch |err| break :encode err;
            }
        }

        snapshot.continuation.encode(continuation, &stream) catch |err| break :encode err;
        snapshot.checkpoint.encode(.ready, &stream) catch |err| break :encode err;
        snapshot.history.encode(primary, .primary, &stream) catch |err| break :encode err;
        if (include_alternate) {
            if (term.screens.get(.alternate)) |alternate| {
                snapshot.history.encode(alternate, .alternate, &stream) catch |err| break :encode err;
            }
        }
        snapshot.checkpoint.encode(.finish, &stream) catch |err| break :encode err;
        break :encode null;
    };
    if (encode_error) |err| {
        if (output_limiter.limit_exceeded or scratch_limiter.limit_exceeded)
            return error.ReadyTooLarge;
        return err;
    }

    const owned = output.toOwnedSlice() catch |err| {
        if (output_limiter.limit_exceeded or scratch_limiter.limit_exceeded)
            return error.ReadyTooLarge;
        return err;
    };
    if (owned.len > output_limit) {
        alloc.free(owned);
        return error.ReadyTooLarge;
    }
    errdefer alloc.free(owned);
    try verifyFinishSnapshot(alloc, owned);
    return owned;
}

/// Epoch/quit capture: FINISH ready slot plus a matching primary HISTORY
/// replace capped to `history_limit`. Restore of FINISH ignores the history
/// file; the replace is what later READY-only checkpoints apply.
pub const FinishCapture = struct {
    ready: []u8,
    history: []u8,
    history_pages: usize,

    pub fn deinit(self: *FinishCapture, alloc: Allocator) void {
        alloc.free(self.ready);
        alloc.free(self.history);
        self.* = undefined;
    }
};

pub fn encodeFinishCapture(
    alloc: Allocator,
    term: *const Terminal,
    continuation: snapshot.Continuation,
    history_limit: usize,
) !FinishCapture {
    const ready = try encodeFinish(alloc, term, continuation);
    errdefer alloc.free(ready);
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const encoded = try encodeHistoryPagesUpToLimit(alloc, primary, history_limit);
    return .{
        .ready = ready,
        .history = encoded.bytes,
        .history_pages = encoded.pages,
    };
}

fn verifyFinishSnapshot(alloc: Allocator, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoded = snapshot.decodeExact(alloc, ioContext(), &reader, .{
        .max_continuation_bytes = 1024 * 1024,
    }) catch |err| {
        log.warn("persisted scrollback finish verification failed err={}", .{err});
        return error.UnrestorableSnapshot;
    };
    decoded.deinit(alloc);
}

pub fn readySlotIsFinishSnapshot(bytes: []const u8) bool {
    return (snapshotLastRecordTag(bytes) catch return false) == .finish;
}

fn committedReadyIsFinishSnapshot(dir: *std.Io.Dir, committed: Manifest) !bool {
    if (committed.ready_size == 0) return false;
    const bytes = try readCommittedReady(dir, committed);
    defer std.heap.page_allocator.free(bytes);
    const tag = snapshotLastRecordTag(bytes) catch |err| {
        log.warn(
            "persisted scrollback finish classification failed phase=committed_ready err={}",
            .{err},
        );
        return err;
    };
    return tag == .finish;
}

fn committedFinishHoldsHistoryPages(dir: *std.Io.Dir, committed: Manifest) !bool {
    if (committed.ready_size == 0) return false;
    const bytes = try readCommittedReady(dir, committed);
    defer std.heap.page_allocator.free(bytes);
    const pages = snapshotHistoryPageCount(bytes) catch |err| {
        log.warn(
            "persisted scrollback finish classification failed phase=committed_history err={}",
            .{err},
        );
        return err;
    };
    return pages > 0;
}

fn readCommittedReady(dir: *std.Io.Dir, committed: Manifest) ![]u8 {
    if (committed.ready_size == 0) return error.EndOfStream;
    const alloc = std.heap.page_allocator;
    return readFilePrefix(
        alloc,
        dir,
        committed.ready_slot.readyFile(),
        @intCast(committed.ready_size),
    ) catch |err| {
        log.warn(
            "persisted scrollback finish classification failed phase=committed_ready err={}",
            .{err},
        );
        return err;
    };
}

fn snapshotHistoryPageCount(bytes: []const u8) !u32 {
    var reader: std.Io.Reader = .fixed(bytes);
    try snapshot.envelope.decode(&reader);
    var pages: u32 = 0;
    while (reader.seek < bytes.len) {
        var rec: snapshot.record.Reader = undefined;
        try rec.init(&reader);
        var payload = rec.payloadReader();
        if (rec.header.tag == .history) {
            const header = try snapshot.history.Header.decode(payload);
            pages = std.math.add(u32, pages, header.page_count) catch
                return error.HistoryPageCountOverflow;
        }
        _ = try payload.discardRemaining();
        try rec.finish();
    }
    return pages;
}

fn snapshotLastRecordTag(bytes: []const u8) !snapshot.record.Tag {
    var reader: std.Io.Reader = .fixed(bytes);
    try snapshot.envelope.decode(&reader);
    var last: ?snapshot.record.Tag = null;
    while (reader.seek < bytes.len) {
        var rec: snapshot.record.Reader = undefined;
        try rec.init(&reader);
        last = rec.header.tag;
        try rec.payloadReader().discardAll(rec.header.payload_len);
        try rec.finish();
    }
    return last orelse error.EmptySnapshot;
}

fn verifyReadyPrefix(alloc: Allocator, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoder: snapshot.Decoder = .init(&reader);
    var decoded = decoder.ready(alloc, ioContext(), .{
        .max_continuation_bytes = 1024 * 1024,
    }) catch |err| {
        log.warn("persisted scrollback ready verification failed err={}", .{err});
        return error.UnrestorableSnapshot;
    };
    decoded.deinit(alloc);
}

fn verifyHistoryPages(alloc: Allocator, bytes: []const u8) !void {
    _ = alloc;
    if (bytes.len == 0) return;
    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        discardHistorySequence(&reader) catch |err| {
            log.warn("persisted scrollback history verification failed err={}", .{err});
            return error.UnrestorableSnapshot;
        };
    }
}

fn discardHistorySequence(reader: *std.Io.Reader) !void {
    var decoder: snapshot.history.Decoder = undefined;
    try decoder.init(reader);
    for (0..decoder.header.page_count) |_| {
        try snapshot.page.discard(reader);
    }
}

fn encodeHistoryHeader(
    stream: *snapshot.record.Writer,
    page_count: u32,
) !void {
    const header: snapshot.history.Header = .{
        .key = .primary,
        .page_count = page_count,
    };
    const payload = stream.begin(.history);
    errdefer stream.cancel();
    try header.encode(payload);
    try stream.finish();
}

/// Encode `take` newest history pages as one GHOSTSNP HISTORY sequence
/// (HISTORY + PAGE newest→oldest). Uses `pagePreservingState`.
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

    try encodeHistoryHeader(&stream, @intCast(nodes.items.len));
    for (nodes.items) |current| {
        var preserved = try current.pagePreservingState(screen.alloc);
        defer preserved.deinit();
        try snapshot.page.encode(preserved.page(), &stream);
    }

    const owned = try output.toOwnedSlice();
    verifyHistoryPages(alloc, owned) catch |err| {
        alloc.free(owned);
        return err;
    };
    return owned;
}

/// Encode all history pages as one GHOSTSNP HISTORY sequence.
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

/// Encode at most `max_pages` of the newest complete history pages that fit
/// within `limit` bytes. The first pass measures the HISTORY record plus one
/// PAGE at a time; the second emits HISTORY + PAGE newest→oldest. Peak
/// aggregate output is bounded by `limit` plus one record scratch buffer.
pub fn encodeNewestHistoryPagesUpToLimit(
    alloc: Allocator,
    screen: *const Screen,
    max_pages: usize,
    limit: usize,
) !EncodedHistory {
    const Node = terminalpkg.PageList.List.Node;
    var selected: std.ArrayListUnmanaged(*Node) = .empty;
    defer selected.deinit(alloc);

    var measure_buffer: [4096]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&measure_buffer);
    var measure_stream: snapshot.record.Writer = .init(alloc, &discarding.writer);
    defer measure_stream.deinit();

    const history_header_size = blk: {
        const before = discarding.fullCount();
        try encodeHistoryHeader(&measure_stream, 0);
        break :blk std.math.cast(usize, discarding.fullCount() - before) orelse
            return error.HistoryTooLarge;
    };
    if (history_header_size > limit) return .{
        .bytes = try alloc.alloc(u8, 0),
        .pages = 0,
    };

    var encoded_size: usize = history_header_size;
    var node: ?*Node = screen.pages.getTopLeft(.active).node.prev;
    while (node) |current| : (node = current.prev) {
        if (selected.items.len == max_pages) break;
        const before = discarding.fullCount();
        var preserved = try current.pagePreservingState(screen.alloc);
        defer preserved.deinit();
        try snapshot.page.encode(preserved.page(), &measure_stream);
        const record_size = std.math.cast(usize, discarding.fullCount() - before) orelse
            return error.HistoryTooLarge;
        if (record_size > limit -| encoded_size) break;
        try selected.append(alloc, current);
        encoded_size += record_size;
    }
    if (selected.items.len == 0) return .{
        .bytes = try alloc.alloc(u8, 0),
        .pages = 0,
    };

    const bytes = try alloc.alloc(u8, encoded_size);
    errdefer alloc.free(bytes);
    var output: std.Io.Writer = .fixed(bytes);
    var stream: snapshot.record.Writer = .init(alloc, &output);
    defer stream.deinit();
    try encodeHistoryHeader(&stream, @intCast(selected.items.len));
    for (selected.items) |current| {
        var preserved = try current.pagePreservingState(screen.alloc);
        defer preserved.deinit();
        try snapshot.page.encode(preserved.page(), &stream);
    }
    std.debug.assert(output.end == encoded_size);
    try verifyHistoryPages(alloc, bytes);
    return .{ .bytes = bytes, .pages = selected.items.len };
}

pub fn encodeHistoryPagesUpToLimit(
    alloc: Allocator,
    screen: *const Screen,
    limit: usize,
) !EncodedHistory {
    return encodeNewestHistoryPagesUpToLimit(
        alloc,
        screen,
        std.math.maxInt(usize),
        limit,
    );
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
    return publishImpl(session_dir, capture, progress, null);
}

fn publishInterruptedForTest(
    session_dir: []const u8,
    capture: Capture,
    interruption: PublishInterruption,
) !void {
    var progress: PublishProgress = .{};
    return publishImpl(session_dir, capture, &progress, interruption);
}

fn publishInterruptedWithProgressForTest(
    session_dir: []const u8,
    capture: Capture,
    progress: *PublishProgress,
    interruption: PublishInterruption,
) !void {
    return publishImpl(session_dir, capture, progress, interruption);
}

fn publishImpl(
    session_dir: []const u8,
    capture: Capture,
    progress: *PublishProgress,
    interruption: ?PublishInterruption,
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
    var dir = try openSessionDir(session_dir, true);
    defer dir.close(ioContext());
    try secureDirectory(&dir);

    const committed = readManifest(&dir) catch {
        if (capture.requires_committed_manifest)
            return error.CommittedManifestUnavailable;
        return publishWithoutCommittedManifest(
            &dir,
            capture,
            progress,
            interruption,
        );
    };

    return publishWithCommittedManifest(
        &dir,
        capture,
        committed,
        progress,
        interruption,
    );
}

fn publishWithoutCommittedManifest(
    dir: *std.Io.Dir,
    capture: Capture,
    progress: *PublishProgress,
    interruption: ?PublishInterruption,
) !void {
    return publishGeneration(dir, capture, null, progress, interruption);
}

fn publishWithCommittedManifest(
    dir: *std.Io.Dir,
    capture: Capture,
    committed: Manifest,
    progress: *PublishProgress,
    interruption: ?PublishInterruption,
) !void {
    return publishGeneration(dir, capture, committed, progress, interruption);
}

fn publishGeneration(
    dir: *std.Io.Dir,
    capture: Capture,
    committed: ?Manifest,
    progress: *PublishProgress,
    interruption: ?PublishInterruption,
) !void {
    var manifest = capture.manifest;

    // READY and replacement history use the inactive slot. The old manifest
    // therefore remains a complete commit pointer until its atomic rewrite.
    if (capture.ready) |ready| {
        manifest.ready_slot = if (committed) |old| old.ready_slot.other() else .zero;
        recordWriteTelemetry(try writeFileAtomic(dir, manifest.ready_slot.readyFile(), ready));
        progress.ready_written = true;
        manifest.ready_size = ready.len;
        manifest.ready_digest = digestBytes(ready);
    } else if (committed) |old| {
        manifest.ready_slot = old.ready_slot;
        manifest.ready_size = old.ready_size;
        manifest.ready_digest = old.ready_digest;
    } else {
        return error.MissingReadyCheckpoint;
    }

    switch (capture.history_primary) {
        .none => if (committed) |old| {
            manifest.history_slot = old.history_slot;
            manifest.history_size = old.history_size;
            manifest.history_digest = old.history_digest;
            progress.history_primary_size_after = old.history_size;
        } else {
            const empty = emptyFingerprint();
            manifest.history_slot = .zero;
            manifest.history_size = empty.size;
            manifest.history_digest = empty.digest;
        },
        .replace => |bytes| {
            manifest.history_slot = if (committed) |old| old.history_slot.other() else .zero;
            recordWriteTelemetry(try writeFileAtomic(
                dir,
                manifest.history_slot.historyFile(),
                bytes,
            ));
            const fingerprint: FileFingerprint = .{
                .size = @intCast(bytes.len),
                .digest = digestBytes(bytes),
            };
            manifest.history_size = fingerprint.size;
            manifest.history_digest = fingerprint.digest;
            progress.history_primary_written = true;
            progress.history_primary_size_after = fingerprint.size;
        },
        .append => |bytes| {
            const old = committed orelse return error.AppendWithoutCommittedHistory;
            const fingerprint = capture.history_fingerprint orelse
                return error.MissingHistoryFingerprint;
            if (fingerprint.size != old.history_size + bytes.len)
                return error.InvalidHistoryFingerprint;

            manifest.history_slot = old.history_slot;
            const size_after = try appendFileCommitted(
                dir,
                manifest.history_slot.historyFile(),
                old.history_size,
                bytes,
            );
            recordWriteTelemetry(bytes.len);
            manifest.history_size = fingerprint.size;
            manifest.history_digest = fingerprint.digest;
            progress.history_primary_written = bytes.len > 0;
            progress.history_primary_size_after = size_after;
        },
    }

    // Restore of FINISH ignores the history file. Replacing that slot with a
    // non-FINISH ready while the resulting history is empty would drop every
    // page only the superseded FINISH held. A viewport-only FINISH has no
    // HISTORY pages; READY-only over that empty log is a complete successor.
    if (committed) |old| {
        if (capture.ready) |ready| {
            if (manifest.history_size == 0 and !readySlotIsFinishSnapshot(ready)) {
                if (try committedReadyIsFinishSnapshot(dir, old)) {
                    if (try committedFinishHoldsHistoryPages(dir, old)) {
                        log.warn(
                            "persisted scrollback publish refused phase=finish_successor reason=history_drop",
                            .{},
                        );
                        return error.FinishHistoryDropped;
                    }
                }
            }
        }
    }

    try syncDirectory(dir);
    if (interruption == .after_data_files) return error.TestPublishInterrupted;

    // Manifest is the only commit point. Both slots it selects have already
    // reached stable storage, while its prior value still selects untouched
    // READY/replacement-history data or the committed history prefix.
    var man_buf: [manifest_size]u8 = undefined;
    var man_writer: std.Io.Writer = .fixed(&man_buf);
    try manifest.encode(&man_writer);
    recordWriteTelemetry(try writeFileAtomic(dir, file_manifest, man_writer.buffered()));
    // Atomic replacement is the visible commit point. Record it before the
    // directory sync so callers can reconcile the published generation even
    // when that final durability step reports an ambiguous error.
    progress.manifest_committed = true;
    if (interruption == .after_manifest_replace) return error.TestPublishInterrupted;
    try syncDirectory(dir);

    // Once the new manifest is durable, its superseded selected slots are no
    // longer needed for recovery. Remove them best-effort so the alternating
    // layout does not double steady-state transcript storage.
    if (committed) |old| {
        if (old.ready_slot != manifest.ready_slot)
            deleteSupersededFile(dir, old.ready_slot.readyFile());
        if (old.history_slot != manifest.history_slot)
            deleteSupersededFile(dir, old.history_slot.historyFile());
    }
}

pub fn load(
    alloc: Allocator,
    session_dir: []const u8,
    limits: Limits,
) !Loaded {
    var dir = try openSessionDir(session_dir, true);
    defer dir.close(ioContext());

    const manifest = try readManifest(&dir);
    try secureRecognizedLayout(&dir, manifest);

    const ready_bytes = try readFileCapped(
        alloc,
        &dir,
        manifest.ready_slot.readyFile(),
        limits.ready,
    );
    errdefer alloc.free(ready_bytes);

    const ready_digest = digestBytes(ready_bytes);
    if (ready_bytes.len != manifest.ready_size or
        !std.mem.eql(u8, &ready_digest, &manifest.ready_digest))
    {
        return error.ReadyManifestMismatch;
    }

    if (manifest.history_size > limits.history) return error.FileTooLarge;
    const history_primary = readFilePrefix(
        alloc,
        &dir,
        manifest.history_slot.historyFile(),
        @intCast(manifest.history_size),
    ) catch |err| switch (err) {
        error.FileNotFound => if (manifest.history_size == 0)
            try alloc.alloc(u8, 0)
        else
            return err,
        else => return err,
    };
    errdefer alloc.free(history_primary);

    const history_digest = digestBytes(history_primary);
    if (!std.mem.eql(u8, &history_digest, &manifest.history_digest)) {
        return error.HistoryManifestMismatch;
    }

    if (!readySlotIsFinishSnapshot(ready_bytes)) {
        const history_pages = try countHistoryPageRecords(history_primary);
        if (history_pages != manifest.history_pages_primary) {
            return error.HistoryManifestMismatch;
        }
    }

    return .{
        .manifest = manifest,
        .ready_bytes = ready_bytes,
        .history_primary = history_primary,
    };
}

fn countHistoryPageRecords(bytes: []const u8) !u32 {
    if (bytes.len == 0) return 0;
    var count: u32 = 0;
    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        var decoder: snapshot.history.Decoder = undefined;
        try decoder.init(&reader);
        for (0..decoder.header.page_count) |_| {
            try snapshot.page.discard(&reader);
            count = std.math.add(u32, count, 1) catch return error.HistoryPageCountOverflow;
        }
    }
    return count;
}

/// Restore a Terminal from loaded session bytes.
///
/// Uses `Decoder.ready` for the READY prefix, then applies each HISTORY
/// sequence in codec order (newest PAGE first within a sequence). Multiple
/// appended sequences are applied newest-batch-first. Caller owns the Terminal
/// and must replay `continuation` into the surface stream once after the
/// Terminal is at its final address.
pub const Restored = struct {
    terminal: ?Terminal,
    continuation: snapshot.Continuation,
    history_rows: std.EnumMap(ScreenKey, u64),
    timestamp: i64,
    /// Newest primary history page represented by the committed PAGE log,
    /// captured before alternate-screen flattening can promote new pages.
    persisted_newest_history_page_serial: ?u64,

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
    const finish_slot = readySlotIsFinishSnapshot(loaded.ready_bytes);
    var ready_reader: std.Io.Reader = .fixed(loaded.ready_bytes);
    var decoded = if (finish_slot)
        snapshot.decodeExact(alloc, io_, &ready_reader, options) catch |err| {
            log.warn(
                "persisted scrollback restore decode failed phase=finish cols={} rows={} history_pages={} err={}",
                .{
                    loaded.manifest.cols,
                    loaded.manifest.rows,
                    loaded.manifest.history_pages_primary,
                    err,
                },
            );
            return err;
        }
    else blk: {
        var decoder: snapshot.Decoder = .init(&ready_reader);
        break :blk decoder.ready(alloc, io_, options) catch |err| {
            log.warn(
                "persisted scrollback restore decode failed phase=ready cols={} rows={} history_pages={} err={}",
                .{
                    loaded.manifest.cols,
                    loaded.manifest.rows,
                    loaded.manifest.history_pages_primary,
                    err,
                },
            );
            return err;
        };
    };
    errdefer decoded.deinit(alloc);

    var terminal = decoded.toOwned();
    errdefer terminal.deinit(alloc);
    if (terminal.cols != loaded.manifest.cols or terminal.rows != loaded.manifest.rows)
        return error.ManifestDimensionsMismatch;

    if (!finish_slot) {
        try applyHistorySequences(
            alloc,
            loaded.history_primary,
            terminal.screens.get(.primary) orelse terminal.screens.active,
            .{ .compress = options.compress_history },
        );
    }
    const persisted_primary = terminal.screens.get(.primary) orelse terminal.screens.active;
    const persisted_newest_history_page_serial = if (persisted_primary.pages.getTopLeft(.active).node.prev) |node|
        node.serial
    else
        null;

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
        .persisted_newest_history_page_serial = persisted_newest_history_page_serial,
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

fn applyHistorySequences(
    alloc: Allocator,
    bytes: []const u8,
    screen: *Screen,
    options: snapshot.history.DecodeOptions,
) !void {
    if (bytes.len == 0) return;

    // Sequences are oldest-batch-first so append is O(new pages) and does
    // not reread the committed file (REQ-SNAPSHOT-030). Apply last sequence
    // first. Pages inside each sequence stay newest→oldest (no PAGE reverse).
    var starts: std.ArrayListUnmanaged(usize) = .empty;
    defer starts.deinit(alloc);

    var reader: std.Io.Reader = .fixed(bytes);
    while (reader.seek < bytes.len) {
        try starts.append(alloc, reader.seek);
        try discardHistorySequence(&reader);
    }

    var i = starts.items.len;
    while (i > 0) {
        i -= 1;
        var seq: std.Io.Reader = .fixed(bytes[starts.items[i]..]);
        var decoder: snapshot.history.Decoder = undefined;
        try decoder.init(&seq);
        for (0..decoder.header.page_count) |page_index| {
            _ = snapshot.history.decodePage(&seq, alloc, screen, options) catch |err| switch (err) {
                error.MaxSizeExceeded, error.MaxLinesExceeded => return,
                else => |e| {
                    logHistoryPageDecodeFailure(bytes[starts.items[i]..], page_index, decoder.header.page_count, e);
                    return e;
                },
            };
        }
    }
}

fn logHistoryPageDecodeFailure(
    record: []const u8,
    page_index: usize,
    page_count: usize,
    err: anyerror,
) void {
    var reader: std.Io.Reader = .fixed(record);
    var decoder: snapshot.page.Decoder = undefined;
    if (decoder.init(&reader)) |_| {
        log.warn(
            "persisted scrollback restore decode failed phase=history page_index={} decode_index={} page_count={} page_cols={} page_rows={} err={}",
            .{
                page_index,
                page_count - 1 - page_index,
                page_count,
                decoder.header.columns,
                decoder.header.rows,
                err,
            },
        );
    } else |_| {
        log.warn(
            "persisted scrollback restore decode failed phase=history page_index={} decode_index={} page_count={} err={}",
            .{
                page_index,
                page_count - 1 - page_index,
                page_count,
                err,
            },
        );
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

pub fn sessionDirPath(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) ![]u8 {
    if (!isValidSessionId(session_id)) return error.InvalidSessionId;
    if (persisted_scrollback_root) |root| {
        if (!std.fs.path.isAbsolute(root)) return error.InvalidPersistedScrollbackRoot;
        return try std.fs.path.join(alloc, &.{ root, session_id });
    }
    if (envGet("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) return try std.fs.path.join(alloc, &.{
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
    const io = ioContext();
    if (std.fs.path.isAbsolute(session_dir)) {
        var root = try std.Io.Dir.openDirAbsolute(io, "/", .{});
        defer root.close(io);
        _ = try root.createDirPathStatus(io, session_dir[1..], privateDirPermissions());
    } else {
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, session_dir, privateDirPermissions());
    }

    var dir = try openSessionDir(session_dir, true);
    defer dir.close(io);
    try secureDirectory(&dir);
}

fn sessionBaseDir(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
) ![]u8 {
    if (persisted_scrollback_root) |root| {
        if (!std.fs.path.isAbsolute(root)) return error.InvalidPersistedScrollbackRoot;
        return try alloc.dupe(u8, root);
    }
    if (envGet("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) return try std.fs.path.join(alloc, &.{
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
        if (sessionIdsEqual(session_id, active_session_id)) return true;
    }
    return false;
}

/// Acquire the cross-process writer lease for a session id. The lock file
/// lives in a dedicated namespace so short-lived session leases cannot consume
/// the bounded transcript-directory cleanup scan.
pub fn acquireSessionLock(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
) !std.Io.File {
    if (!isValidSessionId(session_id)) return error.InvalidSessionId;

    const base = try sessionBaseDir(alloc, persisted_scrollback_root);
    defer alloc.free(base);
    try ensureSessionDir(base);

    var base_dir = try openSessionDir(base, false);
    defer base_dir.close(ioContext());
    _ = try base_dir.createDirPathStatus(
        ioContext(),
        session_lock_namespace,
        privateDirPermissions(),
    );
    var lock_dir = try base_dir.openDir(ioContext(), session_lock_namespace, .{});
    defer lock_dir.close(ioContext());
    try secureDirectory(&lock_dir);

    var name_buf: [128]u8 = undefined;
    for (session_id, name_buf[0..session_id.len]) |c, *dst|
        dst.* = std.ascii.toLower(c);
    const name = name_buf[0..session_id.len];

    return lock_dir.createFile(ioContext(), name, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = privateFilePermissions(),
    }) catch |err| switch (err) {
        error.WouldBlock => error.SessionAlreadyActive,
        else => err,
    };
}

/// Retry the short lease window used by stale cleanup. Callers that registered
/// the session id before entering this function keep that claim for the whole
/// retry interval, causing same-process cleanup to yield on its registry
/// recheck. The bound still fails fast for a genuinely active other process.
pub fn acquireSessionLockRetrying(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
    session_id: []const u8,
    attempt_count: usize,
    retry_delay_ms: i64,
) !std.Io.File {
    std.debug.assert(attempt_count > 0);

    for (0..attempt_count) |attempt| {
        return acquireSessionLock(alloc, persisted_scrollback_root, session_id) catch |err| switch (err) {
            error.SessionAlreadyActive => {
                if (attempt + 1 == attempt_count) return err;
                try std.Io.sleep(
                    ioContext(),
                    .fromMilliseconds(retry_delay_ms),
                    .awake,
                );
                continue;
            },
            else => return err,
        };
    }
    unreachable;
}

pub fn releaseSessionLock(file: std.Io.File) void {
    file.unlock(ioContext());
    file.close(ioContext());
}

fn validateFlatSessionContents(dir: *std.Io.Dir) !void {
    var entry_count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(ioContext())) |entry| {
        if (entry_count == stale_session_cleanup_max_session_entries)
            return error.SessionCleanupEntryLimit;
        if (entry.kind != .file) return error.UnrecognizedSessionResidue;
        entry_count += 1;
    }
}

fn deleteFlatSessionContents(alloc: Allocator, dir: *std.Io.Dir) !void {
    var names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }

    var iter = dir.iterate();
    while (try iter.next(ioContext())) |entry| {
        if (names.items.len == stale_session_cleanup_max_session_entries)
            return error.SessionCleanupEntryLimit;
        if (entry.kind != .file) return error.UnrecognizedSessionResidue;
        try names.append(alloc, try alloc.dupe(u8, entry.name));
    }

    for (names.items) |name| try dir.deleteFile(ioContext(), name);
}

fn resumeCleanupTombstones(
    alloc: Allocator,
    cleanup_dir: *std.Io.Dir,
) !void {
    var iter = cleanup_dir.iterate();
    var entries_seen: usize = 0;
    while (try iter.next(ioContext())) |entry| {
        if (entries_seen == stale_session_cleanup_max_entries) {
            log.warn(
                "stale session cleanup: tombstone bound reached max={}",
                .{stale_session_cleanup_max_entries},
            );
            break;
        }
        entries_seen += 1;
        if (entry.kind != .directory or !isValidSessionId(entry.name)) continue;

        var tombstone = cleanup_dir.openDir(
            ioContext(),
            entry.name,
            .{ .iterate = true },
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                log.warn(
                    "stale session cleanup: cannot open tombstone dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            },
        };
        var tombstone_open = true;
        defer if (tombstone_open) tombstone.close(ioContext());

        deleteFlatSessionContents(alloc, &tombstone) catch |err| {
            log.warn(
                "stale session cleanup: refuse unbounded tombstone delete dir={s} err={}",
                .{ entry.name, err },
            );
            continue;
        };
        tombstone.close(ioContext());
        tombstone_open = false;
        cleanup_dir.deleteDir(ioContext(), entry.name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => log.warn(
                "stale session cleanup: cannot remove tombstone dir={s} err={}",
                .{ entry.name, err },
            ),
        };
    }
}

pub fn cleanupStaleSessions(
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
    retention_seconds: i64,
    active_session_ids: []const []const u8,
) !void {
    const base = try sessionBaseDir(alloc, persisted_scrollback_root);
    defer alloc.free(base);

    var dir = std.Io.Dir.openDirAbsolute(ioContext(), base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(ioContext());

    _ = try dir.createDirPathStatus(
        ioContext(),
        session_cleanup_namespace,
        privateDirPermissions(),
    );
    var cleanup_dir = try dir.openDir(
        ioContext(),
        session_cleanup_namespace,
        .{ .iterate = true },
    );
    defer cleanup_dir.close(ioContext());
    try secureDirectory(&cleanup_dir);
    try resumeCleanupTombstones(alloc, &cleanup_dir);

    const now = wallClockSeconds();
    var iter = dir.iterate();
    var entries_seen: usize = 0;
    while (try iter.next(ioContext())) |entry| {
        if (entry.kind == .directory and
            (std.mem.eql(u8, entry.name, session_lock_namespace) or
                std.mem.eql(u8, entry.name, session_cleanup_namespace))) continue;
        if (entries_seen == stale_session_cleanup_max_entries) {
            log.warn(
                "stale session cleanup: entry bound reached max={}",
                .{stale_session_cleanup_max_entries},
            );
            break;
        }
        entries_seen += 1;
        if (entry.kind != .directory) continue;

        if (sessionIdIsActive(entry.name, active_session_ids)) continue;

        // Publish local cleanup ownership before filesystem work. A surface
        // that starts in this interval boundedly retries this transient marker.
        registerCleanupSessionId(persisted_scrollback_root, entry.name) catch |err| switch (err) {
            error.SessionAlreadyActive => continue,
            else => {
                log.warn(
                    "stale session cleanup: cannot register owner dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            },
        };
        defer unregisterCleanupSessionId(persisted_scrollback_root, entry.name);

        // The file lease closes the equivalent ownership race against writers
        // and cleanup workers in other Ghostty processes.
        const session_lock = acquireSessionLock(
            alloc,
            persisted_scrollback_root,
            entry.name,
        ) catch |err| switch (err) {
            error.SessionAlreadyActive => continue,
            else => {
                log.warn(
                    "stale session cleanup: cannot claim dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            },
        };
        defer releaseSessionLock(session_lock);

        var sub = dir.openDir(ioContext(), entry.name, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                log.warn("stale session cleanup: cannot open dir={s} err={}", .{ entry.name, err });
                continue;
            },
        };
        var sub_open = true;
        defer if (sub_open) sub.close(ioContext());

        const manifest = readManifest(&sub) catch {
            // Unknown layouts may belong to an older unreleased build that is
            // still running. Never delete them here: a replacement store may
            // ignore them, but must not turn another live writer's next flush
            // into FileNotFound.
            log.debug("stale session cleanup: skip unrecognized dir={s}", .{entry.name});
            continue;
        };
        secureRecognizedLayout(&sub, manifest) catch |err| {
            log.warn(
                "stale session cleanup: cannot secure dir={s} err={}",
                .{ entry.name, err },
            );
            continue;
        };
        const manifest_stat = sub.statFile(ioContext(), file_manifest, .{}) catch |err| {
            log.warn(
                "stale session cleanup: cannot stat manifest dir={s} err={}",
                .{ entry.name, err },
            );
            continue;
        };
        const mtime_sec = manifest_stat.mtime.toSeconds();

        if (now - mtime_sec > retention_seconds) {
            validateFlatSessionContents(&sub) catch |err| {
                log.warn(
                    "stale session cleanup: refuse unbounded delete dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            };
            sub.close(ioContext());
            sub_open = false;
            // The per-session lease serializes this source path across
            // processes. A normal rename is required here because Zig's
            // non-Linux renamePreserve fallback uses hard links, which cannot
            // move directories; a non-empty interrupted tombstone still
            // fails closed instead of being replaced.
            dir.rename(
                entry.name,
                cleanup_dir,
                entry.name,
                ioContext(),
            ) catch |err| {
                log.warn(
                    "stale session cleanup: tombstone expired dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            };

            var tombstone = cleanup_dir.openDir(
                ioContext(),
                entry.name,
                .{ .iterate = true },
            ) catch |err| {
                log.warn(
                    "stale session cleanup: cannot open owned tombstone dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            };
            deleteFlatSessionContents(alloc, &tombstone) catch |err| {
                tombstone.close(ioContext());
                log.warn(
                    "stale session cleanup: interrupted tombstone delete dir={s} err={}",
                    .{ entry.name, err },
                );
                continue;
            };
            tombstone.close(ioContext());
            cleanup_dir.deleteDir(ioContext(), entry.name) catch |err| {
                log.warn(
                    "stale session cleanup: delete tombstone dir={s} err={}",
                    .{ entry.name, err },
                );
            };
        }
    }
}

/// Snapshot the live registry and run cleanup under one independently owned
/// IO implementation. Detached workers must not touch Ghostty's global IO
/// before or during the filesystem scan. Each worker has a thread-local IO
/// override, while session registry and file leases coordinate same-root
/// work without suppressing cleanup for independent roots.
pub fn cleanupRegisteredStaleSessionsWithIo(
    io_: std.Io,
    alloc: Allocator,
    persisted_scrollback_root: ?[]const u8,
    retention_seconds: i64,
) !void {
    std.debug.assert(io_context_override == null);
    io_context_override = io_;
    defer io_context_override = null;

    const active_session_ids = try snapshotRegisteredSessionIds(
        alloc,
        persisted_scrollback_root,
    );
    defer freeSessionIdSnapshot(alloc, active_session_ids);
    try cleanupStaleSessions(
        alloc,
        persisted_scrollback_root,
        retention_seconds,
        active_session_ids,
    );
}

pub fn dupeOptional(alloc: Allocator, value: ?[]const u8) Allocator.Error!?[]u8 {
    const v = value orelse return null;
    return try alloc.dupe(u8, v);
}

pub fn historyFileSize(session_dir: []const u8) !usize {
    var dir = try openSessionDir(session_dir, false);
    defer dir.close(ioContext());
    if (readManifest(&dir)) |manifest| {
        return @intCast(manifest.history_size);
    } else |_| {}

    const names = [_][]const u8{
        Slot.zero.historyFile(),
        Slot.one.historyFile(),
        "history.primary",
    };
    var size_max: u64 = 0;
    var found = false;
    for (names) |name| {
        const stat = dir.statFile(ioContext(), name, .{}) catch continue;
        found = true;
        size_max = @max(size_max, stat.size);
    }
    if (!found) return error.FileNotFound;
    return @intCast(size_max);
}

// ── FS helpers ─────────────────────────────────────────────────────────

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows or std.posix.mode_t == u0)
        .default_file
    else
        .fromMode(0o600);
}

fn privateDirPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows or std.posix.mode_t == u0)
        .default_dir
    else
        .fromMode(0o700);
}

fn openSessionDir(path: []const u8, iterate: bool) !std.Io.Dir {
    const options: std.Io.Dir.OpenOptions = .{ .iterate = iterate };
    if (std.fs.path.isAbsolute(path))
        return try std.Io.Dir.openDirAbsolute(ioContext(), path, options)
    else
        return try std.Io.Dir.cwd().openDir(ioContext(), path, options);
}

fn secureDirectory(dir: *std.Io.Dir) !void {
    if (comptime builtin.os.tag == .windows or std.posix.mode_t == u0) return;
    const stat = try dir.stat(ioContext());
    if (stat.permissions.toMode() & 0o777 != 0o700)
        try dir.setPermissions(ioContext(), privateDirPermissions());
}

fn secureFile(dir: *std.Io.Dir, name: []const u8) !void {
    if (comptime builtin.os.tag == .windows or std.posix.mode_t == u0) return;
    var file = try dir.openFile(ioContext(), name, .{ .mode = .read_write });
    defer file.close(ioContext());
    const stat = try file.stat(ioContext());
    if (stat.permissions.toMode() & 0o777 != 0o600)
        try file.setPermissions(ioContext(), privateFilePermissions());
}

fn deleteSupersededFile(dir: *std.Io.Dir, name: []const u8) void {
    dir.deleteFile(ioContext(), name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn(
            "persisted scrollback: failed to remove superseded file name={s} err={}",
            .{ name, err },
        ),
    };
}

fn secureRecognizedLayout(dir: *std.Io.Dir, manifest: Manifest) !void {
    try secureDirectory(dir);
    try secureFile(dir, file_manifest);
    for ([_][]const u8{
        Slot.zero.readyFile(),
        Slot.one.readyFile(),
        Slot.zero.historyFile(),
        Slot.one.historyFile(),
    }) |name| secureFile(dir, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    // Selected files remain mandatory according to their manifest lengths.
    try secureFile(dir, manifest.ready_slot.readyFile());
    if (manifest.history_size != 0)
        try secureFile(dir, manifest.history_slot.historyFile());
}

fn readManifest(dir: *std.Io.Dir) !Manifest {
    const alloc = std.heap.page_allocator;
    const bytes = try readFileCapped(alloc, dir, file_manifest, manifest_size);
    defer alloc.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    return try Manifest.decode(&reader);
}

fn syncDirectory(dir: *std.Io.Dir) !void {
    if (comptime builtin.os.tag == .windows) return;
    const file: std.Io.File = .{
        .handle = dir.handle,
        .flags = .{ .nonblocking = false },
    };
    try file.sync(ioContext());
}

fn writeFileAtomic(dir: *std.Io.Dir, name: []const u8, data: []const u8) !usize {
    const io = ioContext();
    var atomic_file = try dir.createFileAtomic(io, name, .{
        .permissions = privateFilePermissions(),
        .replace = true,
    });
    defer atomic_file.deinit(io);
    try atomic_file.file.writePositionalAll(io, data, 0);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
    return data.len;
}

fn appendFileCommitted(
    dir: *std.Io.Dir,
    name: []const u8,
    committed_size: u64,
    data: []const u8,
) !u64 {
    const io = ioContext();
    var file = dir.openFile(io, name, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => if (committed_size == 0)
            try dir.createFile(io, name, .{ .permissions = privateFilePermissions() })
        else
            return err,
        else => return err,
    };
    defer file.close(io);
    if (comptime builtin.os.tag != .windows and std.posix.mode_t != u0)
        try file.setPermissions(io, privateFilePermissions());

    const stat = try file.stat(io);
    if (stat.size < committed_size) return error.CommittedHistoryTruncated;
    if (stat.size != committed_size) try file.setLength(io, committed_size);
    if (data.len > 0) try file.writePositionalAll(io, data, committed_size);
    try file.sync(io);
    return committed_size + data.len;
}

fn readFilePrefix(
    alloc: Allocator,
    dir: *std.Io.Dir,
    name: []const u8,
    len: usize,
) ![]u8 {
    var file = try dir.openFile(ioContext(), name, .{});
    defer file.close(ioContext());
    const stat = try file.stat(ioContext());
    if (stat.size < len) return error.EndOfStream;
    const buf = try alloc.alloc(u8, len);
    errdefer alloc.free(buf);
    var reader_buf: [4096]u8 = undefined;
    var file_reader = file.reader(ioContext(), &reader_buf);
    try file_reader.interface.readSliceAll(buf);
    return buf;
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
        .ready_slot = .one,
        .history_slot = .one,
        .cols = 80,
        .rows = 24,
        .history_pages_primary = 3,
        .timestamp = 1_700_000_000,
        .ready_size = 123,
        .ready_digest = [_]u8{0xA5} ** @sizeOf(Digest),
        .history_size = 456,
        .history_digest = [_]u8{0x5A} ** @sizeOf(Digest),
    };
    var buf: [manifest_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try original.encode(&writer);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    const decoded = try Manifest.decode(&reader);
    try testing.expectEqual(original.generation, decoded.generation);
    try testing.expectEqual(original.ready_slot, decoded.ready_slot);
    try testing.expectEqual(original.history_slot, decoded.history_slot);
    try testing.expectEqual(original.cols, decoded.cols);
    try testing.expectEqual(original.rows, decoded.rows);
    try testing.expectEqual(original.history_pages_primary, decoded.history_pages_primary);
    try testing.expectEqual(original.timestamp, decoded.timestamp);
    try testing.expectEqual(original.ready_size, decoded.ready_size);
    try testing.expectEqualSlices(u8, &original.ready_digest, &decoded.ready_digest);
    try testing.expectEqual(original.history_size, decoded.history_size);
    try testing.expectEqualSlices(u8, &original.history_digest, &decoded.history_digest);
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

fn testReadyPrefix(alloc: Allocator, text: []const u8) ![]u8 {
    var term = try Terminal.init(std.testing.io, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);
    try term.printString(text);
    return encodeReady(alloc, &term, .ground);
}

test "interrupted publish preserves the committed generation" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const ready_v1 = try testReadyPrefix(alloc, "ready-v1");
    const history_v1 = try alloc.dupe(u8, "");
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1, .cols = 20, .rows = 5 },
        .ready = ready_v1,
        .history_primary = .{ .replace = history_v1 },
    });
    alloc.free(history_v1);

    const ready_v2 = try testReadyPrefix(alloc, "ready-v2");
    const history_v2 = try alloc.dupe(u8, "");
    var interrupted: Capture = .{
        .manifest = .{ .generation = 2, .cols = 20, .rows = 5 },
        .ready = ready_v2,
        .history_primary = .{ .replace = history_v2 },
    };
    defer interrupted.deinit(alloc);
    try testing.expectError(
        error.TestPublishInterrupted,
        publishInterruptedForTest(session_path, interrupted, .after_data_files),
    );

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expectEqual(@as(u64, 1), loaded.manifest.generation);
    try testing.expectEqualSlices(u8, ready_v1, loaded.ready_bytes);
    try testing.expectEqualStrings("", loaded.history_primary);
    alloc.free(ready_v1);
}

test "manifest replacement is the visible publish commit point" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const ready_v1 = try testReadyPrefix(alloc, "ready-v1");
    defer alloc.free(ready_v1);
    const history_v1 = try alloc.dupe(u8, "");
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1, .cols = 20, .rows = 5 },
        .ready = ready_v1,
        .history_primary = .{ .replace = history_v1 },
    });
    alloc.free(history_v1);

    const ready_v2 = try testReadyPrefix(alloc, "ready-v2");
    const history_v2 = try alloc.dupe(u8, "");
    var interrupted: Capture = .{
        .manifest = .{ .generation = 2, .cols = 20, .rows = 5 },
        .ready = ready_v2,
        .history_primary = .{ .replace = history_v2 },
    };
    defer interrupted.deinit(alloc);
    var progress: PublishProgress = .{};
    try testing.expectError(
        error.TestPublishInterrupted,
        publishInterruptedWithProgressForTest(
            session_path,
            interrupted,
            &progress,
            .after_manifest_replace,
        ),
    );

    // The rename already made generation 2 authoritative even though the
    // following directory sync did not complete.
    try testing.expect(progress.manifest_committed);
    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expectEqual(@as(u64, 2), loaded.manifest.generation);
    try testing.expectEqualSlices(u8, ready_v2, loaded.ready_bytes);
    try testing.expectEqualStrings("", loaded.history_primary);
}

test "interrupted history append retries from the committed prefix" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    for (0..5_000) |_| stream.nextSlice("first epoch row\r\n");
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const pages_v1 = countHistoryPages(primary);
    try testing.expect(pages_v1 > 0);
    const history_v1 = try encodeHistoryPagesAll(alloc, primary);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const ready_v1 = try alloc.dupe(u8, "ready-v1");
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .history_pages_primary = @intCast(pages_v1),
        },
        .ready = ready_v1,
        .history_primary = .{ .replace = history_v1 },
    });
    alloc.free(ready_v1);
    alloc.free(history_v1);

    for (0..5_000) |_| stream.nextSlice("second epoch row\r\n");
    const pages_v2 = countHistoryPages(primary);
    const pending_pages = pages_v2 - pages_v1;
    try testing.expect(pending_pages > 0);
    const append_bytes = try encodeHistoryPagesAppend(alloc, primary, pending_pages);
    defer alloc.free(append_bytes);

    var hasher = std.crypto.hash.Blake3.init(.{});
    var committed = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    hasher.update(committed.history_primary);
    const committed_size = committed.history_primary.len;
    committed.deinit(alloc);
    hasher.update(append_bytes);
    var append_digest: Digest = undefined;
    hasher.final(&append_digest);
    const fingerprint: FileFingerprint = .{
        .size = @intCast(committed_size + append_bytes.len),
        .digest = append_digest,
    };

    const interrupted_ready = try alloc.dupe(u8, "ready-v2");
    const interrupted_append = try alloc.dupe(u8, append_bytes);
    var interrupted: Capture = .{
        .manifest = .{
            .generation = 2,
            .history_pages_primary = @intCast(pages_v2),
        },
        .ready = interrupted_ready,
        .history_primary = .{ .append = interrupted_append },
        .history_fingerprint = fingerprint,
    };
    defer interrupted.deinit(alloc);
    try testing.expectError(
        error.TestPublishInterrupted,
        publishInterruptedForTest(session_path, interrupted, .after_data_files),
    );

    var after_interruption = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    try testing.expectEqual(pages_v1, try countHistoryPageRecords(after_interruption.history_primary));
    after_interruption.deinit(alloc);

    const retry_ready = try alloc.dupe(u8, "ready-v2");
    const retry_append = try alloc.dupe(u8, append_bytes);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .history_pages_primary = @intCast(pages_v2),
        },
        .ready = retry_ready,
        .history_primary = .{ .append = retry_append },
        .history_fingerprint = fingerprint,
    });
    alloc.free(retry_ready);
    alloc.free(retry_append);

    var after_retry = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer after_retry.deinit(alloc);
    try testing.expectEqual(pages_v2, try countHistoryPageRecords(after_retry.history_primary));
}

test "published session contents are owner only" {
    if (comptime @import("builtin").os.tag == .windows) return;

    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const ready = try alloc.dupe(u8, "ready");
    const history = try alloc.dupe(u8, "");
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1 },
        .ready = ready,
        .history_primary = .{ .replace = history },
    });
    alloc.free(ready);
    alloc.free(history);

    var dir = try std.Io.Dir.openDirAbsolute(io_, session_path, .{ .iterate = true });
    defer dir.close(io_);
    const dir_stat = try dir.stat(io_);
    try testing.expectEqual(@as(u32, 0), dir_stat.permissions.toMode() & 0o077);

    var iter = dir.iterate();
    while (try iter.next(io_)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try dir.statFile(io_, entry.name, .{});
        try testing.expectEqual(@as(u32, 0), stat.permissions.toMode() & 0o077);
    }

    // A recognized store created by an older build under a permissive umask
    // is repaired as part of load, not merely protected on first creation.
    try dir.setPermissions(io_, .fromMode(0o777));
    const manifest = try readManifest(&dir);
    const inactive_ready = manifest.ready_slot.other().readyFile();
    const inactive_history = manifest.history_slot.other().historyFile();
    try dir.writeFile(io_, .{ .sub_path = inactive_ready, .data = "older-ready" });
    try dir.writeFile(io_, .{ .sub_path = inactive_history, .data = "older-history" });
    for ([5][]const u8{
        file_manifest,
        manifest.ready_slot.readyFile(),
        manifest.history_slot.historyFile(),
        inactive_ready,
        inactive_history,
    }) |name| {
        var file = try dir.openFile(io_, name, .{ .mode = .read_write });
        defer file.close(io_);
        try file.setPermissions(io_, .fromMode(0o666));
    }

    var loaded = try load(alloc, session_path, .{ .history = 1024 });
    loaded.deinit(alloc);
    try testing.expectEqual(
        @as(u32, 0),
        (try dir.stat(io_)).permissions.toMode() & 0o077,
    );
    for ([5][]const u8{
        file_manifest,
        manifest.ready_slot.readyFile(),
        manifest.history_slot.historyFile(),
        inactive_ready,
        inactive_history,
    }) |name| {
        const stat = try dir.statFile(io_, name, .{});
        try testing.expectEqual(@as(u32, 0), stat.permissions.toMode() & 0o077);
    }
}

test "restore rejects manifest dimensions that disagree with READY" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 0,
    });
    defer term.deinit(alloc);
    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{ .cols = 21, .rows = 5 },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    try testing.expectError(
        error.ManifestDimensionsMismatch,
        restore(alloc, io_, &loaded, .{ .max_continuation_bytes = 1024 }),
    );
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

test "finish restore ignores inactive alternate screen" {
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

    const finish = try encodeFinish(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 20,
            .rows = 5,
            .timestamp = 1_700_000_000,
        },
        .ready_bytes = finish,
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

test "verifyReadyPrefix rejects truncated READY" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);
    try term.printString("verify ready\r\n");

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    try testing.expect(ready.len > 8);
    try testing.expectError(
        error.UnrestorableSnapshot,
        verifyReadyPrefix(alloc, ready[0 .. ready.len / 2]),
    );
}

test "verifyHistoryPages rejects truncated history" {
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
        const line = try std.fmt.bufPrint(&line_buf, "V{d:0>3}\r\n", .{i});
        stream.nextSlice(line);
    }

    const primary = term.screens.get(.primary) orelse term.screens.active;
    if (countHistoryPages(primary) == 0) return;

    const history = try encodeHistoryPagesAll(alloc, primary);
    defer alloc.free(history);
    try testing.expect(history.len > 8);
    try testing.expectError(
        error.UnrestorableSnapshot,
        verifyHistoryPages(alloc, history[0 .. history.len / 2]),
    );
}

test "persisted scrollback publish rejects undiscardable PAGE without hydrating" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    var stream: snapshot.record.Writer = .init(alloc, &encoded.writer);
    defer stream.deinit();
    {
        const payload = stream.begin(.page);
        errdefer stream.cancel();
        try payload.writeAll("undecodable page payload");
        try stream.finish();
    }

    const corrupted = try alloc.dupe(u8, encoded.written());
    defer alloc.free(corrupted);
    corrupted[corrupted.len - 1] ^= 1;
    try testing.expectError(
        error.UnrestorableSnapshot,
        verifyHistoryPages(alloc, corrupted),
    );

    var wrong_tag: std.Io.Writer.Allocating = .init(alloc);
    defer wrong_tag.deinit();
    var wrong_stream: snapshot.record.Writer = .init(alloc, &wrong_tag.writer);
    defer wrong_stream.deinit();
    {
        const payload = wrong_stream.begin(.history);
        errdefer wrong_stream.cancel();
        try payload.writeAll("not a PAGE");
        try wrong_stream.finish();
    }
    try testing.expectError(
        error.UnrestorableSnapshot,
        verifyHistoryPages(alloc, wrong_tag.written()),
    );
}

test "persisted scrollback verifyHistoryPages does not hydrate a well-framed PAGE" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // HISTORY + valid CRC PAGE tag, payload that page.decode cannot consume.
    // Framing verify must accept this; hydrate would reject it.
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    var stream: snapshot.record.Writer = .init(alloc, &encoded.writer);
    defer stream.deinit();
    try encodeHistoryHeader(&stream, 1);
    {
        const payload = stream.begin(.page);
        errdefer stream.cancel();
        try payload.writeAll("undecodable page payload");
        try stream.finish();
    }

    try verifyHistoryPages(alloc, encoded.written());
}

test "persisted scrollback history encode is a HISTORY sequence newest first" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var line_buf: [32]u8 = undefined;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice(try std.fmt.bufPrint(&line_buf, "L{d:0>3}\r\n", .{i}));
    }
    const pages = countHistoryPages(primary);
    const history = try encodeHistoryPagesAll(alloc, primary);
    defer alloc.free(history);

    var reader: std.Io.Reader = .fixed(history);
    var header_decoder: snapshot.history.Decoder = undefined;
    try header_decoder.init(&reader);
    try testing.expectEqual(.primary, header_decoder.header.key);
    try testing.expectEqual(@as(u32, @intCast(pages)), header_decoder.header.page_count);

    var first = try snapshot.page.decode(&reader, alloc);
    defer first.deinit();
    var last = try snapshot.page.decode(&reader, alloc);
    var remaining = header_decoder.header.page_count - 2;
    while (remaining > 0) : (remaining -= 1) {
        last.deinit();
        last = try snapshot.page.decode(&reader, alloc);
    }
    defer last.deinit();
    const last_page = last;
    const first_ch = first.getRowAndCell(1, 0).cell.codepoint();
    const last_ch = last_page.getRowAndCell(1, 0).cell.codepoint();
    // Newest-first: first PAGE holds later L### digits than the oldest PAGE.
    try testing.expect(first_ch >= last_ch);
}

test "persisted scrollback restore applies HISTORY without reversing PAGE offsets" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var line_buf: [32]u8 = undefined;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice(try std.fmt.bufPrint(&line_buf, "L{d:0>3}\r\n", .{i}));
    }
    const ready = try encodeReady(alloc, &term, .ground);
    const history = try encodeHistoryPagesAll(alloc, primary);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 10,
            .rows = 3,
            .history_pages_primary = @intCast(countHistoryPages(primary)),
        },
        .ready_bytes = ready,
        .history_primary = history,
    };
    defer loaded.deinit(alloc);
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    const early = std.mem.indexOf(u8, body, "L000") orelse return error.MissingEarlyHistory;
    const late = std.mem.indexOf(u8, body, "L070") orelse return error.MissingLateHistory;
    try testing.expect(early < late);
}

test "persisted scrollback append HISTORY then restore keeps newest near active" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    for (0..5_000) |_| stream.nextSlice("first epoch row\r\n");
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const pages_v1 = countHistoryPages(primary);
    try testing.expect(pages_v1 > 0);
    const history_v1 = try encodeHistoryPagesAll(alloc, primary);
    defer alloc.free(history_v1);

    for (0..5_000) |_| stream.nextSlice("second epoch row\r\n");
    const pages_v2 = countHistoryPages(primary);
    const pending = pages_v2 - pages_v1;
    try testing.expect(pending > 0);
    const append_bytes = try encodeHistoryPagesAppend(alloc, primary, pending);
    defer alloc.free(append_bytes);

    const combined = try alloc.alloc(u8, history_v1.len + append_bytes.len);
    defer alloc.free(combined);
    @memcpy(combined[0..history_v1.len], history_v1);
    @memcpy(combined[history_v1.len..], append_bytes);
    try testing.expectEqual(pages_v2, try countHistoryPageRecords(combined));

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 10,
            .rows = 3,
            .history_pages_primary = @intCast(pages_v2),
        },
        .ready_bytes = ready,
        .history_primary = try alloc.dupe(u8, combined),
    };
    defer loaded.deinit(alloc);
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    // 10-col rows wrap the labels; match the first wrapped cell run.
    const first_epoch = std.mem.indexOf(u8, body, "first epoc") orelse
        return error.MissingFirstEpoch;
    const second_epoch = std.mem.indexOf(u8, body, "second epo") orelse
        return error.MissingSecondEpoch;
    try testing.expect(first_epoch < second_epoch);
}

test "persisted scrollback epoch encode is a FINISH snapshot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("epoch finish row\r\n");
    }

    const bytes = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(bytes);
    try testing.expect(readySlotIsFinishSnapshot(bytes));

    var reader: std.Io.Reader = .fixed(bytes);
    var decoded = try snapshot.decodeExact(alloc, io_, &reader, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer decoded.deinit(alloc);
    try testing.expect(countHistoryPages(
        decoded.terminal.?.screens.get(.primary) orelse decoded.terminal.?.screens.active,
    ) >= 2);
}

test "FINISH capture includes a matching HISTORY replace" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("finish history row\r\n");
    }

    const live_pages = countHistoryPages(primary);
    var encoded = try encodeFinishCapture(alloc, &term, .ground, 1024 * 1024);
    defer encoded.deinit(alloc);
    try testing.expect(readySlotIsFinishSnapshot(encoded.ready));
    try testing.expect(encoded.history.len > 0);
    try testing.expectEqual(live_pages, encoded.history_pages);
    try testing.expectEqual(live_pages, try countHistoryPageRecords(encoded.history));
}

test "persisted scrollback restore uses decodeExact for a FINISH ready slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("finish restore row\r\n");
    }

    const finish = try encodeFinish(alloc, &term, .ground);
    const pages = countHistoryPages(primary);
    var loaded: Loaded = .{
        .manifest = .{
            .cols = 20,
            .rows = 5,
            .history_pages_primary = @intCast(pages),
        },
        .ready_bytes = finish,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);

    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "finish restore row") != null);
    try testing.expect(countHistoryPages(
        restored.terminal.?.screens.get(.primary) orelse restored.terminal.?.screens.active,
    ) >= 2);
}

test "publish refuses READY-only successor of a FINISH slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("finish then ready row\r\n");
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const finish = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(finish);
    const finish_history = try alloc.alloc(u8, 0);
    defer alloc.free(finish_history);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = finish,
        .history_primary = .{ .replace = finish_history },
    });

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    const empty = try alloc.alloc(u8, 0);
    defer alloc.free(empty);
    try testing.expectError(error.FinishHistoryDropped, publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 101,
        },
        .ready = ready,
        .history_primary = .{ .replace = empty },
    }));

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expect(readySlotIsFinishSnapshot(loaded.ready_bytes));
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    try testing.expect(countHistoryPages(
        restored.terminal.?.screens.get(.primary) orelse restored.terminal.?.screens.active,
    ) >= 2);
}

test "publish allows READY-only successor of a viewport-only FINISH" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("viewport only\r");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    var encoded = try encodeFinishCapture(alloc, &term, .ground, 1024 * 1024);
    defer encoded.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), encoded.history_pages);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = encoded.ready,
        .history_primary = .{ .replace = encoded.history },
    });

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 101,
        },
        .ready = ready,
        .history_primary = .none,
    });

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expect(!readySlotIsFinishSnapshot(loaded.ready_bytes));
}

test "publish allows READY-only successor of FINISH when PAGE log is populated" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("keep hist row\r\n");
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    var encoded = try encodeFinishCapture(alloc, &term, .ground, 1024 * 1024);
    defer encoded.deinit(alloc);
    const history_pages = encoded.history_pages;
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = @intCast(history_pages),
            .timestamp = 100,
        },
        .ready = encoded.ready,
        .history_primary = .{ .replace = encoded.history },
    });

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = @intCast(history_pages),
            .timestamp = 101,
        },
        .ready = ready,
        .history_primary = .none,
    });

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expect(!readySlotIsFinishSnapshot(loaded.ready_bytes));
    try testing.expect(loaded.history_primary.len > 0);
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "keep hist row") != null);
    try testing.expectEqual(history_pages, countHistoryPages(
        restored.terminal.?.screens.get(.primary) orelse restored.terminal.?.screens.active,
    ));
}

test "publish aborts when FINISH successor cannot classify the committed ready" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("classify finish row\r\n");
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const finish = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(finish);
    const finish_history = try alloc.alloc(u8, 0);
    defer alloc.free(finish_history);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = finish,
        .history_primary = .{ .replace = finish_history },
    });

    var dir = try openSessionDir(session_path, true);
    defer dir.close(ioContext());
    const committed = try readManifest(&dir);
    try testing.expectEqual(@as(u64, 1), committed.generation);
    var ready_file = try dir.openFile(ioContext(), committed.ready_slot.readyFile(), .{
        .mode = .read_write,
    });
    try ready_file.setLength(ioContext(), 0);
    ready_file.close(ioContext());

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    const empty = try alloc.alloc(u8, 0);
    defer alloc.free(empty);
    try testing.expectError(error.EndOfStream, publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 101,
        },
        .ready = ready,
        .history_primary = .{ .replace = empty },
    }));

    const after = try readManifest(&dir);
    try testing.expectEqual(@as(u64, 1), after.generation);
}

test "publish aborts when committed ready framing cannot be classified" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("framing finish row\r\n");
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const finish = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(finish);
    const finish_history = try alloc.alloc(u8, 0);
    defer alloc.free(finish_history);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = finish,
        .history_primary = .{ .replace = finish_history },
    });

    var dir = try openSessionDir(session_path, true);
    defer dir.close(ioContext());
    const committed = try readManifest(&dir);
    const garbage = try alloc.alloc(u8, @intCast(committed.ready_size));
    defer alloc.free(garbage);
    @memset(garbage, 0xAA);
    var ready_file = try dir.openFile(ioContext(), committed.ready_slot.readyFile(), .{
        .mode = .read_write,
    });
    try ready_file.writePositionalAll(ioContext(), garbage, 0);
    ready_file.close(ioContext());

    const ready = try encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);
    const empty = try alloc.alloc(u8, 0);
    defer alloc.free(empty);
    try testing.expectError(error.InvalidMagic, publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 101,
        },
        .ready = ready,
        .history_primary = .{ .replace = empty },
    }));

    const after = try readManifest(&dir);
    try testing.expectEqual(@as(u64, 1), after.generation);
}

test "FINISH then FINISH successor restore keeps history pages" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    const primary = term.screens.get(.primary) orelse term.screens.active;
    var i: usize = 0;
    while (countHistoryPages(primary) < 2) : (i += 1) {
        try testing.expect(i < 50_000);
        stream.nextSlice("sticky finish row\r\n");
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, "session" });
    defer alloc.free(session_path);

    const finish_v1 = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(finish_v1);
    const history_v1 = try alloc.alloc(u8, 0);
    defer alloc.free(history_v1);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 100,
        },
        .ready = finish_v1,
        .history_primary = .{ .replace = history_v1 },
    });

    stream.nextSlice("after finish row\r\n");
    const finish_v2 = try encodeFinish(alloc, &term, .ground);
    defer alloc.free(finish_v2);
    const history_v2 = try alloc.alloc(u8, 0);
    defer alloc.free(history_v2);
    _ = try publish(session_path, .{
        .manifest = .{
            .generation = 2,
            .cols = 20,
            .rows = 5,
            .history_pages_primary = 0,
            .timestamp = 101,
        },
        .ready = finish_v2,
        .history_primary = .{ .replace = history_v2 },
    });

    var loaded = try load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);
    try testing.expect(readySlotIsFinishSnapshot(loaded.ready_bytes));
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);
    const body = try restored.terminal.?.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "sticky finish row") != null);
    try testing.expect(std.mem.indexOf(u8, body, "after finish row") != null);
    try testing.expect(countHistoryPages(
        restored.terminal.?.screens.get(.primary) orelse restored.terminal.?.screens.active,
    ) >= 2);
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

test "READY encoding is bounded before allocation completes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var term = try Terminal.init(testing.io, alloc, .{
        .cols = 20,
        .rows = 5,
        .max_scrollback_bytes = 0,
    });
    defer term.deinit(alloc);

    try testing.expectError(
        error.ReadyTooLarge,
        encodeReadyWithLimit(alloc, &term, .ground, 1),
    );
    try testing.expectError(
        error.ReadyTooLarge,
        encodeReadyWithLimits(
            alloc,
            &term,
            .ground,
            ready_file_max_size,
            1,
        ),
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
    var environment = try TestEnvironmentGuard.init(alloc, testing.io);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", "/tmp/ghostty-test-state", 1);
    const path = try sessionDirPath(alloc, null, "sid-1");
    defer alloc.free(path);
    try testing.expectEqualStrings("/tmp/ghostty-test-state/ghostty/session/sid-1", path);
}

test "custom roots isolate session paths ownership leases and cleanup" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var first_tmp = testing.tmpDir(.{});
    defer first_tmp.cleanup();
    var second_tmp = testing.tmpDir(.{});
    defer second_tmp.cleanup();
    const first_root = try first_tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(first_root);
    const second_root = try second_tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(second_root);

    const first_path = try sessionDirPath(alloc, first_root, "shared-surface");
    defer alloc.free(first_path);
    const second_path = try sessionDirPath(alloc, second_root, "shared-surface");
    defer alloc.free(second_path);
    try testing.expect(!std.mem.eql(u8, first_path, second_path));

    _ = try publish(first_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "first-root-ready",
        .history_primary = .{ .replace = "" },
    });
    _ = try publish(second_path, .{
        .manifest = .{ .generation = 2, .cols = 12, .rows = 4 },
        .ready = "second-root-ready",
        .history_primary = .{ .replace = "" },
    });

    var first_loaded = try load(alloc, first_path, .{ .history = 1024 });
    defer first_loaded.deinit(alloc);
    var second_loaded = try load(alloc, second_path, .{ .history = 1024 });
    defer second_loaded.deinit(alloc);
    try testing.expectEqualStrings("first-root-ready", first_loaded.ready_bytes);
    try testing.expectEqualStrings("second-root-ready", second_loaded.ready_bytes);

    try registerActiveSessionId(first_root, "shared-surface");
    defer unregisterActiveSessionId(first_root, "shared-surface");
    try registerActiveSessionId(second_root, "shared-surface");
    defer unregisterActiveSessionId(second_root, "shared-surface");

    const first_lease = try acquireSessionLock(alloc, first_root, "shared-surface");
    defer releaseSessionLock(first_lease);
    const second_lease = try acquireSessionLock(alloc, second_root, "shared-surface");
    defer releaseSessionLock(second_lease);

    const stale_first_path = try sessionDirPath(alloc, first_root, "stale-only-first");
    defer alloc.free(stale_first_path);
    const stale_second_path = try sessionDirPath(alloc, second_root, "stale-only-second");
    defer alloc.free(stale_second_path);
    _ = try publish(stale_first_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "history" },
    });
    _ = try publish(stale_second_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "history" },
    });

    try cleanupStaleSessions(alloc, first_root, -1, &.{"shared-surface"});
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io_, stale_first_path, .{}),
    );
    try std.Io.Dir.accessAbsolute(io_, stale_second_path, .{});
}

test "custom persistence root must be absolute" {
    try std.testing.expectError(
        error.InvalidPersistedScrollbackRoot,
        sessionDirPath(std.testing.allocator, "relative/session", "surface"),
    );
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

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    try cleanupStaleSessions(alloc, null, 0, &.{});
    try tmp.dir.access(io_, "ghostty/session/legacy-surface/screen", .{});
}

test "stale cleanup preserves unsupported manifest versions" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    const session_rel = "ghostty/session/future-surface";
    try tmp.dir.createDirPath(io_, session_rel);
    var bytes: [manifest_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try (Manifest{ .generation = 1 }).encode(&writer);
    std.mem.writeInt(u16, bytes[4..6], store_version + 1, .little);
    try tmp.dir.writeFile(io_, .{
        .sub_path = "ghostty/session/future-surface/manifest",
        .data = &bytes,
    });

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    try cleanupStaleSessions(alloc, null, 0, &.{});
    try tmp.dir.access(io_, "ghostty/session/future-surface/manifest", .{});
}

test "active session registry tracks registered ids" {
    const testing = std.testing;
    const alloc = testing.allocator;

    try registerActiveSessionId(null, "surface-a");
    defer unregisterActiveSessionId(null, "surface-a");
    try registerActiveSessionId(null, "surface-b");
    defer unregisterActiveSessionId(null, "surface-b");

    const snap = try snapshotRegisteredSessionIds(alloc, null);
    defer freeSessionIdSnapshot(alloc, snap);
    try testing.expect(sessionIdIsActive("surface-a", snap));
    try testing.expect(sessionIdIsActive("surface-b", snap));
    try testing.expect(!sessionIdIsActive("surface-c", snap));

    try testing.expectError(
        error.SessionAlreadyActive,
        registerActiveSessionId(null, "SURFACE-A"),
    );
}

test "registered stale cleanup uses one explicit IO context" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, testing.io);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    try cleanupRegisteredStaleSessionsWithIo(
        testing.io,
        alloc,
        null,
        0,
    );
}

test "session writer lease rejects case aliases until release" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, testing.io);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const first = try acquireSessionLock(alloc, null, "surface-lock");
    try testing.expectError(
        error.SessionAlreadyActive,
        acquireSessionLock(alloc, null, "SURFACE-LOCK"),
    );
    releaseSessionLock(first);

    const after_release = try acquireSessionLock(alloc, null, "SURFACE-LOCK");
    releaseSessionLock(after_release);
}

test "session writer lease retries a transient cleanup owner" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, testing.io);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const cleanup_lease = try acquireSessionLock(alloc, null, "surface-race");
    const Release = struct {
        fn run(file: std.Io.File) void {
            std.Io.sleep(
                std.testing.io,
                .fromMilliseconds(10),
                .awake,
            ) catch {};
            releaseSessionLock(file);
        }
    };
    const release_thread = try std.Thread.spawn(.{}, Release.run, .{cleanup_lease});
    defer release_thread.join();

    const writer_lease = try acquireSessionLockRetrying(
        alloc,
        null,
        "surface-race",
        50,
        1,
    );
    releaseSessionLock(writer_lease);
}

test "stale cleanup preserves a store leased by another process" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, testing.io);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const session_path = try sessionDirPath(alloc, null, "leased-surface");
    defer alloc.free(session_path);
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "" },
    });

    const lease = try acquireSessionLock(alloc, null, "LEASED-SURFACE");
    defer releaseSessionLock(lease);
    try cleanupStaleSessions(alloc, null, -1, &.{});

    var dir = try openSessionDir(session_path, false);
    defer dir.close(testing.io);
    try dir.access(testing.io, file_manifest, .{});
}

test "stale cleanup repairs retained recognized store permissions" {
    if (comptime @import("builtin").os.tag == .windows) return;

    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const session_path = try sessionDirPath(alloc, null, "retained-permissions");
    defer alloc.free(session_path);
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "history" },
    });

    var dir = try openSessionDir(session_path, true);
    defer dir.close(io_);
    try dir.setPermissions(io_, .fromMode(0o777));
    var iter = dir.iterate();
    while (try iter.next(io_)) |entry| {
        if (entry.kind != .file) continue;
        var file = try dir.openFile(io_, entry.name, .{ .mode = .read_write });
        defer file.close(io_);
        try file.setPermissions(io_, .fromMode(0o666));
    }

    try cleanupStaleSessions(alloc, null, std.math.maxInt(i64), &.{});

    try testing.expectEqual(
        @as(u32, 0),
        (try dir.stat(io_)).permissions.toMode() & 0o077,
    );
    var repaired = dir.iterate();
    while (try repaired.next(io_)) |entry| {
        if (entry.kind != .file) continue;
        try testing.expectEqual(
            @as(u32, 0),
            (try dir.statFile(io_, entry.name, .{})).permissions.toMode() & 0o077,
        );
    }
}

test "cleanup ownership excludes a surface until deletion finishes" {
    const testing = std.testing;

    try registerCleanupSessionId(null, "surface-cleanup-race");
    const Release = struct {
        fn run() void {
            std.Io.sleep(
                std.testing.io,
                .fromMilliseconds(10),
                .awake,
            ) catch {};
            unregisterCleanupSessionId(null, "surface-cleanup-race");
        }
    };
    const release_thread = try std.Thread.spawn(.{}, Release.run, .{});
    defer release_thread.join();

    try registerActiveSessionIdRetrying(null, "surface-cleanup-race", 50, 1);
    defer unregisterActiveSessionId(null, "surface-cleanup-race");
    try testing.expectError(
        error.SessionAlreadyActive,
        registerCleanupSessionId(null, "SURFACE-CLEANUP-RACE"),
    );
}

test "more than the cleanup scan limit of leases cannot starve stale stores" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const lease = try acquireSessionLock(alloc, null, "isolated-lease");
    defer releaseSessionLock(lease);

    var base = try tmp.dir.openDir(io_, "ghostty/session", .{ .iterate = true });
    defer base.close(io_);
    var lock_dir = try base.openDir(io_, session_lock_namespace, .{});
    defer lock_dir.close(io_);
    var name_buf: [32]u8 = undefined;
    for (0..stale_session_cleanup_max_entries) |index| {
        const name = try std.fmt.bufPrint(&name_buf, "historical-{d}", .{index});
        var file = try lock_dir.createFile(io_, name, .{});
        file.close(io_);
    }

    const stale_path = try sessionDirPath(alloc, null, "stale-after-many-leases");
    defer alloc.free(stale_path);
    _ = try publish(stale_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "history" },
    });

    try cleanupStaleSessions(alloc, null, -1, &.{});
    try testing.expectError(
        error.FileNotFound,
        base.access(io_, "stale-after-many-leases", .{}),
    );
}

test "stale cleanup refuses recursive residue outside the flat store layout" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    const session_path = try sessionDirPath(alloc, null, "bounded-delete");
    defer alloc.free(session_path);
    _ = try publish(session_path, .{
        .manifest = .{ .generation = 1, .cols = 10, .rows = 3 },
        .ready = "ready",
        .history_primary = .{ .replace = "history" },
    });
    try tmp.dir.createDirPath(io_, "ghostty/session/bounded-delete/residue/deep");
    try tmp.dir.writeFile(io_, .{
        .sub_path = "ghostty/session/bounded-delete/residue/deep/unowned",
        .data = "must not be traversed",
    });

    try cleanupStaleSessions(alloc, null, -1, &.{});
    try tmp.dir.access(
        io_,
        "ghostty/session/bounded-delete/residue/deep/unowned",
        .{},
    );
}

test "stale cleanup resumes an interrupted owned tombstone without a manifest" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    var environment = try TestEnvironmentGuard.init(alloc, io_);
    defer environment.deinit();
    _ = setenv("XDG_STATE_HOME", tmp_base, 1);

    try tmp.dir.createDirPath(
        io_,
        "ghostty/session/.cleanup/interrupted-store",
    );
    try tmp.dir.writeFile(io_, .{
        .sub_path = "ghostty/session/.cleanup/interrupted-store/ready.0.gsnp",
        .data = "remaining transcript",
    });

    try cleanupStaleSessions(alloc, null, -1, &.{});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(
            io_,
            "ghostty/session/.cleanup/interrupted-store",
            .{},
        ),
    );
}

test "publish fails closed when an expected manifest disappears" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_path = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(session_path);

    var progress: PublishProgress = .{};
    try testing.expectError(
        error.CommittedManifestUnavailable,
        publishWithProgress(session_path, .{
            .manifest = .{ .generation = 2, .cols = 10, .rows = 3 },
            .ready = "new-ready",
            .requires_committed_manifest = true,
        }, &progress),
    );
    try testing.expect(!progress.manifest_committed);
}

test "flattened alternate history remains newer than the disk watermark" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try Terminal.init(io_, alloc, .{
        .cols = 24,
        .rows = 4,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    for (0..16) |row| {
        var buf: [32]u8 = undefined;
        try term.printString(try std.fmt.bufPrint(&buf, "PRIMARY-{d}\r\n", .{row}));
    }
    _ = try term.switchScreen(.alternate);
    for (0..8) |row| {
        var buf: [32]u8 = undefined;
        try term.printString(try std.fmt.bufPrint(&buf, "ALT-{d}\r\n", .{row}));
    }

    const ready = try encodeReady(alloc, &term, .ground);
    var loaded: Loaded = .{
        .manifest = .{ .cols = 24, .rows = 4 },
        .ready_bytes = ready,
        .history_primary = try alloc.alloc(u8, 0),
    };
    defer loaded.deinit(alloc);
    var restored = try restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    const primary = restored.terminal.?.screens.get(.primary) orelse unreachable;
    const inspection = inspectHistoryPagesSince(
        primary,
        restored.persisted_newest_history_page_serial,
    );
    try testing.expect(inspection.pending_pages > 0);
}

test "steady history inspection stops at the committed page" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var term = try Terminal.init(testing.io, alloc, .{
        .cols = 20,
        .rows = 4,
        .max_scrollback_bytes = 64 * 1024 * 1024,
    });
    defer term.deinit(alloc);
    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    for (0..5_000) |_| stream.nextSlice("old history row\r\n");
    const primary = term.screens.get(.primary) orelse term.screens.active;
    const initial = inspectHistoryPagesSince(primary, null);
    try testing.expect(initial.pending_pages > 0);

    for (0..5_000) |_| stream.nextSlice("new history row\r\n");
    const delta = inspectHistoryPagesSince(primary, initial.newest_serial);
    try testing.expect(delta.previous_found);
    try testing.expect(delta.pending_pages > 0);
    try testing.expectEqual(delta.pending_pages + 1, delta.inspected_pages);
}
