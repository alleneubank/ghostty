//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const internal_os = @import("../os/main.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");
const persisted_scrollback = @import("persisted_scrollback.zig");

extern "c" fn setenv(name: ?[*:0]const u8, value: ?[*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: ?[*:0]const u8) c_int;

const log = std.log.scoped(.io_exec);

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen.
renderer_wakeup: xev.Async,

/// The mailbox for notifying the renderer of things.
renderer_mailbox: *renderer.Thread.Mailbox,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// Persisted scrollback checkpoint state for session-directory restore.
persisted: ?PersistedState = null,

/// If set, apply the restore banner after the first post-restore `resize`
/// reflow. Injecting earlier (threadEnter / first PTY bytes) loses to the
/// 25ms coalesced resize: cells log as applied then reflow drops them.
pending_restore_marker_timestamp: ?i64 = null,

/// After the first apply, re-check on the next few resizes so a window-
/// restore size storm cannot reflow the banner away silently.
restore_marker_reassert_remaining: u8 = 0,

/// Timestamp used for reassert (same label as the first apply).
restore_marker_applied_timestamp: ?i64 = null,

/// Coordination state for bounded termination flushing.
termination: TerminationState = .{},

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var input = try alloc.alloc(
            Input,
            self.input.list.items.len,
        );
        for (self.input.list.items, 0..) |item, i| {
            input[i] = switch (item) {
                .raw => |v| .{ .string = try alloc.dupe(u8, v) },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            };
        }

        return input;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,
    };
};

const PersistedState = struct {
    session_dir: []u8,
    session_id: ?[]u8,
    // Serializes filesystem publishes for a single session directory. Never
    // acquire renderer_state.mutex while holding this lock; capture and state
    // reconciliation remain under renderer_state.mutex outside the publish
    // critical section to avoid lock-order inversions.
    publish_mutex: std.Io.Mutex = .init,
    // `scrollback-snapshot-limit` caps the on-disk history PAGE log only.
    limit: usize,
    screen_interval_ms: u32 = persisted_scrollback_default_screen_interval_ms,
    row_batch: configpkg.Config.ScrollbackPersistRowBatch = .{},
    retention_seconds: i64 = persisted_scrollback.stale_session_retention_seconds,
    /// Live complete-history watermark already considered by persistence. It
    /// can exceed the retained file page count when the byte cap is saturated.
    last_persisted_history_pages: usize = 0,
    /// Complete PAGE records retained in history.primary and declared by the
    /// manifest. This can lag the live watermark at the byte cap.
    retained_history_pages: usize = 0,
    /// Generation of the oldest complete history page last observed on disk.
    /// This catches same-count replacement when PageList recycles a pruned
    /// page node.
    oldest_history_page_serial: ?u64 = null,
    history_size_bytes: usize = 0,
    history_invalidated: bool = false,
    history_saturated: bool = false,
    ready_written: bool = false,
    last_header_dims: ?PersistedHeaderDims = null,
    dirty: bool = false,
    dirty_generation: u64 = 0,
    notify_pending: bool = false,
    created_at: ?std.Io.Timestamp = null,
    dirty_started_at: ?std.Io.Timestamp = null,
    last_dirty_at: ?std.Io.Timestamp = null,
    retry_count: u8 = 0,

    fn init(
        alloc: Allocator,
        config: *const configpkg.Config,
        session_id: ?[]const u8,
        restored: ?*const persisted_scrollback.Loaded,
    ) !?PersistedState {
        const limit = config.@"scrollback-snapshot-limit";
        if (limit == 0) {
            log.debug("persisted scrollback save disabled reason=snapshot-limit-zero", .{});
            return null;
        }
        if (config.@"scrollback-persist-mode" == .disabled) {
            log.debug("persisted scrollback save disabled reason=persist-mode-disabled", .{});
            return null;
        }

        const sid = session_id orelse {
            log.debug("persisted scrollback save unavailable reason=no-session-id", .{});
            return null;
        };
        if (sid.len == 0) {
            log.debug("persisted scrollback save unavailable reason=empty-session-id", .{});
            return null;
        }
        if (!persisted_scrollback.isValidSessionId(sid)) {
            log.debug("persisted scrollback save unavailable reason=invalid-session-id", .{});
            return null;
        }

        const session_dir = try persisted_scrollback.sessionDirPath(alloc, sid);
        errdefer alloc.free(session_dir);

        const history_size_bytes = persisted_scrollback.historyFileSize(session_dir) catch |err| size: {
            if (err != error.FileNotFound) {
                log.warn("persisted scrollback size unavailable dir={s} err={}", .{ session_dir, err });
            }
            break :size 0;
        };

        log.info(
            "persisted scrollback save enabled dir={s} limit={} session_id={s}",
            .{ session_dir, limit, sid },
        );

        const state: PersistedState = .{
            .session_dir = session_dir,
            .session_id = try alloc.dupe(u8, sid),
            .limit = limit,
            .screen_interval_ms = config.@"scrollback-persist-screen-interval-ms",
            .row_batch = config.@"scrollback-persist-row-batch",
            .retention_seconds = persisted_scrollback.retentionSecondsFromDays(
                config.@"scrollback-persist-retention-days",
            ),
            .last_persisted_history_pages = if (restored) |v| v.manifest.history_pages_primary else 0,
            .retained_history_pages = if (restored) |v| v.manifest.history_pages_primary else 0,
            .oldest_history_page_serial = null,
            .history_size_bytes = history_size_bytes,
            .history_invalidated = restored == null and history_size_bytes > 0,
            .history_saturated = history_size_bytes >= limit,
            .ready_written = restored != null,
            .last_header_dims = if (restored) |v| .{
                .cols = v.manifest.cols,
                .rows = v.manifest.rows,
            } else null,
            .created_at = std.Io.Timestamp.now(global.io(), .awake),
        };
        return state;
    }

    fn deinit(self: *PersistedState, alloc: Allocator) void {
        if (self.session_id) |sid| {
            persisted_scrollback.unregisterActiveSessionId(sid);
        }
        alloc.free(self.session_dir);
        if (self.session_id) |value| alloc.free(value);
        self.* = undefined;
    }
};

const PersistedHeaderDims = struct {
    cols: u16,
    rows: u16,
};

pub const PersistedScrollbackFlushOptions = struct {
    is_final_flush: bool = false,
};

pub const persisted_scrollback_debounce_ms = 400;
const persisted_scrollback_default_screen_interval_ms: u32 = 5_000;
const persisted_scrollback_lazy_first_write_ms = 10_000;
const persisted_scrollback_idle_skip_ms = 2_000;
const persisted_scrollback_retry_base_ms = 250;
const persisted_scrollback_retry_cap_ms = 2_000;
const persisted_scrollback_final_flush_max_history_pages: usize = 32;

fn shouldSkipFinalHistoryRewrite(
    is_final_flush: bool,
    history_invalidated: bool,
    history_pages: usize,
) bool {
    // An invalid load leaves stale bytes that must be replaced. The final
    // flush page cap applies to valid prior history epochs only; the
    // configured byte limit still bounds the replacement payload.
    return is_final_flush and !history_invalidated and
        history_pages > persisted_scrollback_final_flush_max_history_pages;
}

pub const TerminationResult = enum(u8) {
    pending,
    flushed,
    flush_failed,
    timed_out,
};

pub const PersistedScrollbackFlushResult = enum(u8) {
    skipped,
    published,
};

const TerminationState = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    request_id: u64 = 0,
    completed_id: u64 = 0,
    result: TerminationResult = .pending,

    fn requested(self: *TerminationState) bool {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.request_id != 0;
    }

    fn begin(self: *TerminationState) u64 {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        self.request_id +%= 1;
        self.completed_id = 0;
        self.result = .pending;
        return self.request_id;
    }

    fn complete(
        self: *TerminationState,
        request_id: u64,
        result: TerminationResult,
    ) void {
        const io = global.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (request_id != self.request_id) return;
        self.completed_id = request_id;
        self.result = result;
        self.cond.broadcast(io);
    }

    fn wait(
        self: *TerminationState,
        request_id: u64,
        timeout_ns: u64,
    ) TerminationResult {
        const io = global.io();
        const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const deadline = start_ns + @as(i96, @intCast(timeout_ns));

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        while (self.completed_id != request_id) {
            const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (now >= deadline) return .timed_out;
            const remaining_ns: u64 = @intCast(deadline - now);
            const sleep_ns: u64 = @min(remaining_ns, 1 * std.time.ns_per_ms);
            self.mutex.unlock(io);
            std.Io.sleep(io, .fromNanoseconds(@intCast(sleep_ns)), .awake) catch {};
            self.mutex.lockUncancelable(io);
        }
        return self.result;
    }
};

const PersistedScheduleState = struct {
    dirty: bool,
    ready_written: bool = true,
    first_write_age_ms: ?u64 = null,
    dirty_age_ms: u64,
    idle_ms: u64,
    screen_interval_ms: u64 = persisted_scrollback_default_screen_interval_ms,
};

const PersistedScheduleDecision = union(enum) {
    none,
    skip,
    flush,
    reschedule: u64,
};

fn persistedScrollbackShouldSkipFlush(state: PersistedScheduleState) bool {
    if (!state.dirty) return true;
    // First durable write: only the lazy age gate applies. Do not apply the
    // idle-skip once the session is old enough, or a quiet surface never
    // creates its store (ready_written stays false forever).
    if (!state.ready_written) {
        const age_ms = state.first_write_age_ms orelse return false;
        return age_ms < persisted_scrollback_lazy_first_write_ms;
    }

    // Max staleness is a starvation guard. It wins over idle suppression so a
    // dirty terminal cannot remain dirty forever after one quiet window.
    if (state.dirty_age_ms >= state.screen_interval_ms) return false;
    return state.idle_ms > persisted_scrollback_idle_skip_ms;
}

fn persistedScrollbackScheduleDecision(
    state: PersistedScheduleState,
) PersistedScheduleDecision {
    if (!state.dirty) return .none;
    if (persistedScrollbackShouldSkipFlush(state)) return .skip;
    if (state.dirty_age_ms >= state.screen_interval_ms) return .flush;
    if (state.idle_ms >= persisted_scrollback_debounce_ms) return .flush;

    const quiet_remaining = persisted_scrollback_debounce_ms - state.idle_ms;
    const stale_remaining = state.screen_interval_ms - state.dirty_age_ms;
    return .{ .reschedule = @max(@as(u64, 1), @min(quiet_remaining, stale_remaining)) };
}

fn persistedScrollbackRescheduleDelay(state: PersistedScheduleState) ?u64 {
    if (!state.dirty) return null;

    var delay_ms: u64 = if (state.dirty_age_ms >= state.screen_interval_ms)
        1
    else
        state.screen_interval_ms - state.dirty_age_ms;

    if (!state.ready_written) {
        if (state.first_write_age_ms) |age_ms| {
            if (age_ms < persisted_scrollback_lazy_first_write_ms) {
                delay_ms = @max(delay_ms, persisted_scrollback_lazy_first_write_ms - age_ms);
            }
        }
    }

    return @max(@as(u64, 1), delay_ms);
}

