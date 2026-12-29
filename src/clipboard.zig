//! Cross-platform "copy text to the system clipboard", so the GUI stays OS-agnostic.
//!
//! - Windows: `OpenClipboard`/`SetClipboardData(CF_UNICODETEXT)` (UTF-16).
//! - macOS: pipe the text to `pbcopy`; paste reads `pbpaste`.
//! - Linux/other: pipe the text to `wl-copy` (wl-clipboard) — zrame has no Wayland
//!   clipboard of its own to extend yet.
//!
//! The subprocess goes through `proc.runFeed`, bounded by `copy_deadline_ms` (written
//! with poll, reaped or killed at the deadline): `wl-copy` normally detaches at once, but on a compositor
//! without data-control it can sit waiting for focus. `copy` still blocks for up to
//! that long, so the window thread uses `copyAsync`.

const std = @import("std");
const builtin = @import("builtin");
const proc = @import("proc.zig");

/// Put `text` (UTF-8) on the system clipboard. Best-effort: failures are silent, exactly
/// like the previous behavior (a missing `wl-copy` was already a no-op). May block for
/// up to `copy_deadline_ms`: call it from a worker thread, or use `copyAsync`.
pub fn copy(text: []const u8) void {
    if (text.len == 0) return;
    impl.copy(text);
}

/// Like `copy`, but never blocks the caller: the text is duplicated and the copy runs
/// on its own short-lived thread. For the window thread (Ctrl+C).
pub fn copyAsync(text: []const u8) void {
    if (text.len == 0) return;
    if (comptime builtin.os.tag == .windows) return impl.copy(text); // API call, no subprocess
    const gpa = std.heap.page_allocator;
    const dup = gpa.dupe(u8, text) catch return;
    beginCopy();
    const t = std.Thread.spawn(.{}, copyThread, .{dup}) catch {
        endCopy();
        gpa.free(dup);
        return;
    };
    t.detach();
}

fn copyThread(text: []u8) void {
    defer endCopy();
    impl.copy(text);
    std.heap.page_allocator.free(text);
}

/// Copies still running on their own threads. Ctrl+C then Esc is common in a viewer:
/// the process must not exit before the data has reached the clipboard.
var in_flight: std.atomic.Value(u32) = .init(0);

/// Longest an exit waits for copies in progress.
pub const exit_wait_ms: u32 = 3000;

pub fn beginCopy() void {
    _ = in_flight.fetchAdd(1, .acq_rel);
}

pub fn endCopy() void {
    _ = in_flight.fetchSub(1, .acq_rel);
}

/// Wait until no copy is in progress, at most `exit_wait_ms`. Returns at once when
/// there is none. Call it right before leaving the process.
pub fn waitCopies(io: std.Io) void {
    var waited: u32 = 0;
    while (in_flight.load(.acquire) != 0 and waited < exit_wait_ms) : (waited += 5) {
        io.sleep(.fromMilliseconds(5), .awake) catch return;
    }
}

/// Program whose stdout is the clipboard text, for callers that paste through a
/// subprocess (everything but Windows): `pbpaste` on macOS, `wl-paste -n` elsewhere.
pub const paste_argv: []const []const u8 = if (builtin.os.tag.isDarwin()) &.{"pbpaste"} else &.{ "wl-paste", "-n" };

/// Esito della copia di un'immagine PNG negli appunti (#76).
pub const ImageCopyOutcome = enum {
    ok,
    missing_wl_copy,
    missing_xclip,
    failed,
};

/// Copia un buffer PNG (e, su Windows, opzionalmente un buffer `CF_DIB`) negli
/// appunti di sistema. Bloccante: chiamare da un thread di lavoro, mai dal
/// thread finestra.
/// - Linux Wayland: `wl-copy --type image/png`
/// - Linux X11: `xclip -selection clipboard -t image/png -i`
/// - macOS: `NSPasteboard` (`public.png`, via runtime Objective-C senza link)
/// - Windows: formato registrato `"PNG"` + `CF_DIB`
pub fn copyPng(png_bytes: []const u8, dib_bytes: ?[]const u8) ImageCopyOutcome {
    if (png_bytes.len == 0) return .failed;
    return impl.copyPng(png_bytes, dib_bytes);
}

/// Upper bound for the copy subprocess, write included.
pub const copy_deadline_ms: i64 = 3000;
pub const image_copy_deadline_ms: u32 = 10_000;

