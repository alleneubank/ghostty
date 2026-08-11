const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const host_command_policy = @import("flatpak_host_command.zig");

const log = std.log.scoped(.flatpak);

const StartupDescriptorOps = struct {
    fn duplicate(_: *@This(), fd: posix.fd_t) !posix.fd_t {
        while (true) {
            const result = posix.system.dup(fd);
            switch (posix.errno(result)) {
                .SUCCESS => return @intCast(result),
                .INTR => continue,
                .MFILE => return error.ProcessFdQuotaExceeded,
                .NFILE => return error.SystemFdQuotaExceeded,
                .BADF => unreachable,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    fn close(_: *@This(), fd: posix.fd_t) void {
        _ = posix.system.close(fd);
    }
};

const StartupDescriptors = struct {
    stdin: posix.fd_t,
    stdout: posix.fd_t,
    stderr: posix.fd_t,
};

/// Returns true if we're running in a Flatpak environment.
pub fn isFlatpak() bool {
    // If we're not on Linux then we'll make this comptime false.
    if (comptime builtin.os.tag != .linux) return false;
    return if (std.Io.Dir.accessAbsolute(global.io(), "/.flatpak-info", .{}))
        true
    else |_|
        false;
}

/// A struct to help execute commands on the host via the
/// org.freedesktop.Flatpak.Development DBus module. This uses GIO/GLib
/// under the hood.
///
/// This always spawns its own thread and maintains its own GLib event loop.
/// This makes it easy for the command to behave synchronously similar to
/// std.process.Child.
///
/// There are lots of chances for low-hanging improvements here (automatic
/// pipes, /dev/null, etc.) but this was purpose built for my needs so
/// it doesn't have all of those.
///
/// Requires GIO, GLib to be available and linked.
pub const FlatpakHostCommand = struct {
    const fd_t = posix.fd_t;
    const EnvMap = std.process.Environ.Map;
    const gio_c = @import("gio_c");
    const host_command_timeout_ms = 5_000;
    /// Flags for HostCommand method
    ///
    /// Ref: https://docs.flatpak.org/en/latest/libflatpak-api-reference.html#gdbus-method-org-freedesktop-Flatpak-Development.HostCommand
    const Flags = packed struct(c_uint) {
        /// Clear the environment
        clear_env: bool = false,
        /// Kill the sandbox when the caller disappears from the session bus
        watch_bus: bool = false,
        _reserved: std.meta.Int(.unsigned, @bitSizeOf(c_uint) - 2) = 0,
    };

    const Managed = struct {
        alloc: Allocator,
        refs: std.atomic.Value(usize) = .init(1),
        io_impl: std.Io.Threaded,
        arena: std.heap.ArenaAllocator,
        env: ?EnvMap = null,
        startup_descriptors_open: bool = true,
    };

    const PendingSignal = struct {
        sig: u8,
        process_group: bool,
    };

    /// Argv are the arguments to call on the host with argv[0] being
    /// the command to execute.
    argv: []const []const u8,

    /// The cwd for the new process. If this is not set then it will use
    /// the current cwd of the calling process.
    cwd: ?[:0]const u8 = null,

    /// Environment variables for the child process. If this is null, this
    /// does not send any environment variables.
    env: ?*const EnvMap = null,

    /// File descriptors to send to the child process. It is up to the
    /// caller to create the file descriptors and set them up.
    stdin: fd_t,
    stdout: fd_t,
    stderr: fd_t,

    /// Managed commands are heap-backed because the GLib worker can outlive
    /// surface teardown. One reference belongs to the Subprocess and one to
    /// the worker thread while it is running.
    managed: ?Managed = null,

    /// State of the process. This is updated by the dedicated thread it
    /// runs in and is protected by the given lock and condition variable.
    state: State = .{ .init = {} },
    state_mutex: std.Io.Mutex = .init,
    state_cv: std.Io.Condition = .init,
    pending_signal: ?PendingSignal = null,

    /// State the process is in. This can't be inspected directly, you
    /// must use getters on the struct to get access.
    const State = union(enum) {
        /// Initial state
        init: void,

        /// Error starting. The error message is only available via logs.
        /// (This isn't a fundamental limitation, just didn't need the
        /// error message yet)
        err: void,

        /// Process started with the given pid on the host.
        started: struct {
            pid: u32,
            subscription: gio_c.guint,
            loop: *gio_c.GMainLoop,
        },

        /// Process exited
        exited: struct {
            pid: u32,
            status: u8,
        },
    };

    pub const Completion = struct {
        callback: *const fn (ud: ?*anyopaque, l: *xev.Loop, c: *Completion, r: WaitError!u8) void = noopCallback,
        c_xev: xev.Completion = .{},
        userdata: ?*anyopaque = null,
        timer: ?xev.Timer = null,
        result: ?WaitError!u8 = null,
        command: ?*FlatpakHostCommand = null,
    };

    /// Errors that are possible from us.
    pub const Error = error{
        FlatpakMustBeStarted,
        FlatpakSpawnFail,
        FlatpakSetupFail,
        FlatpakRPCFail,
    };

    pub const WaitError = xev.Timer.RunError || Error;

    pub fn create(alloc: Allocator, value: FlatpakHostCommand) !*FlatpakHostCommand {
        var io_impl: std.Io.Threaded = .init(alloc, .{});
        errdefer io_impl.deinit();
        var descriptor_ops: StartupDescriptorOps = .{};
        const descriptors = try duplicateStartupDescriptorsWith(
            &descriptor_ops,
            .{
                .stdin = value.stdin,
                .stdout = value.stdout,
                .stderr = value.stderr,
            },
        );
        errdefer closeStartupDescriptorsWith(&descriptor_ops, descriptors);
        const command = try alloc.create(FlatpakHostCommand);
        errdefer alloc.destroy(command);
        command.* = value;
        command.stdin = descriptors.stdin;
        command.stdout = descriptors.stdout;
        command.stderr = descriptors.stderr;
        command.managed = .{
            .alloc = alloc,
            .io_impl = io_impl,
            .arena = .init(alloc),
        };
        errdefer command.managed.?.arena.deinit();

        // Surface teardown may release the Subprocess arena while the detached
        // D-Bus startup call is still pending. Managed commands therefore own
        // every borrowed startup input, not just the command struct itself.
        const owned_alloc = command.managed.?.arena.allocator();
        const argv = try owned_alloc.alloc([]const u8, value.argv.len);
        for (value.argv, argv) |arg, *owned| owned.* = try owned_alloc.dupe(u8, arg);
        command.argv = argv;
        command.cwd = if (value.cwd) |cwd| try owned_alloc.dupeZ(u8, cwd) else null;
        if (value.env) |env| {
            command.managed.?.env = try env.clone(owned_alloc);
            if (command.managed.?.env) |*owned_env| command.env = owned_env;
        }
        return command;
    }

    fn io(self: *FlatpakHostCommand) std.Io {
        if (self.managed) |*managed| return managed.io_impl.io();
        return global.io();
    }

    fn retain(self: *FlatpakHostCommand) void {
        if (self.managed) |*managed| {
            const previous = managed.refs.fetchAdd(1, .monotonic);
            std.debug.assert(previous > 0);
        }
    }

    pub fn release(self: *FlatpakHostCommand) void {
        const managed = if (self.managed) |*value| value else return;
        const alloc = managed.alloc;
        const previous = managed.refs.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous == 1) {
            self.closeStartupDescriptors();
            managed.io_impl.deinit();
            managed.arena.deinit();
            alloc.destroy(self);
        }
    }

    /// Close the descriptors copied for detached startup. GLib duplicates
    /// them into its FD list before `start` returns, so the command never
    /// needs to borrow the surface PTY after this point.
    fn closeStartupDescriptors(self: *FlatpakHostCommand) void {
        const managed = if (self.managed) |*value| value else return;
        if (!managed.startup_descriptors_open) return;
        managed.startup_descriptors_open = false;
        var descriptor_ops: StartupDescriptorOps = .{};
        closeStartupDescriptorsWith(&descriptor_ops, .{
            .stdin = self.stdin,
            .stdout = self.stdout,
            .stderr = self.stderr,
        });
    }

    /// Start the detached GLib worker without waiting for HostCommand. Managed
    /// command inputs and worker ownership remain valid after surface teardown.
    pub fn spawnAsync(self: *FlatpakHostCommand, alloc: Allocator) !void {
        self.retain();
        const thread = std.Thread.spawn(.{}, threadMain, .{ self, alloc }) catch |err| {
            self.release();
            return err;
        };
        thread.setName(global.io(), "flatpak-host-command") catch {};
        thread.detach();
    }

    /// Spawn the command. This will start the host command. On return,
    /// the pid will be available. This must only be called with the
    /// state in "init".
    ///
    /// Precondition: The self pointer MUST be stable.
    pub fn spawn(self: *FlatpakHostCommand, alloc: Allocator) !u32 {
        try self.spawnAsync(alloc);

        // Wait for the process to start or error.
        self.state_mutex.lockUncancelable(self.io());
        defer self.state_mutex.unlock(self.io());
        while (self.state == .init) self.state_cv.waitUncancelable(self.io(), &self.state_mutex);

        return switch (self.state) {
            .init => unreachable,
            .err => Error.FlatpakSpawnFail,
            .started => |v| v.pid,
            .exited => |v| v.pid,
        };
    }

    /// Wait for the process to end and return the exit status. This
    /// can only be called ONCE. Once this returns, the state is reset.
    pub fn wait(self: *FlatpakHostCommand) !u8 {
        self.state_mutex.lockUncancelable(self.io());
        defer self.state_mutex.unlock(self.io());

        while (true) {
            switch (self.state) {
                .init => return Error.FlatpakMustBeStarted,
                .err => return Error.FlatpakSpawnFail,
                .started => {},
                .exited => |v| {
                    self.state = .{ .init = {} };
                    self.state_cv.broadcast(self.io());
                    return v.status;
                },
            }

            self.state_cv.waitUncancelable(self.io(), &self.state_mutex);
        }
    }

    /// Wait for the process to end asynchronously via libxev. This
    /// can only be called ONCE.
    pub fn waitXev(
        self: *FlatpakHostCommand,
        loop: *xev.Loop,
        completion: *Completion,
        comptime Userdata: type,
        userdata: ?*Userdata,
        comptime cb: *const fn (
            ud: ?*Userdata,
            l: *xev.Loop,
            c: *Completion,
            r: WaitError!u8,
        ) void,
    ) void {
        completion.* = .{
            .callback = (struct {
                fn callback(
                    ud_: ?*anyopaque,
                    l_inner: *xev.Loop,
                    c_inner: *Completion,
                    r: WaitError!u8,
                ) void {
                    const ud = @as(?*Userdata, if (Userdata == void) null else @ptrCast(@alignCast(ud_)));
                    @call(.always_inline, cb, .{ ud, l_inner, c_inner, r });
                }
            }).callback,
            .userdata = userdata,
            .timer = xev.Timer.init() catch unreachable, // not great, but xev timer can't fail atm
            .command = self,
        };
        completion.timer.?.run(
            loop,
            &completion.c_xev,
            0,
            Completion,
            completion,
            waitXevPoll,
        );
    }

    /// Detach the IO-loop watcher before the loop and its userdata are
    /// destroyed. The GLib worker retains only command state and never stores
    /// pointers into the surface-owned IO thread.
    pub fn cancelWaitXev(completion: *Completion) void {
        completion.command = null;
        if (completion.timer) |*timer| timer.deinit();
        completion.timer = null;
    }

    fn waitXevPoll(
        completion_: ?*Completion,
        loop: *xev.Loop,
        _: *xev.Completion,
        timer_result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const completion = completion_ orelse return .disarm;
        _ = timer_result catch |err| {
            finishWaitXev(completion, loop, err);
            return .disarm;
        };
        const command = completion.command orelse return .disarm;

        var result: ?WaitError!u8 = null;
        command.state_mutex.lockUncancelable(command.io());
        switch (command.state) {
            .init => {},
            .err => result = Error.FlatpakSpawnFail,
            .started => {},
            .exited => |value| result = value.status,
        }
        command.state_mutex.unlock(command.io());

        if (result) |value| {
            finishWaitXev(completion, loop, value);
            return .disarm;
        }
        completion.timer.?.run(
            loop,
            &completion.c_xev,
            50,
            Completion,
            completion,
            waitXevPoll,
        );
        return .disarm;
    }

    fn finishWaitXev(
        completion: *Completion,
        loop: *xev.Loop,
        result: WaitError!u8,
    ) void {
        completion.command = null;
        if (completion.timer) |*timer| timer.deinit();
        completion.timer = null;
        completion.callback(completion.userdata, loop, completion, result);
    }

    /// Queue a signal without tying surface teardown to synchronous D-Bus.
    /// The detached request owns only scalar pid/signal data, so a stalled
    /// session bus cannot retain or dereference the terminal surface.
    pub fn signalAsync(self: *FlatpakHostCommand, sig: u8, pg: bool) !void {
        const pid: ?u32 = pid: {
            self.state_mutex.lockUncancelable(self.io());
            defer self.state_mutex.unlock(self.io());
            switch (self.state) {
                .init => {
                    self.pending_signal = .{ .sig = sig, .process_group = pg };
                    break :pid null;
                },
                .started => |v| break :pid v.pid,
                .err, .exited => break :pid null,
            }
        };
        const child_pid = pid orelse return;
        try queueSignalRequest(self, child_pid, sig, pg);
    }

    fn queueSignalRequest(
        self: *FlatpakHostCommand,
        pid: u32,
        sig: u8,
        pg: bool,
    ) !void {
        const alloc = if (self.managed) |managed| managed.alloc else global.alloc();
        const request = try alloc.create(SignalRequest);
        request.* = .{
            .alloc = alloc,
            .pid = pid,
            .sig = sig,
            .process_group = pg,
        };
        const thread = std.Thread.spawn(.{}, SignalRequest.run, .{request}) catch |err| {
            alloc.destroy(request);
            return err;
        };
        thread.setName(global.io(), "flatpak-signal") catch {};
        thread.detach();
    }

    const SignalRequest = struct {
        const timeout_ms = 1_000;

        alloc: Allocator,
        pid: u32,
        sig: u8,
        process_group: bool,

        fn run(self: *SignalRequest) void {
            defer self.alloc.destroy(self);

            var g_err: ?*gio_c.GError = null;
            defer if (g_err) |ptr| gio_c.g_error_free(ptr);
            const bus = gio_c.g_bus_get_sync(gio_c.G_BUS_TYPE_SESSION, null, &g_err) orelse {
                log.warn("signal error getting bus: {s}", .{g_err.?.*.message});
                return;
            };
            defer gio_c.g_object_unref(bus);

            const reply = gio_c.g_dbus_connection_call_sync(
                bus,
                "org.freedesktop.Flatpak",
                "/org/freedesktop/Flatpak/Development",
                "org.freedesktop.Flatpak.Development",
                "HostCommandSignal",
                gio_c.g_variant_new(
                    "(uub)",
                    self.pid,
                    self.sig,
                    @as(c_int, @intCast(@intFromBool(self.process_group))),
                ),
                gio_c.G_VARIANT_TYPE("()"),
                gio_c.G_DBUS_CALL_FLAGS_NONE,
                timeout_ms,
                null,
                &g_err,
            );
            if (g_err != null) {
                log.warn("signal send error: {s}", .{g_err.?.*.message});
                return;
            }
            if (reply) |value| gio_c.g_variant_unref(value);
        }
    };

    fn threadMain(self: *FlatpakHostCommand, alloc: Allocator) void {
        // The cwd accessibility probe is legacy stack-backed state and waits
        // for exit before returning. Only heap-managed commands carry a
        // worker reference that must be released after the detached thread
        // has stopped touching `self`.
        const release_at_exit = self.managed != null;
        defer if (release_at_exit) self.release();
        defer self.closeStartupDescriptors();
        // Create a new thread-local context so that all our sources go
        // to this context and we can run our loop correctly.
        const ctx = gio_c.g_main_context_new();
        defer gio_c.g_main_context_unref(ctx);
        gio_c.g_main_context_push_thread_default(ctx);
        defer gio_c.g_main_context_pop_thread_default(ctx);

        // Get our loop for the current thread
        const loop = gio_c.g_main_loop_new(ctx, 1).?;
        defer gio_c.g_main_loop_unref(loop);

        // Get our bus connection. This has to remain active until we exit
        // the thread otherwise our signals won't be called.
        var g_err: ?*gio_c.GError = null;
        defer if (g_err) |ptr| gio_c.g_error_free(ptr);
        const bus = gio_c.g_bus_get_sync(gio_c.G_BUS_TYPE_SESSION, null, &g_err) orelse {
            log.warn("spawn error getting bus: {s}", .{g_err.?.*.message});
            self.updateState(.{ .err = {} });
            return;
        };
        defer gio_c.g_object_unref(bus);

        // Spawn the command first. This will setup all our IO.
        self.start(alloc, bus, loop) catch |err| {
            log.warn("error starting host command: {}", .{err});
            self.updateState(.{ .err = {} });
            return;
        };

        // Run the event loop. It quits in the exit callback.
        gio_c.g_main_loop_run(loop);
    }

    /// Start the command. This will start the host command and set the
    /// pid field on success. This will not wait for completion.
    ///
    /// Once this is called, the self pointer MUST remain stable. This
    /// requirement is due to using GLib under the covers with callbacks.
    fn start(
        self: *FlatpakHostCommand,
        alloc: Allocator,
        bus: *gio_c.GDBusConnection,
        loop: *gio_c.GMainLoop,
    ) !void {
        var err: ?*gio_c.GError = null;
        defer if (err) |ptr| gio_c.g_error_free(ptr);
        var arena_allocator = std.heap.ArenaAllocator.init(alloc);
        defer arena_allocator.deinit();
        const arena = arena_allocator.allocator();

        // Our list of file descriptors that we need to send to the process.
        const fd_list = gio_c.g_unix_fd_list_new();
        defer gio_c.g_object_unref(fd_list);
        const stdin_index = gio_c.g_unix_fd_list_append(fd_list, self.stdin, &err);
        if (stdin_index < 0) {
            log.warn("error adding fd: {s}", .{err.?.*.message});
            return Error.FlatpakSetupFail;
        }
        const stdout_index = gio_c.g_unix_fd_list_append(fd_list, self.stdout, &err);
        if (stdout_index < 0) {
            log.warn("error adding fd: {s}", .{err.?.*.message});
            return Error.FlatpakSetupFail;
        }
        const stderr_index = gio_c.g_unix_fd_list_append(fd_list, self.stderr, &err);
        if (stderr_index < 0) {
            log.warn("error adding fd: {s}", .{err.?.*.message});
            return Error.FlatpakSetupFail;
        }

        // Build our arguments for the file descriptors.
        const fd_builder = gio_c.g_variant_builder_new(gio_c.G_VARIANT_TYPE("a{uh}"));
        defer gio_c.g_variant_builder_unref(fd_builder);
        gio_c.g_variant_builder_add(fd_builder, "{uh}", @as(c_int, 0), stdin_index);
        gio_c.g_variant_builder_add(fd_builder, "{uh}", @as(c_int, 1), stdout_index);
        gio_c.g_variant_builder_add(fd_builder, "{uh}", @as(c_int, 2), stderr_index);

        // Build our env vars
        const env_builder = gio_c.g_variant_builder_new(gio_c.G_VARIANT_TYPE("a{ss}"));
        defer gio_c.g_variant_builder_unref(env_builder);
        if (self.env) |env| {
            var it = env.iterator();
            while (it.next()) |pair| {
                const key = try arena.dupeZ(u8, pair.key_ptr.*);
                const value = try arena.dupeZ(u8, pair.value_ptr.*);
                gio_c.g_variant_builder_add(env_builder, "{ss}", key.ptr, value.ptr);
            }
        }

        // Build our args
        const args = try arena.alloc(?[*:0]u8, self.argv.len + 1);
        for (0.., self.argv) |i, arg| {
            const argZ = try arena.dupeZ(u8, arg);
            args[i] = argZ.ptr;
        }
        args[args.len - 1] = null;

        // Terminate session if Ghostty drops off the bus (e.g. due to crashes)
        const flags: Flags = .{ .watch_bus = true };

        // The params for our RPC call
        const cwd_arg = host_command_policy.cwdArg(self.cwd);
        const params = gio_c.g_variant_new(
            "(^ay^aay@a{uh}@a{ss}u)",
            @as(*const anyopaque, cwd_arg.ptr),
            args.ptr,
            gio_c.g_variant_builder_end(fd_builder),
            gio_c.g_variant_builder_end(env_builder),
            @as(c_uint, @bitCast(flags)),
        );
        _ = gio_c.g_variant_ref_sink(params); // take ownership
        defer gio_c.g_variant_unref(params);

        // Subscribe to exit notifications
        const subscription_id = gio_c.g_dbus_connection_signal_subscribe(
            bus,
            "org.freedesktop.Flatpak",
            "org.freedesktop.Flatpak.Development",
            "HostCommandExited",
            "/org/freedesktop/Flatpak/Development",
            null,
            0,
            onExit,
            self,
            null,
        );
        errdefer gio_c.g_dbus_connection_signal_unsubscribe(bus, subscription_id);

        // Go!
        const reply = reply: {
            const first = gio_c.g_dbus_connection_call_with_unix_fd_list_sync(
                bus,
                "org.freedesktop.Flatpak",
                "/org/freedesktop/Flatpak/Development",
                "org.freedesktop.Flatpak.Development",
                "HostCommand",
                params,
                gio_c.G_VARIANT_TYPE("(u)"),
                gio_c.G_DBUS_CALL_FLAGS_NONE,
                host_command_timeout_ms,
                fd_list,
                null,
                null,
                &err,
            );
            if (first) |value| break :reply value;

            const remote_error = gio_c.g_dbus_error_get_remote_error(err.?);
            defer if (remote_error) |name| gio_c.g_free(name);
            const retry_without_cwd = host_command_policy.shouldRetryWithoutCwd(
                self.cwd != null,
                if (remote_error) |name| std.mem.span(name) else null,
            );
            if (!retry_without_cwd) {
                log.warn("Flatpak.HostCommand failed: {s}", .{err.?.*.message});
                return Error.FlatpakRPCFail;
            }

            // Flatpak maps G_SPAWN_ERROR_CHDIR to the definitive remote
            // org.freedesktop.DBus.Error.Failed response. No process exists
            // after that reply, so retrying once cannot duplicate a shell.
            // Timeout and transport errors never reach this branch.
            log.warn(
                "Flatpak.HostCommand rejected cwd, retrying with host cwd: {s}",
                .{err.?.*.message},
            );

            const fallback_fd_builder = gio_c.g_variant_builder_new(
                gio_c.G_VARIANT_TYPE("a{uh}"),
            );
            defer gio_c.g_variant_builder_unref(fallback_fd_builder);
            gio_c.g_variant_builder_add(
                fallback_fd_builder,
                "{uh}",
                @as(c_int, 0),
                stdin_index,
            );
            gio_c.g_variant_builder_add(
                fallback_fd_builder,
                "{uh}",
                @as(c_int, 1),
                stdout_index,
            );
            gio_c.g_variant_builder_add(
                fallback_fd_builder,
                "{uh}",
                @as(c_int, 2),
                stderr_index,
            );

            const fallback_env_builder = gio_c.g_variant_builder_new(
                gio_c.G_VARIANT_TYPE("a{ss}"),
            );
            defer gio_c.g_variant_builder_unref(fallback_env_builder);
            if (self.env) |env| {
                var it = env.iterator();
                while (it.next()) |pair| {
                    const key = try arena.dupeZ(u8, pair.key_ptr.*);
                    const value = try arena.dupeZ(u8, pair.value_ptr.*);
                    gio_c.g_variant_builder_add(
                        fallback_env_builder,
                        "{ss}",
                        key.ptr,
                        value.ptr,
                    );
                }
            }

            const fallback_cwd = host_command_policy.cwdArg(null);
            const fallback_params = gio_c.g_variant_new(
                "(^ay^aay@a{uh}@a{ss}u)",
                @as(*const anyopaque, fallback_cwd.ptr),
                args.ptr,
                gio_c.g_variant_builder_end(fallback_fd_builder),
                gio_c.g_variant_builder_end(fallback_env_builder),
                @as(c_uint, @bitCast(flags)),
            );
            _ = gio_c.g_variant_ref_sink(fallback_params);
            defer gio_c.g_variant_unref(fallback_params);

            var fallback_err: ?*gio_c.GError = null;
            defer if (fallback_err) |ptr| gio_c.g_error_free(ptr);
            const fallback = gio_c.g_dbus_connection_call_with_unix_fd_list_sync(
                bus,
                "org.freedesktop.Flatpak",
                "/org/freedesktop/Flatpak/Development",
                "org.freedesktop.Flatpak.Development",
                "HostCommand",
                fallback_params,
                gio_c.G_VARIANT_TYPE("(u)"),
                gio_c.G_DBUS_CALL_FLAGS_NONE,
                host_command_timeout_ms,
                fd_list,
                null,
                null,
                &fallback_err,
            ) orelse {
                log.warn(
                    "Flatpak.HostCommand cwd fallback failed original={s} fallback={s}",
                    .{ err.?.*.message, fallback_err.?.*.message },
                );
                return Error.FlatpakRPCFail;
            };
            break :reply fallback;
        };
        defer gio_c.g_variant_unref(reply);

        var pid: u32 = 0;
        gio_c.g_variant_get(reply, "(u)", &pid);
        log.debug("HostCommand started pid={} subscription={}", .{
            pid,
            subscription_id,
        });

        self.updateStarted(.{
            .started = .{
                .pid = pid,
                .subscription = subscription_id,
                .loop = loop,
            },
        });
    }

    fn updateStarted(self: *FlatpakHostCommand, state: State) void {
        self.state_mutex.lockUncancelable(self.io());
        const pending = self.pending_signal;
        self.pending_signal = null;
        self.state = state;
        const pid = self.state.started.pid;
        self.state_cv.broadcast(self.io());
        self.state_mutex.unlock(self.io());

        if (pending) |signal| self.queueSignalRequest(
            pid,
            signal.sig,
            signal.process_group,
        ) catch |err| log.warn("error queuing pending Flatpak stop signal err={}", .{err});
    }

    /// Helper to update the state and notify waiters via the cv.
    fn updateState(self: *FlatpakHostCommand, state: State) void {
        self.state_mutex.lockUncancelable(self.io());
        defer self.state_mutex.unlock(self.io());
        defer self.state_cv.broadcast(self.io());
        self.state = state;
    }

    fn onExit(
        bus: ?*gio_c.GDBusConnection,
        _: [*c]const u8,
        _: [*c]const u8,
        _: [*c]const u8,
        _: [*c]const u8,
        params: ?*gio_c.GVariant,
        ud: ?*anyopaque,
    ) callconv(.c) void {
        const self = @as(*FlatpakHostCommand, @ptrCast(@alignCast(ud)));
        const state = state: {
            self.state_mutex.lockUncancelable(self.io());
            defer self.state_mutex.unlock(self.io());
            break :state self.state.started;
        };

        var pid: u32 = 0;
        var exit_status_raw: u32 = 0;
        gio_c.g_variant_get(params.?, "(uu)", &pid, &exit_status_raw);
        if (state.pid != pid) return;

        const exit_status = posix.W.EXITSTATUS(exit_status_raw);
        // Update our state
        self.updateState(.{
            .exited = .{
                .pid = pid,
                .status = exit_status,
            },
        });
        log.debug("HostCommand exited pid={} status={}", .{ pid, exit_status });

        // We're done now, so we can unsubscribe
        gio_c.g_dbus_connection_signal_unsubscribe(bus.?, state.subscription);

        // We are also done with our loop so we can exit.
        gio_c.g_main_loop_quit(state.loop);
    }

    fn noopCallback(_: ?*anyopaque, _: *xev.Loop, _: *Completion, _: WaitError!u8) void {}
};

fn duplicateStartupDescriptorsWith(
    ops: anytype,
    borrowed: StartupDescriptors,
) !StartupDescriptors {
    var owned: StartupDescriptors = undefined;
    owned.stdin = try ops.duplicate(borrowed.stdin);
    errdefer ops.close(owned.stdin);
    owned.stdout = try ops.duplicate(borrowed.stdout);
    errdefer ops.close(owned.stdout);
    owned.stderr = try ops.duplicate(borrowed.stderr);
    return owned;
}

fn closeStartupDescriptorsWith(ops: anytype, descriptors: StartupDescriptors) void {
    ops.close(descriptors.stdin);
    ops.close(descriptors.stdout);
    ops.close(descriptors.stderr);
}

test "startup descriptor operations duplicate an independently owned handle" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var dev_null = try std.Io.Dir.cwd().openFile(
        testing.io,
        "/dev/null",
        .{ .mode = .read_write },
    );
    defer dev_null.close(testing.io);

    var ops: StartupDescriptorOps = .{};
    const duplicate = try ops.duplicate(dev_null.handle);
    defer ops.close(duplicate);
    try testing.expect(duplicate != dev_null.handle);
}

test "managed Flatpak command owns detached startup inputs" {
    if (comptime builtin.os.tag != .linux) return;

    const testing = std.testing;
    const alloc = testing.allocator;

    var arg = [_]u8{ 's', 'h' };
    var cwd = [_:0]u8{ '/', 't', 'm', 'p' };
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try env.put("KEY", "value");
    var dev_null = try std.Io.Dir.cwd().openFile(
        testing.io,
        "/dev/null",
        .{ .mode = .read_write },
    );
    defer dev_null.close(testing.io);

    const command = try FlatpakHostCommand.create(alloc, .{
        .argv = &.{&arg},
        .cwd = &cwd,
        .env = &env,
        .stdin = dev_null.handle,
        .stdout = dev_null.handle,
        .stderr = dev_null.handle,
    });
    defer command.release();

    arg[0] = 'x';
    cwd[1] = 'x';
    try env.put("KEY", "changed");

    try testing.expectEqualStrings("sh", command.argv[0]);
    try testing.expectEqualStrings("/tmp", command.cwd.?);
    try testing.expectEqualStrings("value", command.env.?.get("KEY").?);
}

test "managed Flatpak startup duplicates and closes every borrowed descriptor" {
    const testing = std.testing;
    const FakeOps = struct {
        next: i32 = 100,
        duplicated: [3]i32 = .{ -1, -1, -1 },
        duplicate_count: usize = 0,
        closed: [3]i32 = .{ -1, -1, -1 },
        close_count: usize = 0,

        fn duplicate(self: *@This(), value: i32) !i32 {
            self.duplicated[self.duplicate_count] = value;
            self.duplicate_count += 1;
            defer self.next += 1;
            return self.next;
        }

        fn close(self: *@This(), value: i32) void {
            self.closed[self.close_count] = value;
            self.close_count += 1;
        }
    };

    var ops: FakeOps = .{};
    const owned = try duplicateStartupDescriptorsWith(
        &ops,
        .{
            .stdin = @as(i32, 3),
            .stdout = @as(i32, 4),
            .stderr = @as(i32, 5),
        },
    );
    try testing.expectEqual(@as(i32, 100), owned.stdin);
    try testing.expectEqual(@as(i32, 101), owned.stdout);
    try testing.expectEqual(@as(i32, 102), owned.stderr);
    try testing.expectEqualSlices(i32, &.{ 3, 4, 5 }, &ops.duplicated);

    closeStartupDescriptorsWith(&ops, owned);
    try testing.expectEqualSlices(i32, &.{ 100, 101, 102 }, &ops.closed);
}