fn persistedScrollbackGateState(
    persisted: *const PersistedState,
    now: std.Io.Timestamp,
) PersistedScheduleState {
    const dirty_started_at = persisted.dirty_started_at orelse now;
    const last_dirty_at = persisted.last_dirty_at orelse dirty_started_at;
    return .{
        .dirty = persisted.dirty,
        .ready_written = persisted.ready_written,
        .first_write_age_ms = instantAgeMs(now, persisted.created_at),
        .dirty_age_ms = @intCast(sinceSafeNs(now, dirty_started_at) / std.time.ns_per_ms),
        .idle_ms = @intCast(sinceSafeNs(now, last_dirty_at) / std.time.ns_per_ms),
        .screen_interval_ms = persisted.screen_interval_ms,
    };
}

fn persistedScrollbackRetryDelayMs(retry_count: u8) u64 {
    const shift = @min(retry_count, 3);
    const delay = @as(u64, persisted_scrollback_retry_base_ms) << @intCast(shift);
    return @min(delay, persisted_scrollback_retry_cap_ms);
}

fn timestampNow() std.Io.Timestamp {
    return std.Io.Timestamp.now(global.io(), .awake);
}

fn timestampSubtractNs(ts: std.Io.Timestamp, ns: u64) std.Io.Timestamp {
    return ts.subDuration(.fromNanoseconds(@intCast(ns)));
}

fn sinceSafeNs(later: std.Io.Timestamp, earlier: std.Io.Timestamp) u64 {
    // Timestamps can cross threads; treat inverted order as zero age rather
    // than trusting a negative duration.
    if (later.nanoseconds < earlier.nanoseconds) return 0;
    return @intCast(earlier.durationTo(later).toNanoseconds());
}

fn instantAgeMs(now: std.Io.Timestamp, then: ?std.Io.Timestamp) ?u64 {
    const start = then orelse return null;
    return @intCast(sinceSafeNs(now, start) / std.time.ns_per_ms);
}

fn requestPersistedScrollbackLifecycleFlushLocked(
    persisted: *PersistedState,
    now: std.Io.Timestamp,
) void {
    persisted.dirty_started_at = timestampSubtractNs(
        now,
        @as(u64, persisted.screen_interval_ms) * std.time.ns_per_ms,
    );
}

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    enquiry_response: []const u8,
    conditional_state: configpkg.ConditionalState,
    scrollback_persist_retention_seconds: i64,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .conditional_state = config._conditional_state,
            .scrollback_persist_retention_seconds = persisted_scrollback.retentionSecondsFromDays(
                config.@"scrollback-persist-retention-days",
            ),

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

fn maybeLoadPersistedScrollback(
    alloc: Allocator,
    config: *const configpkg.Config,
    session_id: ?[]const u8,
) ?persisted_scrollback.Loaded {
    const limit = config.@"scrollback-snapshot-limit";
    if (limit == 0) {
        log.info("persisted scrollback restore disabled reason=snapshot-limit-zero", .{});
        return null;
    }
    if (config.@"scrollback-persist-mode" == .disabled) {
        log.info("persisted scrollback restore disabled reason=persist-mode-disabled", .{});
        return null;
    }

    const sid = session_id orelse {
        log.info("persisted scrollback restore unavailable reason=no-session-id", .{});
        return null;
    };
    if (sid.len == 0) {
        log.info("persisted scrollback restore unavailable reason=empty-session-id", .{});
        return null;
    }

    const path = persisted_scrollback.sessionDirPath(alloc, sid) catch |err| {
        log.warn("persisted scrollback restore skipped reason=path-error err={}", .{err});
        return null;
    };
    defer alloc.free(path);

    const loaded = persisted_scrollback.load(alloc, path, .{
        .history = limit,
    }) catch |err| {
        log.warn("persisted scrollback restore skipped path={s} err={}", .{ path, err });
        return null;
    };

    log.info(
        "persisted scrollback restore loaded dir={s} cols={} rows={} history_pages={} session_id={s}",
        .{
            path,
            loaded.manifest.cols,
            loaded.manifest.rows,
            loaded.manifest.history_pages_primary,
            sid,
        },
    );

    return loaded;
}

const restored_month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// Platforms where POSIX `localtime_r` + BSD/glibc `tm_zone` are available.
const restored_localtime_r = builtin.link_libc and switch (builtin.os.tag) {
    .linux,
    .macos,
    .ios,
    .watchos,
    .tvos,
    .visionos,
    .freebsd,
    .openbsd,
    .netbsd,
    .dragonfly,
    => true,
    else => false,
};

/// libc `struct tm` for Darwin/Linux/BSD (includes `tm_gmtoff` / `tm_zone`).
const RestoredLibcTm = if (restored_localtime_r) extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
} else void;

const localtime_r_fn = if (restored_localtime_r)
    struct {
        extern "c" fn localtime_r(timer: *const std.c.time_t, result: *RestoredLibcTm) ?*RestoredLibcTm;
    }.localtime_r
else {};

/// Civil wall-clock fields for the restore banner label.
const RestoredCivilTime = struct {
    year: u16,
    month: u8, // 1-12
    day: u8, // 1-31
    hour: u8,
    minute: u8,
    second: u8,
    /// Short zone label: "PDT", "CST", "UTC", etc.
    zone: []const u8,
};

/// Convert epoch seconds to the user's local civil time via libc
/// `localtime_r` (honors `$TZ` and the system zone database, including DST).
/// Returns null when libc is unavailable or conversion fails — callers fall
/// back to UTC formatting.
fn restoredCivilTimeLocal(timestamp: i64) ?RestoredCivilTime {
    if (comptime !restored_localtime_r) return null;
    // time_t is signed on our platforms; reject pre-epoch.
    if (timestamp < 0) return null;

    var t: std.c.time_t = @intCast(timestamp);
    var out: RestoredLibcTm = undefined;
    if (localtime_r_fn(&t, &out) == null) return null;

    const month_i: i32 = out.tm_mon + 1;
    if (month_i < 1 or month_i > 12) return null;
    if (out.tm_mday < 1 or out.tm_mday > 31) return null;
    if (out.tm_hour < 0 or out.tm_hour > 23) return null;
    if (out.tm_min < 0 or out.tm_min > 59) return null;
    if (out.tm_sec < 0 or out.tm_sec > 60) return null; // leap second
    if (out.tm_year + 1900 < 0 or out.tm_year + 1900 > 9999) return null;

    const zone: []const u8 = if (out.tm_zone) |z|
        std.mem.span(z)
    else
        "local";

    return .{
        .year = @intCast(out.tm_year + 1900),
        .month = @intCast(month_i),
        .day = @intCast(out.tm_mday),
        .hour = @intCast(out.tm_hour),
        .minute = @intCast(out.tm_min),
        .second = @intCast(out.tm_sec),
        .zone = zone,
    };
}

fn restoredCivilTimeUtc(timestamp: i64) RestoredCivilTime {
    const secs: u64 = @intCast(@max(timestamp, 0));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return .{
        .year = @intCast(year_day.year),
        .month = month_day.month.numeric(),
        .day = @intCast(month_day.day_index + 1),
        .hour = day_seconds.getHoursIntoDay(),
        .minute = day_seconds.getMinutesIntoHour(),
        .second = day_seconds.getSecondsIntoMinute(),
        .zone = "UTC",
    };
}

fn formatRestoredSessionLabel(
    alloc: Allocator,
    civil: RestoredCivilTime,
) Allocator.Error![]u8 {
    const month_name = restored_month_names[civil.month - 1];
    return std.fmt.allocPrint(
        alloc,
        "[Restored {s} {d}, {d} at {d:0>2}:{d:0>2}:{d:0>2} {s}]",
        .{
            month_name,
            civil.day,
            civil.year,
            civil.hour,
            civil.minute,
            civil.second,
            civil.zone,
        },
    );
}

/// Human-readable restore divider label. Uses the host local timezone when
/// available (via `localtime_r`); otherwise UTC. The on-disk timestamp remains
/// epoch seconds — only the painted label is local.
fn restoredSessionLabel(alloc: Allocator, timestamp: i64) Allocator.Error![]u8 {
    const civil = restoredCivilTimeLocal(timestamp) orelse restoredCivilTimeUtc(timestamp);
    return formatRestoredSessionLabel(alloc, civil);
}

fn restoredSessionMarker(
    alloc: Allocator,
    cols: usize,
    timestamp: i64,
) Allocator.Error![]u8 {
    _ = cols;
    const label = try restoredSessionLabel(alloc, timestamp);
    defer alloc.free(label);

    // Dim (SGR 2) divider text. Leading/trailing \r\n: fresh row after the
    // junction park so the new shell starts below the banner.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\r\n\x1b[0m\x1b[2m");
    try out.appendSlice(alloc, label);
    try out.appendSlice(alloc, "\x1b[0m\r\n");
    return try out.toOwnedSlice(alloc);
}

/// Apply a pending restore banner once layout is stable. Returns true if a
/// pending marker was consumed (applied, restyled, or already correct).
/// Pending is only cleared on success so a failed append can retry later.
fn tryApplyPendingRestoreMarker(self: *Termio, reason: []const u8) bool {
    const ts = self.pending_restore_marker_timestamp orelse return false;
    // Always go through append: it restyles UTC/reverse leftovers to the
    // current local-TZ dim label and only no-ops when the text already matches.
    const ok = appendRestoredSessionMarkerWithPolicy(
        self.alloc,
        &self.terminal,
        ts,
        true,
    );
    if (ok) {
        self.pending_restore_marker_timestamp = null;
        self.restore_marker_applied_timestamp = ts;
        self.restore_marker_reassert_remaining = 8;
        log.info(
            "persisted scrollback restore marker phase={s} cols={} rows={}",
            .{ reason, self.terminal.cols, self.terminal.rows },
        );
    }
    return ok;
}

/// After reflow, re-apply if the banner was lost or still needs local-TZ restyle.
fn tryReassertRestoreMarker(self: *Termio) void {
    if (self.restore_marker_reassert_remaining == 0) return;
    self.restore_marker_reassert_remaining -= 1;
    const ts = self.restore_marker_applied_timestamp orelse return;
    // append is idempotent when the dim local label is already correct.
    if (appendRestoredSessionMarker(self.alloc, &self.terminal, ts)) {
        log.info(
            "persisted scrollback restore marker phase=reassert cols={} rows={} remaining={}",
            .{ self.terminal.cols, self.terminal.rows, self.restore_marker_reassert_remaining },
        );
    }
}

/// True if a cell is real restored content for junction placement — not an
/// empty/bg-only cell and not pure padding (space/tab/nbsp). READY snapshots
/// often fill the active area with spaces / bg cells; `Cell.isEmpty` treats
/// those as non-empty and parks the banner on the bottom row.
fn cellIsJunctionContent(cell: terminalpkg.page.Cell) bool {
    if (!cell.hasText()) return false;
    const cp = cell.codepoint();
    return switch (cp) {
        ' ', '\t', 0x00A0 => false,
        else => true,
    };
}

/// Active-area row has at least one non-padding text cell.
fn activeRowHasJunctionContent(term: *terminalpkg.Terminal, y: u16) bool {
    const screen = term.screens.active;
    const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return false;
    const rac = pin.rowAndCell();
    const page = pin.node.page();
    const cells = page.getCells(rac.row);
    for (cells) |cell| {
        if (cellIsJunctionContent(cell)) return true;
    }
    return false;
}

