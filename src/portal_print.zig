//! Dialogo di stampa del desktop (Linux) via xdg-desktop-portal
//! (`org.freedesktop.portal.Print`) e «Mostra nella cartella» via
//! `org.freedesktop.FileManager1.ShowItems`.
//!
//! Due passi per la stampa, ciascuno con la risposta che arriva come segnale
//! `org.freedesktop.portal.Request.Response` sull'oggetto della richiesta:
//! 1. `PreparePrint` apre il dialogo e restituisce un `token`;
//! 2. `Print` riceve il PDF come file descriptor (SCM_RIGHTS) e quel `token`:
//!    il backend lo stampa con le impostazioni scelte.
//!
//! Il trasporto D-Bus condiviso sta in `dbus.zig`. Tutto è bloccante e va
//! chiamato fuori dal thread finestra.

const std = @import("std");
const dbus = @import("dbus.zig");

pub const Error = dbus.Error;
pub const Outcome = enum { ok, cancelled };

const portal_dest = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const print_iface = "org.freedesktop.portal.Print";

/// Sessione di stampa col portale: la connessione resta aperta tra il dialogo
/// (`prepare`) e l'invio (`print`), che deve riusare il `token`.
pub const Session = struct {
    bus: dbus.Bus,
    token: u32 = 0,
    seq: u32 = 0,

    pub fn open(gpa: std.mem.Allocator) Error!Session {
        return .{ .bus = try dbus.Bus.open(gpa) };
    }

    pub fn deinit(self: *Session) void {
        self.bus.deinit();
    }

    /// Mostra il dialogo di stampa del desktop. Ritorna quando l'utente ha
    /// scelto (`.ok`) o annullato. `error.Unavailable` se il portale non offre
    /// la stampa: il chiamante ripiega sulla stampa diretta.
    pub fn prepare(self: *Session, title: []const u8, accept_label: []const u8) Error!Outcome {
        const gpa = self.bus.gpa;
        var tok_buf: [32]u8 = undefined;
        const handle_token = self.nextToken(&tok_buf);
        var path_buf: [256]u8 = undefined;
        const handle = try self.bus.requestPath(&path_buf, handle_token);
        try self.bus.addMatch(handle);

        var w: dbus.Writer = .{ .gpa = gpa };
        defer w.list.deinit(gpa);
        try w.string(""); // parent_window: nessun handle esportato
        try w.string(title);
        const settings = try w.beginArray(8);
        w.endArray(settings);
        const page_setup = try w.beginArray(8);
        w.endArray(page_setup);
        const opts = try w.beginArray(8);
        try w.entry("handle_token", "s", handle_token);
        try w.entry("modal", "b", true);
        try w.entry("accept_label", "s", accept_label);
        w.endArray(opts);
        const serial = try self.bus.call(.{ .dest = portal_dest, .path = portal_path, .iface = print_iface, .member = "PreparePrint" }, "ssa{sv}a{sv}a{sv}", w.list.items, null);
        var reply = try self.bus.waitReply(serial);
        reply.deinit(gpa);

        const res = try self.bus.waitResponse(handle);
        return switch (res.code) {
            0 => blk: {
                self.token = res.token orelse return error.Failed;
                break :blk .ok;
            },
            1 => .cancelled,
            else => error.Failed,
        };
    }

    /// Manda il PDF aperto in `fd` alla stampante scelta in `prepare`.
    pub fn print(self: *Session, title: []const u8, fd: c_int) Error!Outcome {
        const gpa = self.bus.gpa;
        var tok_buf: [32]u8 = undefined;
        const handle_token = self.nextToken(&tok_buf);
        var path_buf: [256]u8 = undefined;
        const handle = try self.bus.requestPath(&path_buf, handle_token);
        try self.bus.addMatch(handle);

        var w: dbus.Writer = .{ .gpa = gpa };
        defer w.list.deinit(gpa);
        try w.string("");
        try w.string(title);
        try w.uint(0); // fd: indice 0 tra quelli allegati al messaggio
        const opts = try w.beginArray(8);
        try w.entry("handle_token", "s", handle_token);
        try w.entry("modal", "b", true);
        try w.entry("token", "u", self.token);
        w.endArray(opts);
        const serial = try self.bus.call(.{ .dest = portal_dest, .path = portal_path, .iface = print_iface, .member = "Print" }, "ssha{sv}", w.list.items, fd);
        var reply = try self.bus.waitReply(serial);
        reply.deinit(gpa);

        const res = try self.bus.waitResponse(handle);
        return switch (res.code) {
            0 => .ok,
            1 => .cancelled,
            else => error.Failed,
        };
    }

    fn nextToken(self: *Session, buf: []u8) []const u8 {
        self.seq += 1;
        return std.fmt.bufPrint(buf, "zuer_print_{d}_{d}", .{ std.c.getpid(), self.seq }) catch unreachable;
    }
};

/// Mostra `file_uri` (`file://…` percent-encoded) nel file manager di sistema
/// su Linux tramite `org.freedesktop.FileManager1.ShowItems`. Ritorna `true` se
/// il servizio ha risposto senza errore (altrimenti il chiamante ripiega su
/// `xdg-open` sulla cartella). Da chiamare fuori dal thread finestra.
pub fn showItemsInFileManager(gpa: std.mem.Allocator, file_uri: []const u8) bool {
    var bus = dbus.Bus.open(gpa) catch return false;
    defer bus.deinit();

    var w: dbus.Writer = .{ .gpa = gpa };
    defer w.list.deinit(gpa);
    const arr = w.beginArray(4) catch return false;
    w.string(file_uri) catch return false;
    w.endArray(arr);
    w.string("") catch return false; // startup_id

    const serial = bus.call(.{
        .dest = "org.freedesktop.FileManager1",
        .path = "/org/freedesktop/FileManager1",
        .iface = "org.freedesktop.FileManager1",
        .member = "ShowItems",
    }, "ass", w.list.items, null) catch return false;
    var reply = bus.waitReply(serial) catch return false;
    reply.deinit(gpa);
    return true;
}
