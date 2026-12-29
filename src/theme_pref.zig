//! Preferenza del tema grafico e rilevamento del tema di sistema (#86).
//!
//! Persistenza in `<diskcache.baseCacheDir>/tema` (scrittura atomica 0600):
//! conserva l'ultimo tema di sistema letto (`sys=dark|light`) e l'eventuale
//! scelta manuale dell'utente (`user=dark|light`).
//! - All'avvio `initialMode` legge il file in modo sincrono (<0,1 ms) e parte
//!   da `user orelse sys orelse .dark`, così la finestra nasce subito nel tema
//!   giusto senza lampeggiare da scuro a chiaro.
//! - Il rilevamento di sistema (`detectSystemTheme`) gira fuori dal thread
//!   finestra con scadenza breve:
//!   * Linux: `org.freedesktop.portal.Settings.Read` su
//!     `("org.freedesktop.appearance", "color-scheme")` tramite `dbus.zig`;
//!   * Windows: `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`
//!     valore `AppsUseLightTheme`;
//!   * macOS: aspetto effettivo dell'app (`NSApplication.effectiveAppearance`)
//!     o `NSUserDefaults` (`AppleInterfaceStyle`).
//! - Il tasto `t` passa all'altro tema: se coincide con quello del sistema
//!   cancella `user` e torna a seguire il sistema; altrimenti salva la scelta.

const std = @import("std");
const builtin = @import("builtin");
const diskcache = @import("diskcache.zig");
const ui_theme = @import("ui_theme.zig");
const dbus = if (builtin.os.tag == .linux) @import("dbus.zig") else struct {};

pub const Mode = ui_theme.Mode;

pub const Pref = struct {
    sys: ?Mode = null,
    user: ?Mode = null,

    pub fn effective(self: Pref) Mode {
        return self.user orelse self.sys orelse .dark;
    }
};

const max_file_bytes: usize = 512;

fn parseMode(s: []const u8) ?Mode {
    if (std.mem.eql(u8, s, "dark")) return .dark;
    if (std.mem.eql(u8, s, "light")) return .light;
    return null;
}

fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .dark => "dark",
        .light => "light",
    };
}

/// Decodifica il file `tema`. Byte sconosciuti o rovinati vengono ignorati.
pub fn decode(bytes: []const u8) Pref {
    var out: Pref = .{};
    if (bytes.len > max_file_bytes) return out;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trim(u8, line0, " \t\r");
        if (std.mem.startsWith(u8, line, "sys=")) {
            out.sys = parseMode(line["sys=".len..]);
        } else if (std.mem.startsWith(u8, line, "user=")) {
            out.user = parseMode(line["user=".len..]);
        }
    }
    return out;
}

/// Serializza `pref` nel buffer fornito.
pub fn encode(buf: []u8, pref: Pref) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (pref.sys) |s| w.print("sys={s}\n", .{modeName(s)}) catch {};
    if (pref.user) |u| w.print("user={s}\n", .{modeName(u)}) catch {};
    return buf[0..w.end];
}

pub fn defaultFilePath(gpa: std.mem.Allocator) ?[:0]u8 {
    const dir = diskcache.baseCacheDir(gpa) orelse return null;
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}{c}tema", .{ dir, std.fs.path.sep }, 0) catch null;
}

pub fn loadFromPath(gpa: std.mem.Allocator, path_z: [:0]const u8) Pref {
    const h = diskcache.openRead(path_z) orelse return .{};
    defer diskcache.closeH(h);
    const sz = diskcache.fileSize(h);
    if (sz <= 0 or sz > @as(i64, @intCast(max_file_bytes))) return .{};
    const buf = gpa.alloc(u8, @intCast(sz)) catch return .{};
    defer gpa.free(buf);
    if (!diskcache.readExact(h, buf, 0)) return .{};
    return decode(buf);
}

pub fn saveToPath(gpa: std.mem.Allocator, path_z: [:0]const u8, pref: Pref) bool {
    var buf: [64]u8 = undefined;
    const data = encode(&buf, pref);
    var w = diskcache.AtomicWriter.beginMode(gpa, path_z, 0o600) orelse return false;
    w.write(data);
    return w.commit();
}