/// Last active row with non-padding text, or null if the active area is empty
/// of real content (only padding / blank).
fn lastActiveJunctionRow(term: *terminalpkg.Terminal) ?u16 {
    if (term.rows == 0) return null;
    var y: u16 = term.rows;
    while (y > 0) {
        y -= 1;
        if (activeRowHasJunctionContent(term, y)) return y;
    }
    return null;
}

/// Park the cursor on the last non-padding content row so the marker's
/// leading `\r\n` opens a fresh line *immediately after* restored content,
/// not wherever GHOSTSNP left the cursor in a space-filled READY grid.
fn parkCursorAtRestoredJunction(term: *terminalpkg.Terminal) void {
    const y = lastActiveJunctionRow(term) orelse {
        // Empty content: park top-left so the banner is the first thing.
        if (term.rows > 0 and term.cols > 0) {
            term.setCursorPos(1, 1);
        }
        return;
    };
    // setCursorPos is 1-indexed (row, col).
    term.setCursorPos(@as(usize, y) + 1, 1);
}

/// Minimal terminal prep so the banner write is not black-holed, then park
/// at the restored content / new-shell junction (not the live cursor).
fn prepareTerminalForRestoredMarker(term: *terminalpkg.Terminal) void {
    if (term.screens.active_key != .primary) {
        _ = term.switchScreen(.primary) catch |err| {
            log.warn(
                "persisted scrollback restore marker switchScreen primary failed err={}",
                .{err},
            );
        };
    }

    term.status_display = .main;
    term.scrolling_region = .{
        .top = 0,
        .bottom = if (term.rows > 0) term.rows - 1 else 0,
        .left = 0,
        .right = if (term.cols > 0) term.cols - 1 else 0,
    };
    if (term.modes.get(.insert)) term.modes.set(.insert, false);
    if (!term.modes.get(.wraparound)) term.modes.set(.wraparound, true);
    if (term.modes.get(.origin)) term.modes.set(.origin, false);
    term.screens.active.cursor.pending_wrap = false;

    parkCursorAtRestoredJunction(term);
}

/// Returns true if the active-area row `y` has dim/faint-styled text matching
/// the restore label prefix. Used to prove SGR 2 actually landed on cells.
fn markerRowHasDimText(term: *terminalpkg.Terminal, y: u16) bool {
    const screen = term.screens.active;
    const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return false;
    const rac = pin.rowAndCell();
    const page = pin.node.page();
    const cells = page.getCells(rac.row);
    var saw_bracket = false;
    for (cells) |cell| {
        if (!cell.hasText()) continue;
        if (cell.style_id == 0) continue; // default_id — no dim possible
        const st = page.styles.get(page.memory, cell.style_id);
        if (!st.flags.faint) continue;
        if (cell.codepoint() == '[') saw_bracket = true;
        if (saw_bracket) return true;
    }
    return false;
}

/// True if any active row already has the dim restore label (desired style).
fn markerPresentWithDimStyle(term: *terminalpkg.Terminal) bool {
    var y: u16 = 0;
    while (y < term.rows) : (y += 1) {
        if (markerRowHasDimText(term, y)) return true;
    }
    return false;
}

/// Active row that already has the `[Restored ` label text (any style).
fn findRestoredLabelActiveY(term: *terminalpkg.Terminal) ?u16 {
    const needle = "[Restored ";
    var y: u16 = 0;
    while (y < term.rows) : (y += 1) {
        const pin = term.screens.active.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse continue;
        const rac = pin.rowAndCell();
        const page = pin.node.page();
        const cells = page.getCells(rac.row);
        var ni: usize = 0;
        for (cells) |cell| {
            if (!cell.hasText()) {
                ni = 0;
                continue;
            }
            const cp = cell.codepoint();
            if (cp == needle[ni]) {
                ni += 1;
                if (ni == needle.len) return y;
            } else {
                ni = if (cp == needle[0]) 1 else 0;
            }
        }
    }
    return null;
}

/// True if active row `y` begins with the exact `label` codepoints (no SGR).
fn activeRowStartsWithLabel(term: *terminalpkg.Terminal, y: u16, label: []const u8) bool {
    const pin = term.screens.active.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return false;
    const rac = pin.rowAndCell();
    const page = pin.node.page();
    const cells = page.getCells(rac.row);
    if (label.len > cells.len) return false;
    for (label, 0..) |byte, i| {
        const cell = cells[i];
        if (!cell.hasText()) return false;
        if (cell.codepoint() != byte) return false;
    }
    return true;
}

/// Sequence that overwrites an existing banner row with dim styling (no
/// leading `\r\n` so we do not push a second divider).
fn restoredSessionMarkerRestyle(
    alloc: Allocator,
    timestamp: i64,
) Allocator.Error![]u8 {
    const label = try restoredSessionLabel(alloc, timestamp);
    defer alloc.free(label);
    // \r home, dim label, reset, erase rest of reverse-video / UTC pad.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\r\x1b[0m\x1b[2m");
    try out.appendSlice(alloc, label);
    try out.appendSlice(alloc, "\x1b[0m\x1b[K");
    return try out.toOwnedSlice(alloc);
}

/// Append the restore banner into the terminal grid.
fn appendRestoredSessionMarker(
    alloc: Allocator,
    term: *terminalpkg.Terminal,
    timestamp: i64,
) bool {
    return appendRestoredSessionMarkerWithPolicy(alloc, term, timestamp, false);
}

/// Apply a restore divider, optionally treating a divider in incomplete
/// history as already applied. The first post-restore pass must re-add it so
/// it is visible at the new shell junction; reassert/capture passes must stay
/// idempotent after the shell scrolls it out of the active area.
fn appendRestoredSessionMarkerWithPolicy(
    alloc: Allocator,
    term: *terminalpkg.Terminal,
    timestamp: i64,
    readd_history_marker: bool,
) bool {
    const expected_label = restoredSessionLabel(alloc, timestamp) catch |err| {
        log.warn("persisted scrollback restore marker label alloc failed err={}", .{err});
        return false;
    };
    defer alloc.free(expected_label);

    // Existing banner on the active area: restyle in place when text or style
    // is wrong. Skip only when dim + exact label match.
    if (findRestoredLabelActiveY(term)) |label_y| {
        if (markerRowHasDimText(term, label_y) and
            activeRowStartsWithLabel(term, label_y, expected_label))
        {
            return true;
        }

        prepareTerminalForRestoredMarker(term);
        term.setCursorPos(@as(usize, label_y) + 1, 1);
        const restyle = restoredSessionMarkerRestyle(alloc, timestamp) catch |err| {
            log.warn("persisted scrollback restore marker restyle alloc failed err={}", .{err});
            return false;
        };
        defer alloc.free(restyle);
        var restyle_replay: terminalpkg.TerminalStream = .init(.{
            .allocator = alloc,
            .handler = .init(term),
        });
        defer restyle_replay.deinit();
        restyle_replay.nextSlice(restyle);
        const dim_ok = markerRowHasDimText(term, label_y);
        const text_ok = activeRowStartsWithLabel(term, label_y, expected_label);
        log.info(
            "persisted scrollback restore marker restyled banner_y={} dim={} local_label={} zone_hint={s}",
            .{
                label_y,
                dim_ok,
                text_ok,
                if (restoredCivilTimeLocal(timestamp)) |c| c.zone else "UTC",
            },
        );
        term.flags.dirty.clear = true;
        return dim_ok and text_ok;
    }

    // A marker in incomplete history is not visible at the active junction.
    // The first post-restore pass explicitly re-adds it; all later passes are
    // allowed to treat it as already applied to avoid stacking dividers.
    if (!readd_history_marker and markerPresentOnScreen(alloc, term)) return true;

    const cursor_pre_park_x = term.screens.active.cursor.x;
    const cursor_pre_park_y = term.screens.active.cursor.y;
    const junction_y = lastActiveJunctionRow(term);

    prepareTerminalForRestoredMarker(term);

    const cursor_before_x = term.screens.active.cursor.x;
    const cursor_before_y = term.screens.active.cursor.y;

    const marker = restoredSessionMarker(alloc, term.cols, timestamp) catch |err| {
        log.warn("persisted scrollback restore marker alloc failed err={}", .{err});
        return false;
    };
    defer alloc.free(marker);

    var replay: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(term),
    });
    defer replay.deinit();
    replay.nextSlice(marker);
    if (replay.handler.semantic_failure) {
        log.warn(
            "persisted scrollback restore marker write reported semantic_failure cols={} rows={}",
            .{ term.cols, term.rows },
        );
    }

    const screen = term.screens.active;
    const active_dump = screen.dumpStringAlloc(alloc, .{ .active = .{} }) catch null;
    defer if (active_dump) |d| alloc.free(d);
    const label_ok = if (active_dump) |d|
        std.mem.indexOf(u8, d, "[Restored ") != null
    else
        false;

    // Row above cursor after trailing \r\n should hold the banner.
    const banner_y: u16 = if (screen.cursor.y > 0) screen.cursor.y - 1 else 0;
    const dim_ok = markerRowHasDimText(term, banner_y);

    if (!label_ok) {
        log.warn(
            "persisted scrollback restore marker missing after write cols={} rows={} pre_park=({},{}) junction={?} cursor_before=({},{}) cursor_after=({},{}) active={s} status_display={s}",
            .{
                term.cols,
                term.rows,
                cursor_pre_park_x,
                cursor_pre_park_y,
                junction_y,
                cursor_before_x,
                cursor_before_y,
                screen.cursor.x,
                screen.cursor.y,
                @tagName(term.screens.active_key),
                @tagName(term.status_display),
            },
        );
        return false;
    }

    if (!dim_ok) {
        log.warn(
            "persisted scrollback restore marker text present but dim style missing banner_y={} cursor=({},{})",
            .{ banner_y, screen.cursor.x, screen.cursor.y },
        );
    }

    // Log placement relative to junction (not only dump tail).
    log.info(
        "persisted scrollback restore marker applied cols={} rows={} active={s} pre_park=({},{}) junction={?} park=({},{}) after=({},{}) banner_y={} dim={}",
        .{
            term.cols,
            term.rows,
            @tagName(term.screens.active_key),
            cursor_pre_park_x,
            cursor_pre_park_y,
            junction_y,
            cursor_before_x,
            cursor_before_y,
            screen.cursor.x,
            screen.cursor.y,
            banner_y,
            dim_ok,
        },
    );

    term.flags.dirty.clear = true;
    return true;
}

/// Paint the capture divider on primary without changing the live screen
/// being serialized. The ordinary marker path intentionally resumes a shell
/// on primary; final capture must retain an active alternate so READY can
/// include that visible frame for flattening during the next restore.
fn appendRestoredSessionMarkerForCapture(
    alloc: Allocator,
    term: *terminalpkg.Terminal,
    timestamp: i64,
) bool {
    const active_key = term.screens.active_key;
    if (active_key == .primary) {
        return appendRestoredSessionMarker(alloc, term, timestamp);
    }

    const saved_modes = term.modes;
    const saved_status_display = term.status_display;
    const saved_scrolling_region = term.scrolling_region;
    const saved_previous_char = term.previous_char;

    // Operate on primary because the divider belongs to the restored shell's
    // ordinary content, then restore the complete terminal-wide routing state
    // before encodeReady decides whether the alternate screen is present.
    term.screens.switchTo(.primary);
    defer {
        term.screens.switchTo(active_key);
        term.modes = saved_modes;
        term.status_display = saved_status_display;
        term.scrolling_region = saved_scrolling_region;
        term.previous_char = saved_previous_char;
    }

    return appendRestoredSessionMarker(alloc, term, timestamp);
}

