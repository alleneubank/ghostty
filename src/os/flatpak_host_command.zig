const std = @import("std");

const remote_failed = "org.freedesktop.DBus.Error.Failed";

pub fn cwdArg(cwd: ?[:0]const u8) [:0]const u8 {
    return cwd orelse "";
}

pub fn shouldRetryWithoutCwd(
    had_explicit_cwd: bool,
    remote_error_name: ?[]const u8,
) bool {
    if (!had_explicit_cwd) return false;
    const name = remote_error_name orelse return false;
    return std.mem.eql(u8, name, remote_failed);
}

pub fn remoteFailedName() []const u8 {
    return remote_failed;
}
