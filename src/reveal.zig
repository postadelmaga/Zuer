//! «Mostra nella cartella» (#76): apre il file manager di sistema con il file
//! corrente selezionato, senza mai passare da una shell.
//!
//! - Linux: chiamata D-Bus `org.freedesktop.FileManager1.ShowItems` con URI
//!   `file://…` percent-encoded (spazi, virgole, virgolette, accenti, `#`); se
//!   il servizio non è disponibile, ripiega su `xdg-open <cartella>`.
//! - macOS: `open -R <percorso>` (argv diretto).
//! - Windows: `explorer.exe /select,"<percorso>"` tramite `CreateProcessW`
//!   (nessuna shell).
//! - Voci d'archivio (`arch.zip#voce`) e pagine PDF (`doc.pdf#3`): si rimuove
//!   il frammento così si mostra il file su disco (`arch.zip`, `doc.pdf`).
//! - Stream (`http://`, `https://`, vuoto): nessuna azione.

const std = @import("std");
const builtin = @import("builtin");
const decoder_abi = @import("decoder_abi.zig");
const fragment = @import("fragment.zig");
const proc = @import("proc.zig");
const portal_print = @import("portal_print.zig");

/// Ritorna il percorso su disco da mostrare nel file manager (senza frammento
/// `#voce` / `#pagina`), oppure `null` per stream o percorsi vuoti.
pub fn targetPathForReveal(raw_path: []const u8) ?[]const u8 {
    if (raw_path.len == 0) return null;
    if (std.mem.indexOf(u8, raw_path, "://") != null) return null;
    const clean = fragment.strip(raw_path);
    if (clean.len == 0) return null;
    return clean;
}