fn markerPresentOnScreen(alloc: Allocator, term: *terminalpkg.Terminal) bool {
    const screen = term.screens.get(.primary) orelse term.screens.active;
    // Full screen (active + incomplete history above it). Complete history
    // pages are separate files; this still catches a banner that has scrolled
    // just above the active top without becoming a complete PAGE yet.
    const contents = screen.dumpStringAlloc(alloc, .{ .screen = .{} }) catch return false;
    defer alloc.free(contents);
    return std.mem.indexOf(u8, contents, "[Restored ") != null;
}

/// Bake a restore banner into the live grid before encoding READY on quit so
/// the next launch loads the divider as ordinary scrollback content.
fn ensureRestoredSessionMarkerForCapture(
    self: *Termio,
    is_final_flush: bool,
) void {
    if (!is_final_flush) return;
    // Renderer lock is already held by capturePersistedScrollback.
    const now: i64 = @intCast(std.Io.Timestamp.now(global.io(), .real).toSeconds());
    _ = appendRestoredSessionMarkerForCapture(self.alloc, &self.terminal, now);
}

/// Restore terminal from loaded session bytes. On failure returns null and
/// leaves the caller to create a fresh terminal.
fn tryRestoreTerminal(
    alloc: Allocator,
    loaded: *const persisted_scrollback.Loaded,
) ?persisted_scrollback.Restored {
    return persisted_scrollback.restore(alloc, global.io(), loaded, .{
        .max_continuation_bytes = 1024 * 1024,
        .reflow_on_next_resize = true,
    }) catch |err| {
        log.warn("persisted scrollback restore decode failed err={}", .{err});
        return null;
    };
}

fn loadedForPersistedState(
    loaded: ?*persisted_scrollback.Loaded,
    restored: ?*const persisted_scrollback.Restored,
) ?*const persisted_scrollback.Loaded {
    return if (restored != null) loaded else null;
}

fn persistedSessionIdToRegister(
    config: *const configpkg.Config,
    session_id: ?[]const u8,
) ?[]const u8 {
    if (config.@"scrollback-snapshot-limit" == 0) return null;
    if (config.@"scrollback-persist-mode" == .disabled) return null;
    const sid = session_id orelse return null;
    if (sid.len == 0 or !persisted_scrollback.isValidSessionId(sid)) return null;
    return sid;
}

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Register before any session files are read so stale-session cleanup
    // cannot delete a directory while a new surface is opening it.
    const registered_session_id = persistedSessionIdToRegister(
        opts.full_config,
        opts.session_id,
    );
    if (registered_session_id) |sid| {
        try persisted_scrollback.registerActiveSessionId(sid);
        errdefer persisted_scrollback.unregisterActiveSessionId(sid);
    }

    var loaded = maybeLoadPersistedScrollback(alloc, opts.full_config, opts.session_id);
    defer if (loaded) |*v| v.deinit(alloc);

    // Prefer a full GHOSTSNP restore when session files decode cleanly.
    // On failure fall back to a fresh terminal (Surface.resize reflows later).
    var restored_term: ?persisted_scrollback.Restored = null;
    defer if (restored_term) |*v| v.deinit(alloc);

    if (loaded) |*loaded_v| {
        restored_term = tryRestoreTerminal(alloc, loaded_v);
    }

    // A manifest/READY load is not enough to preserve the history watermark:
    // if READY restoration fails, the existing primary PAGE log belongs to
    // an invalid store and the next capture must replace it from the live
    // terminal instead of appending to stale bytes.
    const restored_loaded = loadedForPersistedState(
        if (loaded) |*loaded_v| loaded_v else null,
        if (restored_term) |*restored_v| restored_v else null,
    );

    var continuation_bytes: ?[]const u8 = null;
    defer if (continuation_bytes) |b| alloc.free(b);

    var term: terminalpkg.Terminal = term: {
        if (restored_term) |*restored| {
            switch (restored.continuation) {
                .ground => {},
                .bytes => |bytes| {
                    continuation_bytes = alloc.dupe(u8, bytes) catch null;
                },
            }
            // Transfer terminal; Restored.deinit frees remaining continuation only.
            break :term restored.toOwnedTerminal();
        }
        const grid_size = opts.size.grid();
        break :term try terminalpkg.Terminal.init(global.io(), alloc, .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .init(opts.config.palette),
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = .allWithTempDir(global.tmpDirPath()),
        });
    };
    errdefer term.deinit(alloc);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .enquiry_response = opts.config.enquiry_response,
    };

    const thread_enter_state = try ThreadEnterState.create(
        alloc,
        opts.full_config,
    );

    const persisted = try PersistedState.init(
        alloc,
        opts.full_config,
        opts.session_id,
        restored_loaded,
    );

    // Defer banner until the first post-restore resize reflow (see
    // `tryApplyPendingRestoreMarker`). Early inject is wiped by layout.
    const restored_marker_timestamp: ?i64 = if (restored_term != null)
        if (loaded) |*loaded_v| loaded_v.manifest.timestamp else null
    else
        null;

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = .init(.{
            .allocator = alloc,
            .handler = handler,
            // Enable VT continuation tracking so capture can encode READY
            // prefixes with unfinished parser state.
            .continuation_max_bytes = 1024 * 1024,
        }),
        .thread_enter_state = thread_enter_state,
        .persisted = persisted,
        .pending_restore_marker_timestamp = restored_marker_timestamp,
    };

    // Replay continuation after the Terminal is at its final address and the
    // stream has tracking enabled (upstream restore sequence).
    if (continuation_bytes) |bytes| {
        if (bytes.len > 0) self.terminal_stream.nextSlice(bytes);
    }
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
    const retention_seconds = if (self.persisted) |*v|
        v.retention_seconds
    else
        self.config.scrollback_persist_retention_seconds;
    // Snapshot every live session id before unregistering this surface so the
    // close-time sweep cannot treat sibling session dirs as inactive.
    const active_ids = if (self.persisted != null)
        persisted_scrollback.snapshotRegisteredSessionIds(self.alloc) catch null
    else
        null;
    defer if (active_ids) |ids| persisted_scrollback.freeSessionIdSnapshot(self.alloc, ids);

    if (self.persisted) |*v| v.deinit(self.alloc);
    // Do not leave an optional containing the deinitialized state: surface
    // teardown and any later callbacks must observe that persistence is gone.
    self.persisted = null;

    if (active_ids) |ids| {
        _ = persisted_scrollback.cleanupStaleSessionsOnClose(
            self.alloc,
            retention_seconds,
            ids,
        ) catch |err| {
            log.warn("stale session cleanup on close failed err={}", .{err});
        };
    }
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Do *not* inject the restore banner here. Surface restore always
    // delivers a `resize` a few ms later; reflow after a pre-shell inject
    // drops the banner while logs still show "applied" at inject time.
    // See `tryApplyPendingRestoreMarker` from `resize` / `processOutputLocked`.

    // Setup our backend (starts the subprocess / read thread)
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer self.backend.threadExit(data);

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| switch (input) {
        .string => |v| self.queueWrite(data, v, false) catch |err| {
            log.warn("failed to queue input string err={}", .{err});
            return error.InputFailed;
        },
        .file => |f| self.queueWrite(
            data,
            compat_file.readToEndAlloc(
                f,
                self.alloc,
                10 * 1024 * 1024, // 10 MiB max
            ) catch |err| {
                log.warn("failed to read input file err={}", .{err});
                return error.InputFailed;
            },
            false,
        ) catch |err| {
            log.warn("failed to queue input file err={}", .{err});
            return error.InputFailed;
        },
    };
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

pub fn prepareForQuit(
    self: *Termio,
    grace_ms: u32,
    timeout_ms: u32,
) bool {
    const request_id = self.termination.begin();
    self.queueMessage(.{ .prepare_termination = .{
        .request_id = request_id,
        .grace_ms = grace_ms,
    } }, .unlocked);

    const timeout_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
    const result = self.termination.wait(request_id, timeout_ns);
    if (result == .timed_out) {
        log.warn(
            "termination flush timed out request_id={} timeout_ms={}",
            .{ request_id, timeout_ms },
        );
    }

    return result == .flushed;
}

pub fn completeTermination(
    self: *Termio,
    request_id: u64,
    result: TerminationResult,
) void {
    self.termination.complete(request_id, result);
}

/// Return whether this Termio has entered the termination path. The IO stop
/// callback uses this to avoid starting a second unbounded final flush after a
/// bounded termination request has already been attempted.
pub fn terminationRequested(self: *Termio) bool {
    return self.termination.requested();
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(&self.config);
    td.backend.changeConfig(&self.config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette.
    self.terminal.colors.palette.changeDefault(config.palette);
    self.terminal.flags.dirty.palette = true;

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(.allWithTempDir(global.tmpDirPath()));
}

/// Resize the terminal.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    size: renderer.Size,
) !void {
    self.size = size;
    const grid_size = size.grid();

    // Update the size of our pty.
    try self.backend.resize(grid_size, size.terminal());

    // Enter the critical area that we want to keep small
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // A column change can reflow existing history rows in place. The
        // persisted append log has to be rebuilt so restore doesn't combine
        // stale pre-resize rows with the new layout.
        const old_cols = self.terminal.cols;
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
            },
        );

        // Post-restore: inject the divider only after reflow so it is not
        // wiped by this resize (the common window-restore path). Later
        // resizes in the size storm reassert if reflow dropped the line.
        if (self.tryApplyPendingRestoreMarker("after_resize")) {
            self.renderer_wakeup.notify() catch {};
        } else {
            self.tryReassertRestoreMarker();
        }

        // If we have size reporting enabled we need to send a report.
        if (self.terminal.modes.get(.in_band_size_reports)) {
            try self.sizeReportLocked(td, .mode_2048);
        }

        if (old_cols != grid_size.columns) self.markPersistedScrollbackInvalidatedLocked();
        self.markPersistedScrollbackDirtyLocked();
    }

    // Mail the renderer so that it can update the GPU and re-render
    _ = self.renderer_mailbox.push(global.io(), .{ .resize = size }, .{ .forever = {} });
    self.renderer_wakeup.notify() catch {};
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    const grid_size = self.size.grid();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.modes.set(.synchronized_output, false);
    self.renderer_wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we're on the alternate screen, we do not clear. Since this is an
        // emulator-level screen clear, this messes up the running programs
        // knowledge of where the cursor is and causes rendering issues. So,
        // for alt screen, we do nothing.
        if (self.terminal.screens.active_key == .alternate) return;

        // Clear our selection
        self.terminal.screens.active.clearSelection();

        // Clear our scrollback
        if (history) self.terminal.eraseDisplay(.scrollback, false);

        // If we're not at a prompt, we just delete above the cursor.
        if (!self.terminal.cursorIsAtPrompt()) {
            if (self.terminal.screens.active.cursor.y > 0) {
                self.terminal.screens.active.eraseActive(
                    self.terminal.screens.active.cursor.y - 1,
                );
            }

            // Clear all Kitty graphics state for this screen. This copies
            // Kitty's behavior when Cmd+K deletes all Kitty graphics. I
            // didn't spend time researching whether it only deletes Kitty
            // graphics that are placed above the cursor or if it deletes
            // all of them. We delete all of them for now but if this behavior
            // isn't fully correct we should fix this later.
            self.terminal.screens.active.kitty_images.delete(
                self.terminal.io(),
                self.terminal.screens.active.alloc,
                &self.terminal,
                .{ .all = true },
            );

            self.markPersistedScrollbackDirtyLocked();
            return;
        }

        // At a prompt, we want to first fully clear the screen, and then after
        // send a FF (0x0C) to the shell so that it can repaint the screen.
        // Mark the current row as a not a prompt so we can properly
        // clear the full screen in the next eraseDisplay call.
        // TODO: fix this
        // self.terminal.markSemanticPrompt(.command);
        // assert(!self.terminal.cursorIsAtPrompt());
        self.terminal.eraseDisplay(.complete, false);
        self.markPersistedScrollbackDirtyLocked();
    }

    // If we reached here it means we're at a prompt, so we send a form-feed.
    try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.scrollViewport(scroll);
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
    }

    try self.renderer_wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.processOutputLocked(buf);
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(self: *Termio, buf: []const u8) void {
    // Do not apply the restore marker here. First PTY bytes often arrive
    // before the coalesced (25ms) post-restore resize; injecting then is
    // wiped by reflow. Marker is applied from `resize` only.

    // Schedule a render. We can call this first because we have the lock.
    self.terminal_stream.handler.queueRender() catch unreachable;

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        _ = self.renderer_mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} });
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }

    self.markPersistedScrollbackDirtyLocked();
}