/// Passa all'altro tema e aggiorna `path_z`: se il tema risultante coincide con
/// quello di sistema (`known_sys` o l'ultimo salvato, altrimenti `.dark`), toglie
/// la scelta manuale e torna a seguire il sistema; altrimenti salva la scelta.
pub fn toggleAt(gpa: std.mem.Allocator, path_z: [:0]const u8, cur: Mode, known_sys: ?Mode) struct { next: Mode, pref: Pref } {
    var pref = loadFromPath(gpa, path_z);
    const sys = known_sys orelse pref.sys orelse .dark;
    const next = cur.toggle();
    pref.sys = sys;
    pref.user = if (next == sys) null else next;
    _ = saveToPath(gpa, path_z, pref);
    return .{ .next = next, .pref = pref };
}

/// Aggiorna l'ultimo tema di sistema rilevato in `path_z` e restituisce il tema
/// effettivo da applicare (rispettando un'eventuale scelta manuale).
pub fn updateSystemAt(gpa: std.mem.Allocator, path_z: [:0]const u8, detected: Mode) struct { effective: Mode, pref: Pref } {
    var pref = loadFromPath(gpa, path_z);
    if (pref.sys != detected) {
        pref.sys = detected;
        _ = saveToPath(gpa, path_z, pref);
    }
    return .{ .effective = pref.effective(), .pref = pref };
}

var io_mutex: std.Io.Mutex = .init;

/// Tema iniziale sincrono all'avvio: legge il solo file locale `<cache>/tema`
/// (<0,1 ms) per evitare il lampeggio scuro → chiaro alla creazione finestra.
pub fn initialMode(io: std.Io, gpa: std.mem.Allocator) Mode {
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return .dark;
    defer gpa.free(p);
    return loadFromPath(gpa, p).effective();
}

pub fn toggleDefault(io: std.Io, gpa: std.mem.Allocator, cur: Mode, known_sys: ?Mode) Mode {
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return cur.toggle();
    defer gpa.free(p);
    return toggleAt(gpa, p, cur, known_sys).next;
}

pub fn recordSystemDefault(io: std.Io, gpa: std.mem.Allocator, detected: Mode) Mode {
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return detected;
    defer gpa.free(p);
    return updateSystemAt(gpa, p, detected).effective;
}

// ── Rilevamento del tema di sistema (fuori dal thread finestra) ──────────────

/// Decodifica la risposta `v` (o `v(v(u))` di `Settings.Read` / `v(u)` di
/// `Settings.ReadOne`) del portale `org.freedesktop.portal.Settings`.
/// Specifica xdg-desktop-portal: 1 = scuro, 2 = chiaro, 0 = nessuna preferenza.
pub fn parsePortalColorScheme(body: []const u8, body_sig: []const u8, big: bool) ?Mode {
    if (comptime builtin.os.tag != .linux) return null;
    if (!std.mem.eql(u8, body_sig, "v")) return null;
    var r: dbus.Reader = .{ .b = body, .pos = 0, .big = big };
    const s1 = r.sig() catch return null;
    const val: u32 = if (std.mem.eql(u8, s1, "u"))
        r.u32_() catch return null
    else if (std.mem.eql(u8, s1, "v")) blk: {
        const s2 = r.sig() catch return null;
        if (!std.mem.eql(u8, s2, "u")) return null;
        break :blk r.u32_() catch return null;
    } else return null;
    return switch (val) {
        2 => .light,
        0, 1 => .dark,
        else => null,
    };
}

/// Rileva la preferenza di tema del sistema operativo con scadenza breve.
/// Senza risposta (o su sistemi senza portale/chiave): `null` (il chiamante
/// lascia il tema scuro di default). Chiamare SEMPRE fuori dal thread finestra.
pub fn detectSystemTheme(gpa: std.mem.Allocator) ?Mode {
    switch (comptime builtin.os.tag) {
        .linux => return detectLinuxPortal(gpa),
        .windows => return detectWindowsRegistry(),
        .macos => return detectMacOsAppearance(),
        else => return null,
    }
}