/// Read text (UTF-8, caller frees) from the system clipboard. Windows only:
/// on other OSes returns null and callers keep their own path (the GUI reads
/// the Wayland selection via `wl-paste`, which needs subprocess plumbing).
pub fn pasteAlloc(gpa: std.mem.Allocator) ?[]u8 {
    return impl.pasteAlloc(gpa);
}

const impl = switch (builtin.os.tag) {
    .windows => struct {
        const HANDLE = ?*anyopaque;
        extern "user32" fn OpenClipboard(hWndNewOwner: HANDLE) callconv(.winapi) i32;
        extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
        extern "user32" fn SetClipboardData(uFormat: u32, hMem: HANDLE) callconv(.winapi) HANDLE;
        extern "user32" fn GetClipboardData(uFormat: u32) callconv(.winapi) HANDLE;
        extern "user32" fn CloseClipboard() callconv(.winapi) i32;
        extern "user32" fn RegisterClipboardFormatW(lpszFormat: [*:0]const u16) callconv(.winapi) u32;
        extern "kernel32" fn GlobalAlloc(uFlags: u32, dwBytes: usize) callconv(.winapi) HANDLE;
        extern "kernel32" fn GlobalLock(hMem: HANDLE) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GlobalUnlock(hMem: HANDLE) callconv(.winapi) i32;
        extern "kernel32" fn GlobalFree(hMem: HANDLE) callconv(.winapi) HANDLE;
        const CF_DIB: u32 = 8;
        const CF_UNICODETEXT: u32 = 13;
        const GMEM_MOVEABLE: u32 = 0x0002;

        fn allocGlobalCopy(bytes: []const u8) HANDLE {
            const h = GlobalAlloc(GMEM_MOVEABLE, bytes.len) orelse return null;
            const dst = GlobalLock(h) orelse {
                _ = GlobalFree(h);
                return null;
            };
            const d: [*]u8 = @ptrCast(dst);
            @memcpy(d[0..bytes.len], bytes);
            _ = GlobalUnlock(h);
            return h;
        }

        fn copy(text: []const u8) void {
            const gpa = std.heap.page_allocator;
            const utf16 = std.unicode.utf8ToUtf16LeAllocZ(gpa, text) catch return;
            defer gpa.free(utf16);
            const bytes = (utf16.len + 1) * 2; // include the null terminator
            // The clipboard owns `h` only once SetClipboardData succeeds: every
            // earlier failure path must GlobalFree it or the allocation leaks.
            const h = GlobalAlloc(GMEM_MOVEABLE, bytes) orelse return;
            const dst = GlobalLock(h) orelse {
                _ = GlobalFree(h);
                return;
            };
            const d: [*]u16 = @ptrCast(@alignCast(dst));
            @memcpy(d[0..utf16.len], utf16[0..utf16.len]);
            d[utf16.len] = 0;
            _ = GlobalUnlock(h);
            if (OpenClipboard(null) == 0) {
                _ = GlobalFree(h);
                return;
            }
            defer _ = CloseClipboard();
            _ = EmptyClipboard();
            if (SetClipboardData(CF_UNICODETEXT, h) == null) _ = GlobalFree(h);
        }

        fn copyPng(png_bytes: []const u8, dib_bytes: ?[]const u8) ImageCopyOutcome {
            const h_png = allocGlobalCopy(png_bytes) orelse return .failed;
            const h_dib: HANDLE = if (dib_bytes) |d| allocGlobalCopy(d) else null;
            if (OpenClipboard(null) == 0) {
                _ = GlobalFree(h_png);
                if (h_dib) |hd| _ = GlobalFree(hd);
                return .failed;
            }
            defer _ = CloseClipboard();
            _ = EmptyClipboard();
            var any_ok = false;
            const png_fmt = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
            if (png_fmt != 0 and SetClipboardData(png_fmt, h_png) != null) {
                any_ok = true;
            } else {
                _ = GlobalFree(h_png);
            }
            if (h_dib) |hd| {
                if (SetClipboardData(CF_DIB, hd) != null) {
                    any_ok = true;
                } else {
                    _ = GlobalFree(hd);
                }
            }
            return if (any_ok) .ok else .failed;
        }

        fn pasteAlloc(gpa: std.mem.Allocator) ?[]u8 {
            if (OpenClipboard(null) == 0) return null;
            defer _ = CloseClipboard();
            const h = GetClipboardData(CF_UNICODETEXT) orelse return null;
            const p = GlobalLock(h) orelse return null;
            defer _ = GlobalUnlock(h);
            const w: [*:0]const u16 = @ptrCast(@alignCast(p));
            return std.unicode.utf16LeToUtf8Alloc(gpa, std.mem.span(w)) catch null;
        }
    },
    .macos => struct {
        const id = ?*anyopaque;
        const SEL = ?*anyopaque;
        extern "c" fn objc_getClass(name: [*:0]const u8) id;
        extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
        extern "c" fn objc_msgSend() void;

        fn copy(text: []const u8) void {
            _ = proc.runFeed(std.heap.page_allocator, &.{"pbcopy"}, text, copy_deadline_ms);
        }

        fn copyPng(png_bytes: []const u8, _: ?[]const u8) ImageCopyOutcome {
            const send0: *const fn (id, SEL) callconv(.c) id = @ptrCast(&objc_msgSend);
            const send1: *const fn (id, SEL, id) callconv(.c) id = @ptrCast(&objc_msgSend);
            const sendStr: *const fn (id, SEL, [*:0]const u8) callconv(.c) id = @ptrCast(&objc_msgSend);
            const sendBytes: *const fn (id, SEL, [*]const u8, usize) callconv(.c) id = @ptrCast(&objc_msgSend);
            const sendSetData: *const fn (id, SEL, id, id) callconv(.c) bool = @ptrCast(&objc_msgSend);

            const pool = send0(send0(objc_getClass("NSAutoreleasePool"), sel_registerName("alloc")), sel_registerName("init"));
            defer _ = send0(pool, sel_registerName("drain"));

            const pb_cls = objc_getClass("NSPasteboard") orelse return .failed;
            const pb = send0(pb_cls, sel_registerName("generalPasteboard")) orelse return .failed;
            _ = send0(pb, sel_registerName("clearContents"));
            const data_cls = objc_getClass("NSData") orelse return .failed;
            const ns_data = sendBytes(data_cls, sel_registerName("dataWithBytes:length:"), png_bytes.ptr, png_bytes.len) orelse return .failed;
            const str_cls = objc_getClass("NSString") orelse return .failed;
            const png_uti = sendStr(str_cls, sel_registerName("stringWithUTF8String:"), "public.png") orelse return .failed;
            _ = send1;
            return if (sendSetData(pb, sel_registerName("setData:forType:"), ns_data, png_uti)) .ok else .failed;
        }

        fn pasteAlloc(_: std.mem.Allocator) ?[]u8 {
            return null;
        }
    },
    else => struct {
        extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

        fn copy(text: []const u8) void {
            const tool: []const u8 = if (getenv("WAYLAND_DISPLAY") != null) "wl-copy" else if (getenv("DISPLAY") != null) "xclip" else "wl-copy";
            if (std.mem.eql(u8, tool, "xclip")) {
                _ = proc.runFeed(std.heap.page_allocator, &.{ "xclip", "-selection", "clipboard", "-i" }, text, copy_deadline_ms);
            } else {
                _ = proc.runFeed(std.heap.page_allocator, &.{"wl-copy"}, text, copy_deadline_ms);
            }
        }

        fn copyPng(png_bytes: []const u8, _: ?[]const u8) ImageCopyOutcome {
            const on_wayland = getenv("WAYLAND_DISPLAY") != null;
            const on_x11 = getenv("DISPLAY") != null;
            if (on_wayland or !on_x11) {
                return switch (proc.runFeedDetailed(std.heap.page_allocator, &.{ "wl-copy", "--type", "image/png" }, png_bytes, image_copy_deadline_ms)) {
                    .ok => .ok,
                    .not_found => .missing_wl_copy,
                    .failed => .failed,
                };
            }
            return switch (proc.runFeedDetailed(std.heap.page_allocator, &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-i" }, png_bytes, image_copy_deadline_ms)) {
                .ok => .ok,
                .not_found => .missing_xclip,
                .failed => .failed,
            };
        }

        fn pasteAlloc(_: std.mem.Allocator) ?[]u8 {
            return null; // i chiamanti Wayland passano da `wl-paste` (subprocess)
        }
    },
};