fn markPersistedScrollbackDirtyLocked(self: *Termio) void {
    const persisted = if (self.persisted) |*value| value else return;
    const now = timestampNow();

    // Flush reconciliation uses this generation to distinguish the captured
    // state from resize/dirty events that happen while publish runs without
    // the renderer lock. Monotonic disk advances may still be recorded after a
    // mismatch, but invalidation and dirty flags are only cleared on a match.
    if (!persisted.dirty) persisted.dirty_started_at = now;
    persisted.dirty = true;
    persisted.last_dirty_at = now;
    persisted.dirty_generation +%= 1;
    if (persisted.notify_pending) return;

    persisted.notify_pending = true;
    self.queueMessage(.{ .persisted_scrollback_dirty = .{} }, .locked);
}

pub fn schedulePersistedScrollbackLifecycleFlush(self: *Termio) bool {
    const now = timestampNow();

    self.renderer_state.mutex.lockUncancelable(global.io());
    const should_schedule = should_schedule: {
        const persisted = if (self.persisted) |*value| value else break :should_schedule false;
        if (!persisted.dirty) break :should_schedule false;

        requestPersistedScrollbackLifecycleFlushLocked(persisted, now);
        persisted.notify_pending = true;
        break :should_schedule true;
    };
    self.renderer_state.mutex.unlock(global.io());

    if (!should_schedule) return false;
    self.queueMessage(.{ .persisted_scrollback_dirty = .{ .immediate = true } }, .unlocked);
    return true;
}

fn markPersistedScrollbackInvalidatedLocked(self: *Termio) void {
    const persisted = if (self.persisted) |*value| value else return;
    persisted.history_invalidated = true;
}

pub fn persistedScrollbackTimerDecision(self: *Termio) PersistedScheduleDecision {
    const now = timestampNow();

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const persisted = if (self.persisted) |*value| value else return .none;
    if (!persisted.dirty) {
        persisted.notify_pending = false;
        return .none;
    }

    const decision = persistedScrollbackScheduleDecision(
        persistedScrollbackGateState(persisted, now),
    );
    switch (decision) {
        .skip => persisted.notify_pending = false,
        else => {},
    }
    return decision;
}

pub fn persistedScrollbackFlushStarted(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (self.persisted) |*value| value.notify_pending = false;
}

pub fn persistedScrollbackFlushFailed(self: *Termio) u64 {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const persisted = if (self.persisted) |*value| value else return persisted_scrollback_retry_cap_ms;
    persisted.retry_count +|= 1;
    persisted.notify_pending = true;
    const delay = persistedScrollbackRetryDelayMs(persisted.retry_count - 1);
    log.warn(
        "persisted scrollback flush retry scheduled retry={} delay_ms={}",
        .{ persisted.retry_count, delay },
    );
    return delay;
}

/// Return the delay needed to revisit a successful capture that left the
/// session dirty. A READY-only capture can be successful while complete
/// primary history pages remain below the batching threshold; keep the timer
/// armed until the max-staleness guard makes the next attempt a flush.
pub fn persistedScrollbackRescheduleDelayMs(self: *Termio) ?u64 {
    const now = timestampNow();

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const persisted = if (self.persisted) |*value| value else return null;
    if (!persisted.dirty) return null;

    const state = persistedScrollbackGateState(persisted, now);
    return persistedScrollbackRescheduleDelay(state);
}

const PersistedCapture = struct {
    generation: u64,
    capture: persisted_scrollback.Capture,
    next_history_pages: usize,
    retained_history_pages: usize,
    history_size_bytes: usize,
    history_saturated: bool,
    oldest_history_page_serial: ?u64 = null,
    ready_written: bool,
    header_dims: ?PersistedHeaderDims = null,
    /// True when a required history rewrite was skipped for quit budget.
    skipped_required_history_rewrite: bool = false,
    /// True when READY was captured but complete primary history pages remain
    /// outside the published history file.
    history_pending: bool = false,

    fn deinit(self: *PersistedCapture, alloc: Allocator) void {
        self.capture.deinit(alloc);
        self.* = undefined;
    }
};

fn historyRewriteIsSaturated(retained_pages: usize, live_pages: usize) bool {
    // A replacement is saturated only when the byte cap dropped live pages;
    // retaining every live page must leave later appends eligible.
    return retained_pages < live_pages;
}

fn shouldAppendHistory(
    is_final_flush: bool,
    rewrite_history: bool,
    append_pending: bool,
    pending_pages: usize,
) bool {
    // Quit is the last opportunity to publish complete primary pages. The
    // normal row/time batch is an optimization for background captures, not a
    // correctness condition for the final checkpoint.
    return rewrite_history or append_pending or (is_final_flush and pending_pages > 0);
}

fn captureStreamContinuation(self: *Termio, alloc: Allocator) terminalpkg.snapshot.Continuation {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    self.terminal_stream.writeContinuation(&buf.writer) catch return .ground;
    const bytes = buf.written();
    if (bytes.len == 0) return .ground;
    const owned = alloc.dupe(u8, bytes) catch return .ground;
    return .{ .bytes = owned };
}

fn capturePersistedScrollback(
    self: *Termio,
    opts: PersistedScrollbackFlushOptions,
) !?PersistedCapture {
    // Serialize under the renderer lock using pagePreservingState (via
    // upstream page.encode / screen.encode). Never Screen.clone on the live
    // PageList. Disk I/O stays in flush after this returns and the lock is
    // released. Steady-state append only encodes new complete history pages.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const persisted = if (self.persisted) |*value| value else return null;
    if (!persisted.dirty) return null;

    if (!opts.is_final_flush) {
        const now = timestampNow();
        if (persistedScrollbackShouldSkipFlush(
            persistedScrollbackGateState(persisted, now),
        )) return null;
    }

    // Bake the restore divider into primary before history accounting. The
    // marker can complete a page, so counting first would publish a manifest
    // watermark that omits the newly created history page.
    ensureRestoredSessionMarkerForCapture(self, opts.is_final_flush);

    const primary = self.terminal.screens.get(.primary) orelse self.terminal.screens.active;
    const history_pages = persisted_scrollback.countHistoryPages(primary);
    const oldest_history_page_serial = primary.pages.oldestHistoryPageSerial();
    const last_pages = persisted.last_persisted_history_pages;
    const pending_pages = history_pages -| last_pages;
    const history_identity_changed = if (persisted.oldest_history_page_serial) |last_serial|
        oldest_history_page_serial != last_serial
    else
        false;

    const dirty_age_ms = instantAgeMs(timestampNow(), persisted.dirty_started_at) orelse 0;
    const append_pending =
        pending_pages >= @max(@as(usize, 1), persisted.row_batch.pages) or
        dirty_age_ms >= persisted.row_batch.ms;

    const rewrite_required =
        persisted.history_invalidated or
        history_pages < last_pages or
        history_identity_changed;

    var rewrite_history = rewrite_required;
    var skipped_required_history_rewrite = false;
    if (rewrite_required and shouldSkipFinalHistoryRewrite(
        opts.is_final_flush,
        persisted.history_invalidated,
        history_pages,
    )) {
        log.info(
            "persisted scrollback final flush skips large history rewrite pages={} cap={}",
            .{ history_pages, persisted_scrollback_final_flush_max_history_pages },
        );
        rewrite_history = false;
        skipped_required_history_rewrite = true;
    }

    const append_history = if (skipped_required_history_rewrite)
        false
    else
        shouldAppendHistory(opts.is_final_flush, rewrite_history, append_pending, pending_pages);

    const header_dims: PersistedHeaderDims = .{
        .cols = @intCast(primary.pages.cols),
        .rows = @intCast(primary.pages.rows),
    };
    const header_changed = if (persisted.last_header_dims) |last|
        last.cols != header_dims.cols or last.rows != header_dims.rows
    else
        true;

    // Fail closed for layout: when a required rewrite was budget-skipped and
    // dimensions changed, leave the prior self-consistent store intact.
    if (skipped_required_history_rewrite and header_changed) {
        log.info(
            "persisted scrollback final flush leaves prior snapshot intact reason=budget_skip_layout_change",
            .{},
        );
        return null;
    }

    // Always rewrite READY when flushing (small active-area encode).
    const cont = captureStreamContinuation(self, self.alloc);
    defer persisted_scrollback.freeContinuation(self.alloc, cont);

    const ready_bytes = try persisted_scrollback.encodeReady(
        self.alloc,
        &self.terminal,
        cont,
    );
    errdefer self.alloc.free(ready_bytes);

    // Consume continuation ownership into encodeReady (it does not free).
    // encodeReady only borrows continuation; free via defer above after encode.
    // Re-assign cont to ground so defer is safe if we moved bytes — encodeReady
    // does not take ownership of bytes; defer frees.

    var history_primary: persisted_scrollback.HistoryWrite = .none;
    var next_history_pages = last_pages;
    var retained_history_pages = persisted.retained_history_pages;
    var history_size_bytes = persisted.history_size_bytes;
    var history_saturated = persisted.history_saturated;

    if (rewrite_history) {
        const encoded = try persisted_scrollback.encodeHistoryPagesUpToLimit(
            self.alloc,
            primary,
            persisted.limit,
        );
        history_primary = .{ .replace = encoded.bytes };
        next_history_pages = history_pages;
        retained_history_pages = encoded.pages;
        history_size_bytes = encoded.bytes.len;
        history_saturated = historyRewriteIsSaturated(encoded.pages, history_pages);
    } else if (append_history and pending_pages > 0 and !persisted.history_saturated) {
        const bytes = try persisted_scrollback.encodeHistoryPagesAppend(
            self.alloc,
            primary,
            pending_pages,
        );
        const append_fits = persisted.history_size_bytes <= persisted.limit and
            bytes.len <= persisted.limit - persisted.history_size_bytes;
        if (append_fits) {
            history_primary = .{ .append = bytes };
            next_history_pages = history_pages;
            retained_history_pages = history_pages;
            history_size_bytes = persisted.history_size_bytes + bytes.len;
        } else {
            self.alloc.free(bytes);
            const encoded = try persisted_scrollback.encodeHistoryPagesUpToLimit(
                self.alloc,
                primary,
                persisted.limit,
            );
            history_primary = .{ .replace = encoded.bytes };
            next_history_pages = history_pages;
            retained_history_pages = encoded.pages;
            history_size_bytes = encoded.bytes.len;
            history_saturated = historyRewriteIsSaturated(encoded.pages, history_pages);
        }
    } else if (persisted.history_saturated) {
        // Keep the live watermark moving while refusing new appends at the
        // byte cap. The manifest continues to describe the retained file.
        next_history_pages = history_pages;
    }

    const capture: persisted_scrollback.Capture = .{
        .manifest = .{
            .generation = persisted.dirty_generation,
            .cols = header_dims.cols,
            .rows = header_dims.rows,
            .history_pages_primary = @intCast(retained_history_pages),
            .timestamp = @as(i64, @intCast(std.Io.Timestamp.now(global.io(), .real).toSeconds())),
        },
        .ready = ready_bytes,
        .history_primary = history_primary,
    };

    return .{
        .generation = persisted.dirty_generation,
        .capture = capture,
        .next_history_pages = next_history_pages,
        .retained_history_pages = retained_history_pages,
        .history_size_bytes = history_size_bytes,
        .history_saturated = history_saturated,
        .oldest_history_page_serial = oldest_history_page_serial,
        .ready_written = true,
        .header_dims = header_dims,
        .skipped_required_history_rewrite = skipped_required_history_rewrite,
        .history_pending = history_pages > next_history_pages,
    };
}

