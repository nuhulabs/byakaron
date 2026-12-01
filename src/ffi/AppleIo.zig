//! A `std.Io` for iOS, where Zig 0.17's `std.Io.Threaded` and `std.Io.Dispatch`
//! do not compile. It is `std.Io.failing` with what zx.Db's SQLite backend
//! needs made real: futexes (its `Io.Mutex` and `Io.Condition`) through
//! Apple's public `os_sync_*` calls, clocks, sleep, random bytes, and statting
//! and creating the database's directory. Anything else (reading and writing
//! files, processes, networking, concurrency) fails as in `std.Io.failing`.

const std = @import("std");
const Io = std.Io;

pub const io: Io = .{ .userdata = null, .vtable = &vtable };

const vtable: Io.VTable = blk: {
    var v = Io.failing.vtable.*;
    v.futexWait = futexWait;
    v.futexWaitUncancelable = futexWaitUncancelable;
    v.futexWake = futexWake;
    v.now = now;
    v.sleep = sleep;
    v.random = random;
    v.randomSecure = randomSecure;
    v.dirStatFile = dirStatFile;
    v.dirCreateDirPath = dirCreateDirPath;
    break :blk v;
};

// <os/os_sync_wait_on_address.h>, iOS 17.4+.
const OS_CLOCK_MACH_ABSOLUTE_TIME: u32 = 32;
extern "c" fn os_sync_wait_on_address(addr: *const anyopaque, value: u64, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wait_on_address_with_timeout(addr: *const anyopaque, value: u64, size: usize, flags: u32, clockid: u32, timeout_ns: u64) c_int;
extern "c" fn os_sync_wake_by_address_any(addr: *const anyopaque, size: usize, flags: u32) c_int;
extern "c" fn os_sync_wake_by_address_all(addr: *const anyopaque, size: usize, flags: u32) c_int;
extern "c" fn arc4random_buf(buf: [*]u8, len: usize) void;

fn wait(ptr: *const u32, expected: u32, timeout_ns: ?u64) void {
    // A spurious return is fine: futex callers recheck and wait again.
    _ = if (timeout_ns) |ns|
        os_sync_wait_on_address_with_timeout(ptr, expected, 4, 0, OS_CLOCK_MACH_ABSOLUTE_TIME, @max(ns, 1))
    else
        os_sync_wait_on_address(ptr, expected, 4, 0);
}

fn futexWait(_: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
    const ns: ?u64 = if (timeout.toDurationFromNow(io)) |d| @intCast(@max(d.raw.nanoseconds, 0)) else null;
    wait(ptr, expected, ns);
}

fn futexWaitUncancelable(_: ?*anyopaque, ptr: *const u32, expected: u32) void {
    wait(ptr, expected, null);
}

fn futexWake(_: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    if (max_waiters == 0) return;
    _ = if (max_waiters == 1) os_sync_wake_by_address_any(ptr, 4, 0) else os_sync_wake_by_address_all(ptr, 4, 0);
}

fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    const id: std.c.clockid_t = switch (clock) {
        .real => .REALTIME,
        .awake => .UPTIME_RAW,
        .boot => .MONOTONIC_RAW,
        .cpu_process => .PROCESS_CPUTIME_ID,
        .cpu_thread => .THREAD_CPUTIME_ID,
    };
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(id, &ts) != 0) return .{ .nanoseconds = 0 };
    return .{ .nanoseconds = @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec };
}

fn sleep(_: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const d = timeout.toDurationFromNow(io) orelse return;
    const ns: u64 = @intCast(@max(d.raw.nanoseconds, 0));
    var ts: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (std.c.nanosleep(&ts, &ts) != 0) {}
}

fn random(_: ?*anyopaque, buffer: []u8) void {
    arc4random_buf(buffer.ptr, buffer.len);
}

fn randomSecure(_: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    arc4random_buf(buffer.ptr, buffer.len);
}

fn dirStatFile(_: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{sub_path}, 0) catch return error.NameTooLong;
    var st: std.c.Stat = undefined;
    const flags: u32 = if (options.follow_symlinks) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    if (std.c.fstatat(dir.handle, path.ptr, &st, flags) != 0) return switch (std.c.errno(-1)) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Unexpected,
    };
    // Only this function of std.Io.Threaded: its `io()` does not compile here.
    return Io.Threaded.statFromPosix(&st);
}

/// `mkdir -p`, one path component at a time.
fn dirCreateDirPath(_: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, permissions: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (sub_path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..sub_path.len], sub_path);
    var status: Io.Dir.CreatePathStatus = .existed;
    var end: usize = 0;
    while (end < sub_path.len) {
        end = if (std.mem.indexOfScalarPos(u8, sub_path, end + 1, '/')) |i| i else sub_path.len;
        if (end == 0) continue;
        buf[end] = 0;
        const rc = std.c.mkdirat(dir.handle, @ptrCast(buf[0..end :0].ptr), permissions.toMode());
        buf[end] = if (end < sub_path.len) '/' else 0;
        if (rc == 0) {
            status = .created;
        } else switch (std.c.errno(-1)) {
            .EXIST => {},
            .ACCES, .PERM => return error.AccessDenied,
            .NOSPC => return error.NoSpaceLeft,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.Unexpected,
        }
    }
    return status;
}