fn detectLinuxPortal(gpa: std.mem.Allocator) ?Mode {
    if (comptime builtin.os.tag != .linux) return null;
    var bus = dbus.Bus.openWithTimeout(gpa, 500) catch return null;
    defer bus.deinit();

    var w: dbus.Writer = .{ .gpa = gpa };
    defer w.list.deinit(gpa);
    w.string("org.freedesktop.appearance") catch return null;
    w.string("color-scheme") catch return null;

    const serial = bus.call(.{
        .dest = "org.freedesktop.portal.Desktop",
        .path = "/org/freedesktop/portal/desktop",
        .iface = "org.freedesktop.portal.Settings",
        .member = "Read",
    }, "ss", w.list.items, null) catch return null;
    var reply = bus.waitReply(serial) catch return null;
    defer reply.deinit(gpa);
    return parsePortalColorScheme(reply.bytes[reply.body_start..], reply.body_sig, reply.big);
}

fn detectWindowsRegistry() ?Mode {
    if (comptime builtin.os.tag != .windows) return null;
    const advapi32 = struct {
        extern "advapi32" fn RegGetValueW(
            hkey: *anyopaque,
            subkey: [*:0]const u16,
            value: [*:0]const u16,
            flags: u32,
            out_type: ?*u32,
            data: ?*anyopaque,
            data_size: ?*u32,
        ) callconv(.winapi) u32;
    };
    const hkey_current_user: *anyopaque = @ptrFromInt(0x80000001);
    const rrf_rt_reg_dword: u32 = 0x00000010;
    const subkey = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const val_name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    var dword: u32 = 0;
    var size: u32 = @sizeOf(u32);
    const status = advapi32.RegGetValueW(hkey_current_user, subkey, val_name, rrf_rt_reg_dword, null, &dword, &size);
    if (status != 0) return null;
    return if (dword == 1) .light else .dark;
}

fn detectMacOsAppearance() ?Mode {
    if (comptime builtin.os.tag != .macos) return null;
    const objc = struct {
        const id = ?*anyopaque;
        const SEL = ?*anyopaque;
        extern "c" fn objc_getClass(name: [*:0]const u8) id;
        extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
        extern "c" fn objc_msgSend() void;

        fn send0(obj: id, s: [*:0]const u8) id {
            const f: *const fn (id, SEL) callconv(.c) id = @ptrCast(&objc_msgSend);
            return f(obj, sel_registerName(s));
        }
        fn send1(obj: id, s: [*:0]const u8, a: id) id {
            const f: *const fn (id, SEL, id) callconv(.c) id = @ptrCast(&objc_msgSend);
            return f(obj, sel_registerName(s), a);
        }
        fn sendResp(obj: id, s: [*:0]const u8) bool {
            const f: *const fn (id, SEL, SEL) callconv(.c) bool = @ptrCast(&objc_msgSend);
            return f(obj, sel_registerName("respondsToSelector:"), sel_registerName(s));
        }
        fn nsString(s: [*:0]const u8) id {
            const f: *const fn (id, SEL, [*:0]const u8) callconv(.c) id = @ptrCast(&objc_msgSend);
            return f(objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), s);
        }
        fn utf8(obj: id) ?[]const u8 {
            if (obj == null) return null;
            const f: *const fn (id, SEL) callconv(.c) ?[*:0]const u8 = @ptrCast(&objc_msgSend);
            const p = f(obj, sel_registerName("UTF8String")) orelse return null;
            return std.mem.span(p);
        }
    };
    const pool = objc.send0(objc.send0(objc.objc_getClass("NSAutoreleasePool"), "alloc"), "init");
    defer if (pool != null) {
        _ = objc.send0(pool, "drain");
    };

    // Preferisce `effectiveAppearance` dell'app (accuratezza anche in modalità Auto).
    if (objc.objc_getClass("NSApplication")) |app_cls| {
        if (objc.send0(app_cls, "sharedApplication")) |app| {
            if (objc.sendResp(app, "effectiveAppearance")) {
                if (objc.send0(app, "effectiveAppearance")) |ap| {
                    if (objc.utf8(objc.send0(ap, "name"))) |nm| {
                        if (std.mem.indexOf(u8, nm, "Dark") != null) return .dark;
                        if (nm.len > 0) return .light;
                    }
                }
            }
        }
    }
    // Fallback su NSUserDefaults (`AppleInterfaceStyle`: "Dark" se scuro, nil se chiaro).
    const ud_cls = objc.objc_getClass("NSUserDefaults") orelse return null;
    const ud = objc.send0(ud_cls, "standardUserDefaults") orelse return null;
    const style = objc.send1(ud, "stringForKey:", objc.nsString("AppleInterfaceStyle"));
    if (objc.utf8(style)) |s| {
        if (std.mem.eql(u8, s, "Dark")) return .dark;
    }
    return .light;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