fn applyPersistedPublishProgress(
    value: *PersistedState,
    capture: *const PersistedCapture,
    progress: persisted_scrollback.PublishProgress,
    publish_succeeded: bool,
) void {
    if (!publish_succeeded) {
        // History can be durable even when the later manifest rename fails.
        // Force the next capture to replace the file from the live terminal;
        // otherwise its stale page watermark would append the same records.
        value.history_invalidated = true;
        if (progress.history_primary_written) {
            value.history_size_bytes = @intCast(progress.history_primary_size_after);
            value.last_persisted_history_pages = capture.next_history_pages;
            value.retained_history_pages = capture.retained_history_pages;
            value.history_saturated = capture.history_saturated;
            value.oldest_history_page_serial = capture.oldest_history_page_serial;
        }
        return;
    }

    // Watermarks advance only on a fully successful multi-file publish. A
    // READY-only partial write must not update `last_header_dims` or page
    // counts, or REQ-SNAPSHOT-026's layout guard can be silenced.
    value.retry_count = 0;
    if (!progress.ready_written) return;

    value.last_persisted_history_pages = capture.next_history_pages;
    if (progress.history_primary_written) {
        value.history_size_bytes = @intCast(progress.history_primary_size_after);
    } else {
        value.history_size_bytes = capture.history_size_bytes;
    }
    value.history_saturated = capture.history_saturated;
    value.retained_history_pages = capture.retained_history_pages;
    if (!capture.skipped_required_history_rewrite) {
        value.oldest_history_page_serial = capture.oldest_history_page_serial;
    }
    value.ready_written = true;
    if (capture.header_dims) |dims| value.last_header_dims = dims;

    if (value.dirty_generation == capture.generation) {
        if (!capture.skipped_required_history_rewrite and !capture.history_pending) {
            value.history_invalidated = false;
            value.dirty = false;
            value.dirty_started_at = null;
            value.last_dirty_at = null;
        } else {
            if (capture.skipped_required_history_rewrite) {
                value.history_invalidated = true;
            }
            value.dirty = true;
        }
    }
}

const PersistedScrollbackFlushThread = struct {
    io: *Termio,
    opts: PersistedScrollbackFlushOptions = .{},
    result: PersistedScrollbackFlushResult = .skipped,
    err: ?anyerror = null,

    fn run(self: *PersistedScrollbackFlushThread) void {
        if (comptime builtin.target.os.tag == .macos) {
            internal_os.macos.pthread_setname_np(&"persist-writer".*);

            // Persistence writes are background work. Keep this off the IO
            // thread so PTY writes retain their normal scheduler priority.
            const class: internal_os.macos.QosClass = .utility;
            if (internal_os.macos.setQosClass(class)) {
                log.debug("persisted scrollback writer QoS class set class={}", .{class});
            } else |err| {
                log.warn("error setting persisted scrollback writer QoS class err={}", .{err});
            }
        }

        self.result = self.io.flushPersistedScrollbackOnCurrentThread(self.opts) catch |err| {
            self.err = err;
            return;
        };
    }
};

/// Persist the current terminal state to disk.
///
/// **Durability contract:** persistence is best-effort. The active screen
/// is rewritten atomically every `scrollback-persist-screen-interval-ms`
/// (default 5000ms) when there's pending dirty state. The scrollback log
/// is appended at row eviction. The most recent
/// `scrollback-persist-screen-interval-ms` of activity may be lost in a
/// crash. Final flushes on session close, focus loss, and SIGTERM
/// (phase-3) reduce the window in practice.
pub fn flushPersistedScrollback(
    self: *Termio,
    opts: PersistedScrollbackFlushOptions,
) !PersistedScrollbackFlushResult {
    if (comptime builtin.target.os.tag == .macos) {
        // Final flushes already run on the IO / persist_all path. Skip the
        // nested utility-thread hop so quit does not stack unbounded joins
        // (prepareForQuit wait + utility join + later io_thr join).
        if (opts.is_final_flush) {
            return try self.flushPersistedScrollbackOnCurrentThread(opts);
        }
        var ctx: PersistedScrollbackFlushThread = .{ .io = self, .opts = opts };
        const thread = try std.Thread.spawn(.{}, PersistedScrollbackFlushThread.run, .{&ctx});
        thread.join();
        if (ctx.err) |err| return err;
        return ctx.result;
    }

    return try self.flushPersistedScrollbackOnCurrentThread(opts);
}

fn flushPersistedScrollbackOnCurrentThread(
    self: *Termio,
    opts: PersistedScrollbackFlushOptions,
) !PersistedScrollbackFlushResult {
    self.renderer_state.mutex.lockUncancelable(global.io());
    if (self.persisted) |*persisted| {
        if (!persisted.dirty) {
            self.renderer_state.mutex.unlock(global.io());
            return .skipped;
        }
    } else {
        self.renderer_state.mutex.unlock(global.io());
        return .skipped;
    }
    self.renderer_state.mutex.unlock(global.io());

    var capture = (try self.capturePersistedScrollback(opts)) orelse return .skipped;
    defer capture.deinit(self.alloc);

    var progress: persisted_scrollback.PublishProgress = .{};
    errdefer {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        if (self.persisted) |*value| {
            applyPersistedPublishProgress(value, &capture, progress, false);
        }
    }
    {
        const persisted = if (self.persisted) |*value| value else return .skipped;
        persisted.publish_mutex.lockUncancelable(global.io());
        defer persisted.publish_mutex.unlock(global.io());

        try persisted_scrollback.publishWithProgress(persisted.session_dir, capture.capture, &progress);
    }

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    if (self.persisted) |*value| {
        applyPersistedPublishProgress(value, &capture, progress, true);
        log.info(
            "persisted scrollback published dir={s} ready={} history_primary={} history_pages={} final={}",
            .{
                value.session_dir,
                progress.ready_written,
                progress.history_primary_written,
                value.last_persisted_history_pages,
                opts.is_final_flush,
            },
        );
    }
    return .published;
}

/// Sends a DSR response for the current color scheme to the pty.
pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.config.conditional_state.theme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

test "restored session marker uses dim text" {
    const testing = std.testing;

    const marker = try restoredSessionMarker(testing.allocator, 48, 0);
    defer testing.allocator.free(marker);

    // Product intent: dim (SGR 2), not reverse-video. Zone is local (or UTC
    // fallback), so match structure rather than a fixed UTC string.
    try testing.expect(std.mem.startsWith(u8, marker, "\r\n\x1b[0m\x1b[2m[Restored "));
    try testing.expect(std.mem.endsWith(u8, marker, "]\x1b[0m\r\n"));
}

test "restored session label prefers local timezone" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // Fixed epoch known in every zone (not epoch 0 — local may be prior day).
    const ts: i64 = 1_700_000_000; // 2023-11-14 22:13:20 UTC
    const label = try restoredSessionLabel(alloc, ts);
    defer alloc.free(label);

    try testing.expect(std.mem.startsWith(u8, label, "[Restored "));
    try testing.expect(std.mem.endsWith(u8, label, "]"));

    if (restoredCivilTimeLocal(ts)) |local| {
        // Local path: zone is not the UTC fallback token alone if tm_zone set.
        try testing.expect(local.zone.len > 0);
        try testing.expect(std.mem.indexOf(u8, label, local.zone) != null);
        // Must not hard-code UTC when local conversion succeeded with a
        // different zone name (UTC hosts still legitimately show "UTC").
        const utc = restoredCivilTimeUtc(ts);
        if (!std.mem.eql(u8, local.zone, "UTC") or
            local.hour != utc.hour or
            local.day != utc.day)
        {
            try testing.expect(std.mem.indexOf(u8, label, " UTC]") == null);
        }
    } else {
        // No libc: pure UTC fallback.
        try testing.expect(std.mem.endsWith(u8, label, " UTC]"));
    }
}

test "restored session marker restyles reverse video to dim" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 48,
        .rows = 8,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    // Inverse-styled banner should be restyled to dim in place.
    stream.nextSlice("\r\n\x1b[0m\x1b[1m\x1b[7m [Restored Jan 1, 1970 at 00:00:00 UTC] \x1b[0m\r\n");

    try testing.expect(markerPresentOnScreen(alloc, &term));
    try testing.expect(!markerPresentWithDimStyle(&term));

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));
    try testing.expect(markerPresentWithDimStyle(&term));

    // Still only one Restored label (in-place restyle, not stacked).
    const body = try term.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(body);
    var count: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, body, search, "[Restored ")) |idx| {
        count += 1;
        search = idx + 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "restored session marker is re-added when the old marker is history-only" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 48,
        .rows = 8,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("\r\n\x1b[0m\x1b[2m[Restored Jan 1, 1970 at 00:00:00 UTC]\x1b[0m\r\n");
    for (0..12) |i| {
        var line: [32]u8 = undefined;
        const contents = try std.fmt.bufPrint(&line, "history-line-{d}\r\n", .{i});
        stream.nextSlice(contents);
    }

    try testing.expect(markerPresentOnScreen(alloc, &term));
    try testing.expectEqual(@as(?u16, null), findRestoredLabelActiveY(&term));
    try testing.expect(appendRestoredSessionMarkerWithPolicy(alloc, &term, 0, true));

    const active = try term.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(active);
    try testing.expect(std.mem.indexOf(u8, active, "[Restored ") != null);
}

