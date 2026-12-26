//! Letture grezze di file senza `std.Io` (libc POSIX / Win32 kernel32).
//!
//! Usate dai plugin dinamici (dove l'`io` dell'host non può attraversare il
//! confine `.so`/`.dll`) e riesportate da `plugin_sdk.zig` e `decoder.zig`.

const std = @import("std");
const builtin = @import("builtin");

pub fn readFile(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return impl.readFile(allocator, path, max_bytes);
}

pub fn readFileTail(allocator: std.mem.Allocator, path: []const u8, n: usize) ![]u8 {
    return impl.readFileTail(allocator, path, n);
}

pub fn fileSize(allocator: std.mem.Allocator, path: []const u8) !u64 {
    return impl.fileSize(allocator, path);
}

const impl = switch (builtin.os.tag) {
    .windows => struct {
        const HANDLE = ?*anyopaque;
        extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: u32, lpNumberOfBytesRead: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) i32;
        extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;
        extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: ?*anyopaque, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: HANDLE) callconv(.winapi) HANDLE;
        extern "kernel32" fn GetFileSizeEx(hFile: HANDLE, lpFileSize: *i64) callconv(.winapi) i32;
        extern "kernel32" fn SetFilePointerEx(hFile: HANDLE, liDistanceToMove: i64, lpNewFilePointer: ?*i64, dwMoveMethod: u32) callconv(.winapi) i32;
        const GENERIC_READ: u32 = 0x80000000;
        const FILE_SHARE_READ: u32 = 0x00000001;
        const OPEN_EXISTING: u32 = 3;
        const INVALID_HANDLE: HANDLE = @ptrFromInt(std.math.maxInt(usize));

        fn readFile(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
            const path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
            defer allocator.free(path_w);
            const h = CreateFileW(path_w.ptr, GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, 0, null);
            if (h == INVALID_HANDLE) return error.OpenFailed;
            defer _ = CloseHandle(h);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            var fsize: i64 = 0;
            if (GetFileSizeEx(h, &fsize) != 0 and fsize > 0)
                try out.ensureTotalCapacityPrecise(allocator, @min(@as(usize, @intCast(fsize)), max_bytes));
            var buf: [65536]u8 = undefined;
            while (out.items.len < max_bytes) {
                const remaining = max_bytes - out.items.len;
                const spare = out.capacity - out.items.len;
                var got: u32 = 0;
                if (spare > 0) {
                    const want: u32 = @intCast(@min(@min(spare, remaining), @as(usize, 1 << 30)));
                    if (ReadFile(h, out.items.ptr + out.items.len, want, &got, null) == 0) return error.ReadFailed;
                    if (got == 0) break;
                    out.items.len += got;
                    continue;
                }
                if (ReadFile(h, &buf, @intCast(@min(buf.len, remaining)), &got, null) == 0) return error.ReadFailed;
                if (got == 0) break;
                try out.appendSlice(allocator, buf[0..got]);
            }
            return out.toOwnedSlice(allocator);
        }

        fn fileSize(allocator: std.mem.Allocator, path: []const u8) !u64 {
            const path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
            defer allocator.free(path_w);
            const h = CreateFileW(path_w.ptr, GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, 0, null);
            if (h == INVALID_HANDLE) return error.OpenFailed;
            defer _ = CloseHandle(h);
            var size: i64 = 0;
            if (GetFileSizeEx(h, &size) == 0 or size < 0) return error.ReadFailed;
            return @intCast(size);
        }

        fn readFileTail(allocator: std.mem.Allocator, path: []const u8, n: usize) ![]u8 {
            const path_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
            defer allocator.free(path_w);
            const h = CreateFileW(path_w.ptr, GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, 0, null);
            if (h == INVALID_HANDLE) return error.OpenFailed;
            defer _ = CloseHandle(h);
            var size: i64 = 0;
            if (GetFileSizeEx(h, &size) == 0 or size < 0) return error.ReadFailed;
            const want: usize = @min(n, @as(usize, @intCast(size)));
            if (SetFilePointerEx(h, size - @as(i64, @intCast(want)), null, 0) == 0) return error.ReadFailed;
            const buf = try allocator.alloc(u8, want);
            errdefer allocator.free(buf);
            var off: usize = 0;
            while (off < want) {
                var got: u32 = 0;
                const chunk: u32 = @intCast(@min(want - off, 1 << 20));
                if (ReadFile(h, buf.ptr + off, chunk, &got, null) == 0 or got == 0) return error.ReadFailed;
                off += got;
            }
            return buf;
        }
    },
    else => struct {
        extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
        extern "c" fn close(fd: c_int) c_int;
        extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
        extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;

        fn readFile(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            defer allocator.free(path_z);

            const fd = open(path_z.ptr, 0); // O_RDONLY
            if (fd < 0) return error.OpenFailed;
            defer _ = close(fd);

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            const end = lseek(fd, 0, 2); // SEEK_END
            if (end > 0 and lseek(fd, 0, 0) == 0) // SEEK_SET
                try out.ensureTotalCapacityPrecise(allocator, @min(@as(usize, @intCast(end)), max_bytes));

            var buf: [65536]u8 = undefined;
            while (out.items.len < max_bytes) {
                const remaining = max_bytes - out.items.len;
                const spare = out.capacity - out.items.len;
                if (spare > 0) {
                    const n = read(fd, out.items.ptr + out.items.len, @min(spare, remaining));
                    if (n < 0) return error.ReadFailed;
                    if (n == 0) break;
                    out.items.len += @intCast(n);
                    continue;
                }
                const n = read(fd, &buf, @min(buf.len, remaining));
                if (n < 0) return error.ReadFailed;
                if (n == 0) break;
                try out.appendSlice(allocator, buf[0..@intCast(n)]);
            }
            return out.toOwnedSlice(allocator);
        }

        fn fileSize(allocator: std.mem.Allocator, path: []const u8) !u64 {
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            defer allocator.free(path_z);
            const fd = open(path_z.ptr, 0);
            if (fd < 0) return error.OpenFailed;
            defer _ = close(fd);
            const size = lseek(fd, 0, 2); // SEEK_END
            if (size < 0) return error.ReadFailed;
            return @intCast(size);
        }

        fn readFileTail(allocator: std.mem.Allocator, path: []const u8, n: usize) ![]u8 {
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            defer allocator.free(path_z);
            const fd = open(path_z.ptr, 0);
            if (fd < 0) return error.OpenFailed;
            defer _ = close(fd);
            const size = lseek(fd, 0, 2); // SEEK_END
            if (size < 0) return error.ReadFailed;
            const want: usize = @min(n, @as(usize, @intCast(size)));
            if (lseek(fd, size - @as(i64, @intCast(want)), 0) < 0) return error.ReadFailed;
            const buf = try allocator.alloc(u8, want);
            errdefer allocator.free(buf);
            var off: usize = 0;
            while (off < want) {
                const r = read(fd, buf.ptr + off, want - off);
                if (r <= 0) return error.ReadFailed;
                off += @intCast(r);
            }
            return buf;
        }
    },
};