/// Codifica un percorso POSIX assoluto come URI `file://…` secondo RFC 3986:
/// conserva `/` e i caratteri non riservati, percent-encoda spazi (`%20`),
/// virgole (`%2C`), virgolette (`%22`), `#` (`%23`), `%` (`%25`) e byte UTF-8
/// non ASCII (accenti).
pub fn pathToFileUriAlloc(gpa: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    const hex = "0123456789ABCDEF";
    for (abs_path) |b| {
        const unreserved = (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or
            (b >= '0' and b <= '9') or b == '-' or b == '.' or b == '_' or b == '~' or b == '/';
        if (unreserved) {
            try out.append(gpa, b);
        } else {
            try out.appendSlice(gpa, &.{ '%', hex[b >> 4], hex[b & 0x0F] });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Costruisce la command line per `explorer.exe /select,"<path>"` su Windows
/// senza passare da una shell. `explorer.exe` interpreta `/select,` come prefisso
/// seguito dal percorso racchiuso tra virgolette (così funzionano spazi, virgole,
/// `#` e accenti); rifiuta eventuali virgolette `"` nel percorso (comunque
/// vietate nei nomi di file Windows).
pub fn windowsExplorerCmdAlloc(gpa: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    if (abs_path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, abs_path, '"') != null) return error.InvalidPath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "explorer.exe /select,\"");
    for (abs_path) |ch| {
        try out.append(gpa, if (ch == '/') '\\' else ch);
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

/// Mostra il file `raw_path` nel file manager di sistema (bloccante: chiamare
/// da un thread separato, mai dal thread finestra). Ritorna `true` se il comando
/// o la chiamata D-Bus è partita.
pub fn revealFile(io: std.Io, gpa: std.mem.Allocator, raw_path: []const u8) bool {
    const clean = targetPathForReveal(raw_path) orelse return false;

    // Risolvi a percorso assoluto (necessario per file:// URI e open -R / explorer).
    var abs_owned: ?[]u8 = null;
    defer if (abs_owned) |a| gpa.free(a);
    const abs_path: []const u8 = blk: {
        if (std.Io.Dir.cwd().realPathFileAlloc(io, clean, gpa)) |rp| {
            abs_owned = rp;
            break :blk rp;
        } else |_| {}
        if (std.fs.path.isAbsolute(clean)) break :blk clean;
        const cwd = std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch break :blk clean;
        defer gpa.free(cwd);
        const joined = std.fs.path.join(gpa, &.{ cwd, clean }) catch break :blk clean;
        abs_owned = joined;
        break :blk joined;
    };

    return switch (builtin.os.tag) {
        .linux => blk: {
            if (comptime builtin.abi == .android) break :blk false;
            if (pathToFileUriAlloc(gpa, abs_path)) |uri| {
                defer gpa.free(uri);
                if (portal_print.showItemsInFileManager(gpa, uri)) break :blk true;
            } else |_| {}
            const dir = std.fs.path.dirname(abs_path) orelse ".";
            break :blk proc.runDetached(gpa, &.{ "xdg-open", dir }, 500);
        },
        .macos => proc.runDetached(gpa, &.{ "open", "-R", abs_path }, 500),
        .windows => revealWindows(gpa, abs_path),
        else => false,
    };
}

fn revealWindows(gpa: std.mem.Allocator, abs_path: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return false;
    const cmd = windowsExplorerCmdAlloc(gpa, abs_path) catch return false;
    defer gpa.free(cmd);
    const wcmd = std.unicode.utf8ToUtf16LeAllocZ(gpa, cmd) catch return false;
    defer gpa.free(wcmd);
    const win32 = struct {
        const HANDLE = ?*anyopaque;
        const STARTUPINFOW = extern struct {
            cb: u32,
            lpReserved: ?[*:0]u16 = null,
            lpDesktop: ?[*:0]u16 = null,
            lpTitle: ?[*:0]u16 = null,
            dwX: u32 = 0,
            dwY: u32 = 0,
            dwXSize: u32 = 0,
            dwYSize: u32 = 0,
            dwXCountChars: u32 = 0,
            dwYCountChars: u32 = 0,
            dwFillAttribute: u32 = 0,
            dwFlags: u32 = 0,
            wShowWindow: u16 = 0,
            cbReserved2: u16 = 0,
            lpReserved2: ?*u8 = null,
            hStdInput: HANDLE = null,
            hStdOutput: HANDLE = null,
            hStdError: HANDLE = null,
        };
        const PROCESS_INFORMATION = extern struct { hProcess: HANDLE, hThread: HANDLE, dwProcessId: u32, dwThreadId: u32 };
        extern "kernel32" fn CreateProcessW(
            lpApplicationName: ?[*:0]const u16,
            lpCommandLine: ?[*:0]u16,
            lpProcessAttributes: ?*anyopaque,
            lpThreadAttributes: ?*anyopaque,
            bInheritHandles: i32,
            dwCreationFlags: u32,
            lpEnvironment: ?*anyopaque,
            lpCurrentDirectory: ?[*:0]const u16,
            lpStartupInfo: *const STARTUPINFOW,
            lpProcessInformation: *PROCESS_INFORMATION,
        ) callconv(.winapi) i32;
        extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;
    };
    var si: win32.STARTUPINFOW = .{ .cb = @sizeOf(win32.STARTUPINFOW) };
    var pi: win32.PROCESS_INFORMATION = undefined;
    const ok = win32.CreateProcessW(null, wcmd.ptr, null, null, 0, 0, null, null, &si, &pi) != 0;
    if (ok) {
        _ = win32.CloseHandle(pi.hThread);
        _ = win32.CloseHandle(pi.hProcess);
    }
    return ok;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "targetPathForReveal: archivi, pagine PDF, nomi con # e stream" {
    _ = decoder_abi;
    try testing.expectEqualStrings("/a/b/arch.zip", targetPathForReveal("/a/b/arch.zip#dir/voce.txt").?);
    try testing.expectEqualStrings("/a/b/doc.pdf", targetPathForReveal("/a/b/doc.pdf#12").?);
    // File il cui nome contiene `#` (non dopo un'estensione con frammenti) resta intatto.
    try testing.expectEqualStrings("/a/b/foto #1.png", targetPathForReveal("/a/b/foto #1.png").?);
    try testing.expect(targetPathForReveal("") == null);
    try testing.expect(targetPathForReveal("https://youtube.com/watch?v=12345678901") == null);
}

test "pathToFileUriAlloc: spazi, virgole, virgolette, accenti e #" {
    const gpa = testing.allocator;
    const uri = try pathToFileUriAlloc(gpa, "/home/u/caffè, \"test\" #1/file 2.txt");
    defer gpa.free(uri);
    try testing.expectEqualStrings("file:///home/u/caff%C3%A8%2C%20%22test%22%20%231/file%202.txt", uri);
}

test "windowsExplorerCmdAlloc: quoting /select con spazi, virgole, accenti e rifiuto virgolette" {
    const gpa = testing.allocator;
    const cmd = try windowsExplorerCmdAlloc(gpa, "C:/Users/caffè, #1/foto 2.png");
    defer gpa.free(cmd);
    try testing.expectEqualStrings("explorer.exe /select,\"C:\\Users\\caffè, #1\\foto 2.png\"", cmd);
    try testing.expectError(error.InvalidPath, windowsExplorerCmdAlloc(gpa, "C:\\bad\"name.txt"));
}