test "restored session marker restyles UTC label to local timezone" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    // Skip when local conversion is unavailable (UTC fallback is correct then).
    const ts: i64 = 1_700_000_000;
    const local = restoredCivilTimeLocal(ts) orelse return;
    if (std.mem.eql(u8, local.zone, "UTC")) return;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 64,
        .rows = 8,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    // Dim banner already painted with UTC (prior bake/inject).
    stream.nextSlice("\r\n\x1b[0m\x1b[2m[Restored Nov 14, 2023 at 22:13:20 UTC]\x1b[0m\r\n");

    try testing.expect(markerPresentWithDimStyle(&term));
    try testing.expect(appendRestoredSessionMarker(alloc, &term, ts));

    const want = try restoredSessionLabel(alloc, ts);
    defer alloc.free(want);
    try testing.expect(std.mem.indexOf(u8, want, local.zone) != null);

    const body = try term.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, want) != null);
    try testing.expect(std.mem.indexOf(u8, body, " UTC]") == null);

    var count: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, body, search, "[Restored ")) |idx| {
        count += 1;
        search = idx + 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "restored session marker cells carry dim style" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 48,
        .rows = 8,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    // Simulate post-color-grid shell content (spaces + prompt).
    stream.nextSlice("hello\r\n$ \r\n");

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));

    // Banner is on the row above the cursor after trailing \r\n.
    const y: u16 = if (term.screens.active.cursor.y > 0)
        term.screens.active.cursor.y - 1
    else
        0;
    try testing.expect(markerRowHasDimText(&term, y));
}

test "restored session marker parks after non-padding content not space fill" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    // READY-like: real content near the top, then space-filled rows, cursor
    // left on the bottom (as GHOSTSNP often restores).
    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 40,
        .rows = 12,
        .max_scrollback_bytes = 64 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("color-grid-row\r\n");
    stream.nextSlice("direnv: unloading\r\n");
    stream.nextSlice("# allen @ host in ~ [22:15:58]\r\n");
    stream.nextSlice("$ \r\n");

    // Fill remaining active area with spaces (READY-style padding).
    var pad_y: u16 = term.screens.active.cursor.y;
    while (pad_y < term.rows) : (pad_y += 1) {
        stream.nextSlice("                                        \r\n");
        if (term.screens.active.cursor.y >= term.rows - 1) break;
    }
    // Park cursor at bottom like a mid-grid GHOSTSNP restore.
    term.setCursorPos(term.rows, 3);

    const last = lastActiveJunctionRow(&term);
    try testing.expect(last != null);
    // Junction is the prompt row (or "$ " row), not the bottom pad.
    try testing.expect(last.? < term.rows - 2);

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));

    // Banner must sit immediately after last junction content — not bottom.
    const banner_y: u16 = if (term.screens.active.cursor.y > 0)
        term.screens.active.cursor.y - 1
    else
        0;
    try testing.expect(markerRowHasDimText(&term, banner_y));
    try testing.expect(banner_y == last.? + 1 or banner_y == last.? + 2);
    try testing.expect(banner_y < term.rows - 1);

    const contents = try term.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(contents);
    // Order: last real content appears before the Restored label.
    const prompt_idx = std.mem.indexOf(u8, contents, "22:15:58") orelse return error.TestUnexpectedResult;
    const restored_idx = std.mem.indexOf(u8, contents, "[Restored ") orelse return error.TestUnexpectedResult;
    try testing.expect(prompt_idx < restored_idx);
}

test "restored session marker survives column reflow size storm" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 48,
        .rows = 10,
        .max_scrollback_bytes = 256 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("restored-line-alpha\r\nrestored-line-beta\r\n$ \r\n");

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));
    try testing.expect(markerPresentOnScreen(alloc, &term));

    // Multi-step size storm similar to window restore coalesce path.
    const sizes = [_]struct { cols: u16, rows: u16 }{
        .{ .cols = 32, .rows = 8 },
        .{ .cols = 64, .rows = 16 },
        .{ .cols = 48, .rows = 12 },
        .{ .cols = 80, .rows = 20 },
    };
    for (sizes) |sz| {
        try term.resize(alloc, .{
            .cols = sz.cols,
            .rows = sz.rows,
            .cell_size_px = .{ .width = 16, .height = 32 },
        });
        // Consult: reflow should preserve dim text rows.
        try testing.expect(markerPresentOnScreen(alloc, &term));
    }

    // Re-find dim style on some active row after final size.
    var found_dim = false;
    var y: u16 = 0;
    while (y < term.rows) : (y += 1) {
        if (markerRowHasDimText(&term, y)) {
            found_dim = true;
            break;
        }
    }
    try testing.expect(found_dim);

    // Shell-like append after storm must leave the divider.
    stream.nextSlice("Last login: test\r\ndirenv: unloading\r\n# new prompt\r\n$ ");
    try testing.expect(markerPresentOnScreen(alloc, &term));
    const after = try term.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "[Restored ") != null);
    try testing.expect(std.mem.indexOf(u8, after, "restored-line-alpha") != null);
    try testing.expect(std.mem.indexOf(u8, after, "new prompt") != null);
}

test "restored session marker lands after multi-page history" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    // Small grid so a modest line count produces complete history pages.
    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 20,
        .rows = 4,
        .max_scrollback_bytes = 256 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();

    var line_buf: [48]u8 = undefined;
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        const line = try std.fmt.bufPrint(&line_buf, "LINE {d}\r\n", .{i});
        stream.nextSlice(line);
    }

    // Simulate a mid-alt capture then return to primary before banner apply.
    _ = try term.switchScreen(.alternate);
    stream.nextSlice("alt-only\r\n");
    // Leave alternate active — appendRestoredSessionMarker must force primary.
    term.status_display = .status_line;

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));

    try testing.expectEqual(.primary, term.screens.active_key);
    try testing.expectEqual(terminalpkg.StatusDisplay.main, term.status_display);

    const primary = term.screens.get(.primary) orelse term.screens.active;
    const contents = try primary.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(contents);
    try testing.expect(std.mem.indexOf(u8, contents, "[Restored ") != null);
    try testing.expect(std.mem.indexOf(u8, contents, "LINE 0") != null);

    // Banner must not be stuck on the alternate screen.
    if (term.screens.get(.alternate)) |alt| {
        const alt_contents = try alt.dumpStringAlloc(alloc, .{ .screen = .{} });
        defer alloc.free(alt_contents);
        try testing.expect(std.mem.indexOf(u8, alt_contents, "[Restored ") == null);
    }

    // Shell-like output after the banner must not erase it (CUP/overwrite class).
    stream.nextSlice("Last login: test\r\ndirenv: unloading\r\n");
    const after_shell = try primary.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(after_shell);
    try testing.expect(std.mem.indexOf(u8, after_shell, "[Restored ") != null);
    try testing.expect(std.mem.indexOf(u8, after_shell, "Last login: test") != null);

    // Idempotent: second apply must not stack another banner.
    try testing.expect(appendRestoredSessionMarker(alloc, &term, 0));
    const once = try primary.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(once);
    var count: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, once, search, "[Restored ")) |idx| {
        count += 1;
        search = idx + 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "capture marker preserves active alternate in READY" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 40,
        .rows = 8,
        .max_scrollback_bytes = 256 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("primary-before\r\n");

    _ = try term.switchScreen(.alternate);
    stream.nextSlice("alternate-frame\r\n");

    const saved_modes = term.modes;
    const saved_status_display = term.status_display;
    const saved_scrolling_region = term.scrolling_region;
    const saved_previous_char = term.previous_char;

    try testing.expect(appendRestoredSessionMarkerForCapture(alloc, &term, 0));
    try testing.expectEqual(terminalpkg.ScreenSet.Key.alternate, term.screens.active_key);
    try testing.expectEqual(saved_modes, term.modes);
    try testing.expectEqual(saved_status_display, term.status_display);
    try testing.expectEqual(saved_scrolling_region, term.scrolling_region);
    try testing.expectEqual(saved_previous_char, term.previous_char);

    const primary = term.screens.get(.primary).?;
    const primary_contents = try primary.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(primary_contents);
    try testing.expect(std.mem.indexOf(u8, primary_contents, "[Restored ") != null);

    const alternate = term.screens.get(.alternate).?;
    const alternate_contents = try alternate.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(alternate_contents);
    try testing.expect(std.mem.indexOf(u8, alternate_contents, "alternate-frame") != null);

    const ready = try persisted_scrollback.encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);

    var reader: std.Io.Reader = .fixed(ready);
    var decoder: terminalpkg.snapshot.Decoder = .init(&reader);
    var decoded = try decoder.ready(alloc, io_, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer decoded.deinit(alloc);

    if (decoded.terminal) |*restored| {
        const restored_alternate = restored.screens.get(.alternate) orelse
            return error.TestUnexpectedResult;
        const restored_contents = try restored_alternate.dumpStringAlloc(
            alloc,
            .{ .screen = .{} },
        );
        defer alloc.free(restored_contents);
        try testing.expect(std.mem.indexOf(u8, restored_contents, "alternate-frame") != null);
    } else {
        return error.TestUnexpectedResult;
    }
}

test "restored session marker survives GHOSTSNP encode restore roundtrip" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var term = try terminalpkg.Terminal.init(io_, alloc, .{
        .cols = 40,
        .rows = 8,
        .max_scrollback_bytes = 256 * 1024,
    });
    defer term.deinit(alloc);

    var stream: terminalpkg.TerminalStream = .init(.{
        .allocator = alloc,
        .handler = .init(&term),
    });
    defer stream.deinit();
    stream.nextSlice("hello pre-quit\r\n");

    try testing.expect(appendRestoredSessionMarker(alloc, &term, 1_700_000_000));

    // Marker must live on the active-area suffix that READY encodes — not only
    // in complete history pages (those are a separate file).
    const active_before = try term.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    defer alloc.free(active_before);
    try testing.expect(std.mem.indexOf(u8, active_before, "[Restored ") != null);

    const ready = try persisted_scrollback.encodeReady(alloc, &term, .ground);
    defer alloc.free(ready);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const session_rel = "ghostty/session/marker-roundtrip";
    try tmp.dir.createDirPath(io_, session_rel);
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);
    const session_path = try std.fs.path.join(alloc, &.{ tmp_base, session_rel });
    defer alloc.free(session_path);

    const ready_owned = try alloc.dupe(u8, ready);
    _ = try persisted_scrollback.publish(session_path, .{
        .manifest = .{
            .generation = 1,
            .cols = 40,
            .rows = 8,
            .history_pages_primary = 0,
            .timestamp = 1_700_000_000,
        },
        .ready = ready_owned,
    });
    alloc.free(ready_owned);

    var loaded = try persisted_scrollback.load(alloc, session_path, .{ .history = 1024 * 1024 });
    defer loaded.deinit(alloc);

    var restored = try persisted_scrollback.restore(alloc, io_, &loaded, .{
        .max_continuation_bytes = 1024 * 1024,
    });
    defer restored.deinit(alloc);

    var restored_term = restored.toOwnedTerminal();
    defer restored_term.deinit(alloc);

    // Banner must be present from READY alone (no second inject).
    try testing.expect(markerPresentOnScreen(alloc, &restored_term));
    const body = try restored_term.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "hello pre-quit") != null);
    try testing.expect(std.mem.indexOf(u8, body, "[Restored ") != null);
}

test "persisted scrollback schedule waits for trailing debounce" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision{ .reschedule = 300 },
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 100,
            .idle_ms = 100,
        }),
    );
}

