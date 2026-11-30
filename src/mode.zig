//! POSIX file modes as std's `File.Permissions`, on every host.
//!
//! On POSIX hosts `File.Permissions` is the mode itself, with `fromMode`
//! and `toMode`. On Windows it is the file's attributes instead, which
//! hold no mode at all, and it has neither. A pack, a layer, and a cache
//! entry carry POSIX modes wherever they are made, so these map a mode
//! onto what the host can keep: all of it on POSIX, and nothing on
//! Windows, where a file gets the default attributes. A mode with no
//! write bit doesn't become the read-only attribute there, because a
//! read-only file can't be deleted, and the caches and build trees h9x
//! makes are deleted whole.

const std = @import("std");
const builtin = @import("builtin");

const Permissions = std.Io.File.Permissions;

/// Whether the host keeps a file's mode.
pub const kept = builtin.os.tag != .windows;

/// `mode` as permissions to create or set a file with.
pub fn from(mode: u32) Permissions {
    if (!kept) return .default_file;
    return .fromMode(@intCast(mode));
}

/// A file's mode from its permissions. On Windows, which keeps none, it
/// is what h9 shows a guest for the same file (wfdtodmode in hyper9's
/// src/host/devfs_win32.zig): 0o700, or 0o500 when it's read-only, so a
/// layer packed from a tree reads as the guest that made it saw it.
pub fn of(p: Permissions) u32 {
    if (!kept) {
        // FILE_ATTRIBUTE_READONLY. Not p.readOnly(): zig 0.17.1's names
        // a constant std.os.windows doesn't have, and fails to compile.
        const read_only = @backingInt(p) & 0x1 != 0;
        return if (read_only) 0o500 else 0o700;
    }
    return @intCast(p.toMode());
}

/// Sets the mode of `sub_path` under `dir`. Nothing on Windows, which
/// keeps no mode, and where zig 0.17.1's `Dir.setFilePermissions` panics.
pub fn setAt(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, mode: u32) !void {
    if (!kept) return;
    try dir.setFilePermissions(io, sub_path, .fromMode(@intCast(mode)), .{});
}

/// Sets the mode of the open file or directory `f`, either an `Io.File`
/// or an `Io.Dir`. Nothing on Windows, as `setAt`: zig 0.17.1's
/// `Dir.setPermissions` panics there too.
pub fn setOn(io: std.Io, f: anytype, mode: u32) !void {
    if (!kept) return;
    try f.setPermissions(io, .fromMode(@intCast(mode)));
}

/// `Dir.setTimestamps`, which zig 0.17.1 doesn't implement on Windows (it
/// panics): there, `sub_path`, a file or a directory, is opened to write
/// its attributes and its handle's timestamps are set.
pub fn setTimestamps(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.SetTimestampsOptions) !void {
    if (kept) return dir.setTimestamps(io, sub_path, options);
    const w = std.os.windows;
    const path_w = try std.Io.Threaded.sliceToPrefixedFileW(dir.handle, sub_path, .{});
    const name = path_w.span();
    const attr: w.OBJECT.ATTRIBUTES = .{
        .RootDirectory = if (std.fs.path.isAbsoluteWindowsWtf16(name)) null else dir.handle,
        .ObjectName = @constCast(&w.UNICODE_STRING.init(name)),
    };
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true } }, .STANDARD = .{ .SYNCHRONIZE = true } },
        &attr,
        &iosb,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        // Backup intent opens a directory as well as a file.
        .{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_FOR_BACKUP_INTENT = true, .OPEN_REPARSE_POINT = !options.follow_symlinks },
        null,
        0,
    )) {
        .SUCCESS => {},
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .ACCESS_DENIED => return error.AccessDenied,
        else => return error.Unexpected,
    }
    defer w.CloseHandle(handle);
    const f: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    try f.setTimestamps(io, .{ .access_timestamp = options.access_timestamp, .modify_timestamp = options.modify_timestamp });
}

/// `p` with `/` between its parts: as it is on POSIX, and with each `\`
/// made a `/` on Windows, where `Dir.walk` and `fs.path.join` use `\`.
/// For a path that names a file in a hash or matches an exclude, which
/// mustn't depend on the host.
pub fn slashes(arena: std.mem.Allocator, p: []const u8) error{OutOfMemory}![]const u8 {
    if (builtin.os.tag != .windows or std.mem.indexOfScalar(u8, p, '\\') == null) return p;
    const out = try arena.dupe(u8, p);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}
