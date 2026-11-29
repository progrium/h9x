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