test "persisted scrollback schedule skips first write before lazy threshold" {
    const testing = std.testing;
    const state: PersistedScheduleState = .{
        .dirty = true,
        .ready_written = false,
        .first_write_age_ms = 100,
        .dirty_age_ms = 100,
        .idle_ms = 100,
    };

    try testing.expectEqual(
        PersistedScheduleDecision.skip,
        persistedScrollbackScheduleDecision(state),
    );
    try testing.expectEqual(@as(?u64, 9_900), persistedScrollbackRescheduleDelay(state));
}

test "persisted scrollback schedule debounces first write after lazy threshold" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision{ .reschedule = 300 },
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .ready_written = false,
            .first_write_age_ms = 10_000,
            .dirty_age_ms = 100,
            .idle_ms = 100,
        }),
    );
}

test "persisted scrollback schedule flushes at max staleness" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 5_000,
            .idle_ms = 50,
        }),
    );
}

test "termination state records a request before worker handling" {
    const testing = std.testing;
    var state: TerminationState = .{};

    try testing.expect(!state.requested());
    _ = state.begin();
    try testing.expect(state.requested());
}

test "final history rewrite cap never skips invalidated history" {
    const testing = std.testing;

    try testing.expect(shouldSkipFinalHistoryRewrite(
        true,
        false,
        persisted_scrollback_final_flush_max_history_pages + 1,
    ));
    try testing.expect(!shouldSkipFinalHistoryRewrite(
        true,
        true,
        persisted_scrollback_final_flush_max_history_pages + 1,
    ));
    try testing.expect(!shouldSkipFinalHistoryRewrite(true, false, 1));
}

test "persisted scrollback schedule uses configured screen interval" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision{ .reschedule = 100 },
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 4_900,
            .idle_ms = 50,
            .screen_interval_ms = 5_000,
        }),
    );
    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 5_000,
            .idle_ms = 50,
            .screen_interval_ms = 5_000,
        }),
    );
}

test "persisted scrollback schedule skips idle dirty state" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision.skip,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 1_999,
            .idle_ms = 2_001,
        }),
    );
}

test "persisted scrollback idle skip keeps a max-staleness retry armed" {
    const testing = std.testing;
    const skipped: PersistedScheduleState = .{
        .dirty = true,
        .ready_written = true,
        .dirty_age_ms = 1_999,
        .idle_ms = 2_001,
    };

    try testing.expectEqual(PersistedScheduleDecision.skip, persistedScrollbackScheduleDecision(skipped));
    try testing.expectEqual(@as(?u64, 3_001), persistedScrollbackRescheduleDelay(skipped));
    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .ready_written = true,
            .dirty_age_ms = 5_000,
            .idle_ms = 5_002,
        }),
    );
}

test "persisted scrollback schedule flushes stale state even when idle" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 5_000,
            .idle_ms = 2_001,
        }),
    );
}

test "persisted scrollback schedule flushes after quiet debounce" {
    const testing = std.testing;

    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = true,
            .dirty_age_ms = 500,
            .idle_ms = 400,
        }),
    );
}

test "persisted scrollback disabled mode skips persisted state init" {
    const testing = std.testing;

    var config = try configpkg.Config.default(testing.allocator);
    defer config.deinit();
    config.@"scrollback-persist-mode" = .disabled;

    try testing.expectEqual(
        @as(?PersistedState, null),
        try PersistedState.init(testing.allocator, &config, "session-id", null),
    );
}

test "persisted scrollback invalid load marks stale primary history for replacement" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io_ = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_base = try tmp.dir.realPathFileAlloc(io_, ".", alloc);
    defer alloc.free(tmp_base);

    const session_rel = "ghostty/session/session-id";
    try tmp.dir.createDirPath(io_, session_rel);
    try tmp.dir.writeFile(io_, .{
        .sub_path = "ghostty/session/session-id/history.primary",
        .data = "stale history",
    });

    const previous = std.c.getenv("XDG_STATE_HOME");
    const previous_copy = if (previous) |value|
        try alloc.dupeZ(u8, std.mem.span(value))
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

    var config = try configpkg.Config.default(alloc);
    defer config.deinit();

    var loaded = persisted_scrollback.Loaded{
        .manifest = .{
            .cols = 80,
            .rows = 24,
            .history_pages_primary = 0,
        },
        .ready_bytes = try alloc.dupe(u8, "not a READY snapshot"),
        .history_primary = try alloc.dupe(u8, "stale history"),
    };
    defer loaded.deinit(alloc);

    var restored = tryRestoreTerminal(alloc, &loaded);
    defer if (restored) |*value| value.deinit(alloc);
    try testing.expect(restored == null);

    const restored_loaded = loadedForPersistedState(
        &loaded,
        if (restored) |*value| value else null,
    );
    try testing.expectEqual(
        @as(?*const persisted_scrollback.Loaded, null),
        restored_loaded,
    );

    var persisted = (try PersistedState.init(
        alloc,
        &config,
        "session-id",
        restored_loaded,
    )).?;
    defer persisted.deinit(alloc);

    try testing.expect(persisted.history_invalidated);
    try testing.expectEqual(@as(usize, "stale history".len), persisted.history_size_bytes);
}

test "persisted scrollback publish failure invalidates history watermark" {
    const testing = std.testing;
    const now = std.Io.Timestamp.now(global.io(), .awake);
    var persisted: PersistedState = .{
        .session_dir = undefined,
        .session_id = null,
        .limit = 1024,
        .dirty = true,
        .dirty_started_at = now,
        .last_dirty_at = now,
        .history_size_bytes = 40,
    };
    var capture: PersistedCapture = .{
        .generation = 1,
        .capture = .{ .manifest = .{ .history_pages_primary = 3 } },
        .next_history_pages = 3,
        .retained_history_pages = 3,
        .history_size_bytes = 40,
        .history_saturated = false,
        .ready_written = true,
    };
    defer capture.deinit(testing.allocator);

    applyPersistedPublishProgress(
        &persisted,
        &capture,
        .{
            .history_primary_written = true,
            .history_primary_size_after = 80,
        },
        false,
    );

    try testing.expect(persisted.history_invalidated);
    try testing.expectEqual(@as(usize, 80), persisted.history_size_bytes);
    try testing.expectEqual(@as(usize, 3), persisted.last_persisted_history_pages);
    try testing.expectEqual(@as(usize, 3), persisted.retained_history_pages);
}

test "persisted scrollback saturation retains manifest page count" {
    const testing = std.testing;
    const now = std.Io.Timestamp.now(global.io(), .awake);
    var persisted: PersistedState = .{
        .session_dir = undefined,
        .session_id = null,
        .limit = 1024,
        .last_persisted_history_pages = 10,
        .retained_history_pages = 2,
        .history_size_bytes = 1024,
        .history_saturated = true,
        .dirty = true,
        .dirty_started_at = now,
        .last_dirty_at = now,
    };
    var capture: PersistedCapture = .{
        .generation = 1,
        .capture = .{ .manifest = .{ .history_pages_primary = 2 } },
        .next_history_pages = 10,
        .retained_history_pages = 2,
        .history_size_bytes = 1024,
        .history_saturated = true,
        .ready_written = true,
    };
    defer capture.deinit(testing.allocator);

    applyPersistedPublishProgress(
        &persisted,
        &capture,
        .{ .ready_written = true },
        true,
    );

    try testing.expectEqual(@as(usize, 10), persisted.last_persisted_history_pages);
    try testing.expectEqual(@as(usize, 2), persisted.retained_history_pages);
}

test "persisted scrollback overflow rewrite stays appendable when all pages fit" {
    const testing = std.testing;

    // An append can fail against the current file size even when replacing
    // the file with all live pages fits under the cap.
    try testing.expect(!historyRewriteIsSaturated(5, 5));
    try testing.expect(historyRewriteIsSaturated(4, 5));
}

test "persisted scrollback final capture includes pending history below batch" {
    const testing = std.testing;

    try testing.expect(shouldAppendHistory(true, false, false, 1));
    try testing.expect(shouldAppendHistory(true, false, false, 33));
    try testing.expect(!shouldAppendHistory(false, false, false, 1));
    try testing.expect(shouldAppendHistory(false, true, false, 0));
}

test "persisted scrollback keeps dirty state while history publish is pending" {
    const testing = std.testing;
    const now = std.Io.Timestamp.now(global.io(), .awake);
    var persisted: PersistedState = .{
        .session_dir = undefined,
        .session_id = null,
        .limit = 1024,
        .dirty = true,
        .dirty_generation = 1,
        .dirty_started_at = now,
        .last_dirty_at = now,
    };
    var capture: PersistedCapture = .{
        .generation = 1,
        .capture = .{ .manifest = .{ .history_pages_primary = 0 } },
        .next_history_pages = 0,
        .retained_history_pages = 0,
        .history_size_bytes = 0,
        .history_saturated = false,
        .ready_written = true,
        .history_pending = true,
    };
    defer capture.deinit(testing.allocator);

    applyPersistedPublishProgress(&persisted, &capture, .{ .ready_written = true }, true);

    try testing.expect(persisted.dirty);
    try testing.expect(!persisted.history_invalidated);

    capture.history_pending = false;
    capture.next_history_pages = 1;
    applyPersistedPublishProgress(&persisted, &capture, .{ .ready_written = true }, true);

    try testing.expect(!persisted.dirty);
}

test "persisted scrollback lifecycle request flushes dirty state immediately" {
    const testing = std.testing;

    const now = std.Io.Timestamp.now(global.io(), .awake);
    var persisted: PersistedState = .{
        .session_dir = undefined,
        .session_id = null,
        .limit = 1024,
        .dirty = true,
        .dirty_started_at = now,
        .last_dirty_at = now,
    };

    requestPersistedScrollbackLifecycleFlushLocked(&persisted, now);

    try testing.expectEqual(
        PersistedScheduleDecision.flush,
        persistedScrollbackScheduleDecision(.{
            .dirty = persisted.dirty,
            .dirty_age_ms = @intCast(sinceSafeNs(now, persisted.dirty_started_at.?) / std.time.ns_per_ms),
            .idle_ms = @intCast(sinceSafeNs(now, persisted.last_dirty_at.?) / std.time.ns_per_ms),
        }),
    );
}

test "persisted_scrollback gate clamps out of order instants" {
    const testing = std.testing;

    const captured = std.Io.Timestamp.now(global.io(), .awake);
    const now = timestampSubtractNs(captured, std.time.ns_per_ms);
    const persisted: PersistedState = .{
        .session_dir = undefined,
        .session_id = null,
        .limit = 1024,
        .dirty = true,
        .created_at = captured,
        .dirty_started_at = captured,
        .last_dirty_at = captured,
    };

    const state = persistedScrollbackGateState(&persisted, now);

    try testing.expectEqual(@as(u64, 0), state.dirty_age_ms);
    try testing.expectEqual(@as(u64, 0), state.idle_ms);
    try testing.expectEqual(@as(?u64, 0), state.first_write_age_ms);
}

test "persisted scrollback retry delay backs off and caps" {
    const testing = std.testing;

    try testing.expectEqual(@as(u64, 250), persistedScrollbackRetryDelayMs(0));
    try testing.expectEqual(@as(u64, 500), persistedScrollbackRetryDelayMs(1));
    try testing.expectEqual(@as(u64, 1_000), persistedScrollbackRetryDelayMs(2));
    try testing.expectEqual(@as(u64, 2_000), persistedScrollbackRetryDelayMs(3));
    try testing.expectEqual(@as(u64, 2_000), persistedScrollbackRetryDelayMs(8));
}