test "encode/decode: persistenza, preferenze parziali e file rovinato" {
    var buf: [64]u8 = undefined;
    const s1 = encode(&buf, .{ .sys = .light, .user = .dark });
    const p1 = decode(s1);
    try std.testing.expectEqual(@as(?Mode, .light), p1.sys);
    try std.testing.expectEqual(@as(?Mode, .dark), p1.user);
    try std.testing.expectEqual(Mode.dark, p1.effective());

    const s2 = encode(&buf, .{ .sys = .light, .user = null });
    const p2 = decode(s2);
    try std.testing.expectEqual(@as(?Mode, .light), p2.sys);
    try std.testing.expectEqual(@as(?Mode, null), p2.user);
    try std.testing.expectEqual(Mode.light, p2.effective());

    const corrupt = decode("spazzatura\x00\xff\nsys=boh\nuser=999\n");
    try std.testing.expectEqual(@as(?Mode, null), corrupt.sys);
    try std.testing.expectEqual(@as(?Mode, null), corrupt.user);
    try std.testing.expectEqual(Mode.dark, corrupt.effective());
}

test "toggleAt: salva scelta manuale e la cancella quando torna a coincidere col sistema" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dir);
    const path_z = try std.fmt.allocPrintSentinel(gpa, "{s}{c}tema", .{ dir, std.fs.path.sep }, 0);
    defer gpa.free(path_z);

    // Sistema scuro → primo `t` passa a chiaro e salva `user=light`.
    const r1 = toggleAt(gpa, path_z, .dark, .dark);
    try std.testing.expectEqual(Mode.light, r1.next);
    try std.testing.expectEqual(@as(?Mode, .light), r1.pref.user);
    try std.testing.expectEqual(Mode.light, loadFromPath(gpa, path_z).effective());

    // Secondo `t` torna a scuro = sistema → cancella `user` (torna a seguire il sistema).
    const r2 = toggleAt(gpa, path_z, .light, .dark);
    try std.testing.expectEqual(Mode.dark, r2.next);
    try std.testing.expectEqual(@as(?Mode, null), r2.pref.user);
    try std.testing.expectEqual(@as(?Mode, null), loadFromPath(gpa, path_z).user);

    // Ora se il sistema diventa chiaro, `updateSystemAt` segue il sistema!
    const r3 = updateSystemAt(gpa, path_z, .light);
    try std.testing.expectEqual(Mode.light, r3.effective);
    try std.testing.expectEqual(Mode.light, loadFromPath(gpa, path_z).effective());
}

test "parsePortalColorScheme: decodifica v(v(u)) e v(u)" {
    if (comptime builtin.os.tag != .linux) return;
    const gpa = std.testing.allocator;
    // Risposta Settings.Read: variant che contiene variant che contiene u32(2) = light.
    var w: dbus.Writer = .{ .gpa = gpa };
    defer w.list.deinit(gpa);
    try w.signature("v");
    try w.signature("u");
    try w.uint(2);
    try std.testing.expectEqual(@as(?Mode, .light), parsePortalColorScheme(w.list.items, "v", false));

    // Risposta Settings.Read: u32(1) = dark.
    w.list.clearRetainingCapacity();
    try w.signature("v");
    try w.signature("u");
    try w.uint(1);
    try std.testing.expectEqual(@as(?Mode, .dark), parsePortalColorScheme(w.list.items, "v", false));

    // Risposta Settings.Read: u32(0) = nessuna preferenza → dark.
    w.list.clearRetainingCapacity();
    try w.signature("v");
    try w.signature("u");
    try w.uint(0);
    try std.testing.expectEqual(@as(?Mode, .dark), parsePortalColorScheme(w.list.items, "v", false));

    // Risposta diretta v(u) = light.
    w.list.clearRetainingCapacity();
    try w.signature("u");
    try w.uint(2);
    try std.testing.expectEqual(@as(?Mode, .light), parsePortalColorScheme(w.list.items, "v", false));

    // Firma errata → null.
    try std.testing.expectEqual(@as(?Mode, null), parsePortalColorScheme(w.list.items, "s", false));
}
