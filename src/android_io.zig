//! `std.Io` per i telefoni vecchi: dimensione e tipo dei file con lo `stat` di bionic.
//!
//! La std di Zig usa `statx`, che nel kernel arriva con la 4.11 e in bionic con l'API 30.
//! L'APK parte dall'API 24: lì la chiamata fallisce (`error.Unexpected`) e nessun file si
//! apriva. Si sostituiscono solo le funzioni che la usano; il resto è la std.

const std = @import("std");
const c = @import("jni_c");

const Io = std.Io;

/// `io` con le tre funzioni sostituite. `vtable` deve vivere quanto l'`Io` restituito.
pub fn wrap(io: Io, vtable: *Io.VTable) Io {
    vtable.* = io.vtable.*;
    vtable.dirStatFile = dirStatFile;
    vtable.fileStat = fileStat;
    vtable.fileLength = fileLength;
    return .{ .userdata = io.userdata, .vtable = vtable };
}

fn errno() std.c.E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

fn dirStatFile(_: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (sub_path.len >= buf.len) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, sub_path, 0) != null) return error.BadPathName;
    @memcpy(buf[0..sub_path.len], sub_path);
    buf[sub_path.len] = 0;
    const flags: c_int = if (options.follow_symlinks) 0 else std.os.linux.AT.SYMLINK_NOFOLLOW;
    var st: c.struct_stat = undefined;
    while (c.fstatat(dir.handle, &buf, &st, flags) != 0) switch (errno()) {
        .INTR => {},
        .ACCES => return error.AccessDenied,
        .PERM => return error.PermissionDenied,
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .LOOP => return error.SymLinkLoop,
        .NAMETOOLONG => return error.NameTooLong,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    };
    return fromC(&st);
}

fn fileStat(_: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
    var st: c.struct_stat = undefined;
    while (c.fstat(file.handle, &st) != 0) switch (errno()) {
        .INTR => {},
        .ACCES => return error.AccessDenied,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    };
    return fromC(&st);
}

fn fileLength(userdata: ?*anyopaque, file: Io.File) Io.File.LengthError!u64 {
    return (try fileStat(userdata, file)).size;
}

fn fromC(st: *const c.struct_stat) Io.File.Stat {
    return .{
        .inode = @intCast(st.st_ino),
        .nlink = @intCast(st.st_nlink),
        .size = @intCast(@max(st.st_size, 0)),
        .permissions = .fromMode(@intCast(st.st_mode)),
        .kind = Io.Threaded.statxKind(@truncate(st.st_mode)),
        .atime = time(st.st_atim),
        .mtime = time(st.st_mtim),
        .ctime = time(st.st_ctim),
        .block_size = @intCast(@max(st.st_blksize, 1)),
    };
}

fn time(t: c.struct_timespec) Io.Timestamp {
    return .{ .nanoseconds = @intCast(@as(i128, t.tv_sec) * std.time.ns_per_s + t.tv_nsec) };
}
