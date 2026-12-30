//! Persistenza dell'elenco dei file e cartelle recenti (#88).
//!
//! File: `<diskcache.baseCacheDir>/recenti` (`~/.cache/zuer/recenti` su Unix,
//! `%LOCALAPPDATA%\zuer\recenti` su Windows), fuori da ogni sottocartella LRU.
//!
//! Formato binario a lunghezza esplicita:
//!   magic: "ZREC\x01" (5 byte)
//!   count: u16 little-endian (0..max_entries)
//!   ripetuto `count` volte:
//!     flags: u8  (bit 0 = is_dir; altri bit devono essere 0)
//!     len:   u32 little-endian (1..max_path_bytes)
//!     path:  [len]u8 (byte grezzi: regge `\n`, `\r`, `\0` e byte non UTF-8)
//!
//! Scrittura atomica con permessi 0600, tetto di lettura (`max_file_bytes`),
//! file rovinato → elenco vuoto. Prima di scrivere si rilegge da disco e si
//! unisce la lista, così due finestre aperte insieme non si cancellano le voci
//! a vicenda.

const std = @import("std");
const builtin = @import("builtin");
const diskcache = @import("diskcache.zig");
const decoder_mod = @import("decoder.zig");

pub const max_entries: usize = 12;
pub const max_file_bytes: usize = 256 * 1024;
pub const max_path_bytes: usize = 16 * 1024;

const magic = "ZREC\x01";
const flag_is_dir: u8 = 1;

pub const Entry = struct {
    path: []u8,
    is_dir: bool,
};

pub fn freeEntries(gpa: std.mem.Allocator, entries: []Entry) void {
    for (entries) |e| gpa.free(e.path);
    gpa.free(entries);
}

pub fn dupeEntries(gpa: std.mem.Allocator, entries: []const Entry) ![]Entry {
    const out = try gpa.alloc(Entry, entries.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |e| gpa.free(e.path);
        gpa.free(out);
    }
    while (n < entries.len) : (n += 1) {
        out[n] = .{ .path = try gpa.dupe(u8, entries[n].path), .is_dir = entries[n].is_dir };
    }
    return out;
}

/// Serializza al più `max_entries` voci nel formato binario `ZREC\x01`.
pub fn encode(gpa: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var valid: usize = 0;
    for (entries) |e| {
        if (e.path.len == 0 or e.path.len > max_path_bytes) continue;
        valid += 1;
        if (valid >= max_entries) break;
    }

    try out.appendSlice(gpa, magic);
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(valid))));

    var written: usize = 0;
    for (entries) |e| {
        if (e.path.len == 0 or e.path.len > max_path_bytes) continue;
        try out.append(gpa, if (e.is_dir) flag_is_dir else 0);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(e.path.len))));
        try out.appendSlice(gpa, e.path);
        written += 1;
        if (written >= valid) break;
    }
    return out.toOwnedSlice(gpa);
}

/// Decodifica un buffer `ZREC\x01`. Qualunque corruzione, troncamento, coda
/// spuria, count fuori limite o duplicato produce un elenco vuoto (mai errori
/// fatali o voci parziali).
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) []Entry {
    if (bytes.len < magic.len + 2 or bytes.len > max_file_bytes) return &.{};
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return &.{};
    var pos: usize = magic.len;
    const count = std.mem.readInt(u16, bytes[pos..][0..2], .little);
    pos += 2;
    if (count == 0) return if (pos == bytes.len) &.{} else &.{};
    if (count > max_entries) return &.{};

    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |e| gpa.free(e.path);
        list.deinit(gpa);
    }

    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (pos + 5 > bytes.len) {
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
            return &.{};
        }
        const flags = bytes[pos];
        pos += 1;
        if ((flags & ~flag_is_dir) != 0) {
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
            return &.{};
        }
        const plen = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        pos += 4;
        if (plen == 0 or plen > max_path_bytes or pos + plen > bytes.len) {
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
            return &.{};
        }
        const pslice = bytes[pos .. pos + plen];
        pos += plen;

        var dup = false;
        for (list.items) |ex| {
            if (std.mem.eql(u8, ex.path, pslice)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const copy = gpa.dupe(u8, pslice) catch {
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
            return &.{};
        };
        list.append(gpa, .{ .path = copy, .is_dir = (flags & flag_is_dir) != 0 }) catch {
            gpa.free(copy);
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
            return &.{};
        };
    }
    if (pos != bytes.len) {
        for (list.items) |e| gpa.free(e.path);
        list.deinit(gpa);
        return &.{};
    }
    return list.toOwnedSlice(gpa) catch {
        for (list.items) |e| gpa.free(e.path);
        list.deinit(gpa);
        return &.{};
    };
}

/// Legge e decodifica `path_z` con tetto di dimensione (`max_file_bytes`).
/// File assente, illeggibile, troppo grande o rovinato → elenco vuoto.
pub fn loadFromPath(gpa: std.mem.Allocator, path_z: [:0]const u8) []Entry {
    const h = diskcache.openRead(path_z) orelse return &.{};
    defer diskcache.closeH(h);
    const sz = diskcache.fileSize(h);
    if (sz <= 0 or sz > @as(i64, @intCast(max_file_bytes))) return &.{};
    const buf = gpa.alloc(u8, @intCast(sz)) catch return &.{};
    defer gpa.free(buf);
    if (!diskcache.readExact(h, buf, 0)) return &.{};
    return decode(gpa, buf);
}

/// Scrive `entries` su `path_z` in modo atomico con permessi `0600`.
pub fn saveToPath(gpa: std.mem.Allocator, path_z: [:0]const u8, entries: []const Entry) bool {
    const data = encode(gpa, entries) catch return false;
    defer gpa.free(data);
    var w = diskcache.AtomicWriter.beginMode(gpa, path_z, 0o600) orelse return false;
    w.write(data);
    return w.commit();
}

/// Rilegge `path_z`, inserisce `(item_path, is_dir)` in cima senza duplicati
/// fondendolo con le voci già salvate (fino a `max_entries`) e riscrive in modo
/// atomico con permessi 0600.
pub fn recordAt(gpa: std.mem.Allocator, path_z: [:0]const u8, item_path: []const u8, is_dir: bool) bool {
    if (item_path.len == 0 or item_path.len > max_path_bytes) return false;
    const prev = loadFromPath(gpa, path_z);
    defer freeEntries(gpa, prev);

    var merged: [max_entries]Entry = undefined;
    var n: usize = 0;
    merged[n] = .{ .path = @constCast(item_path), .is_dir = is_dir };
    n += 1;
    for (prev) |e| {
        if (n >= max_entries) break;
        if (std.mem.eql(u8, e.path, item_path)) continue;
        merged[n] = e;
        n += 1;
    }
    return saveToPath(gpa, path_z, merged[0..n]);
}

/// Rilegge `path_z`, toglie `item_path` (se presente) e riscrive in modo atomico.
pub fn removeAt(gpa: std.mem.Allocator, path_z: [:0]const u8, item_path: []const u8) bool {
    const prev = loadFromPath(gpa, path_z);
    defer freeEntries(gpa, prev);

    var kept: [max_entries]Entry = undefined;
    var n: usize = 0;
    for (prev) |e| {
        if (std.mem.eql(u8, e.path, item_path)) continue;
        if (n < max_entries) {
            kept[n] = e;
            n += 1;
        }
    }
    return saveToPath(gpa, path_z, kept[0..n]);
}

/// Percorso predefinito (`<diskcache.baseCacheDir>/recenti`), null-terminato.
pub fn defaultFilePath(gpa: std.mem.Allocator) ?[:0]u8 {
    const dir = diskcache.baseCacheDir(gpa) orelse return null;
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}{c}recenti", .{ dir, std.fs.path.sep }, 0) catch null;
}

/// Vero per indirizzi di rete (es. YouTube): mai registrati nei recenti.
pub fn isUrl(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "://") != null;
}

/// Normalizza un percorso da registrare: scarta URL e vuoti, toglie eventuali
/// frammenti (`arch.zip#voce` → `arch.zip`, `doc.pdf#3` → `doc.pdf`) e rende
/// assoluto il percorso se possibile (così resta apribile anche lanciando Zuer
/// dal menu applicazioni con cwd diversa). Il chiamante libera.
pub fn normalizePathAlloc(io: std.Io, gpa: std.mem.Allocator, raw_path: []const u8) ?[]u8 {
    if (raw_path.len == 0 or isUrl(raw_path)) return null;
    const clean = decoder_mod.stripFragment(raw_path);
    if (clean.len == 0 or isUrl(clean)) return null;
    // Risolvi il percorso reale se il file/cartella esiste; in caso contrario
    // (o se relativo non risolvibile) usa il percorso assoluto o quello pulito.
    if (std.Io.Dir.cwd().realPathFileAlloc(io, clean, gpa)) |rp| {
        // realPathFileAlloc in Zig 0.17 ritorna [:0]u8: converti in slice normale
        // con la stessa allocazione duplicando così `free` vede la lunghezza esatta.
        defer gpa.free(rp);
        return gpa.dupe(u8, rp) catch null;
    } else |_| {}
    if (std.fs.path.isAbsolute(clean)) {
        return gpa.dupe(u8, clean) catch null;
    }
    if (std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa)) |cwd| {
        defer gpa.free(cwd);
        return std.fs.path.resolve(gpa, &.{ cwd, clean }) catch (gpa.dupe(u8, clean) catch null);
    } else |_| {}
    return gpa.dupe(u8, clean) catch null;
}

var io_mutex: std.Io.Mutex = .init;

/// Carica i recenti dal file predefinito.
pub fn loadDefault(io: std.Io, gpa: std.mem.Allocator) []Entry {
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return &.{};
    defer gpa.free(p);
    return loadFromPath(gpa, p);
}

/// Registra un file o una cartella nel file predefinito (sincrono, ~0,2 ms).
pub fn recordDefault(io: std.Io, gpa: std.mem.Allocator, raw_path: []const u8, is_dir: bool) void {
    const norm = normalizePathAlloc(io, gpa, raw_path) orelse return;
    defer gpa.free(norm);
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return;
    defer gpa.free(p);
    _ = recordAt(gpa, p, norm, is_dir);
}

/// Rimuove un percorso (esatto) dal file predefinito.
pub fn removeDefault(io: std.Io, gpa: std.mem.Allocator, exact_path: []const u8) void {
    if (exact_path.len == 0) return;
    io_mutex.lockUncancelable(io);
    defer io_mutex.unlock(io);
    const p = defaultFilePath(gpa) orelse return;
    defer gpa.free(p);
    _ = removeAt(gpa, p, exact_path);
}

// ── Test unitari ────────────────────────────────────────────────────────────

const testing = std.testing;

test "recenti: round-trip, percorsi strani (a capo, non UTF-8, #) e tetto 12" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}/recenti", .{tmp.sub_path}, 0);
    defer gpa.free(path);

    const weird_nl = "/tmp/riga1\nriga2\r#ancora.txt";
    const weird_bin = "/tmp/nonutf8_\xff\xfe\x80_file.md";
    try testing.expect(recordAt(gpa, path, weird_nl, false));
    try testing.expect(recordAt(gpa, path, weird_bin, true));

    const got = loadFromPath(gpa, path);
    defer freeEntries(gpa, got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings(weird_bin, got[0].path);
    try testing.expect(got[0].is_dir);
    try testing.expectEqualStrings(weird_nl, got[1].path);
    try testing.expect(!got[1].is_dir);

    // Permessi 0600 su POSIX.
    if (comptime builtin.os.tag != .windows) {
        const st = try std.Io.Dir.cwd().statFile(testing.io, path, .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }

    // Inserisci 15 voci: restano le ultime 12, più recente in cima, senza duplicati.
    var i: usize = 0;
    while (i < 15) : (i += 1) {
        var b: [64]u8 = undefined;
        const p = try std.fmt.bufPrint(&b, "/file/n_{d}.txt", .{i});
        try testing.expect(recordAt(gpa, path, p, false));
    }
    // Riaprire un file già in lista lo riporta in cima senza duplicarlo.
    try testing.expect(recordAt(gpa, path, "/file/n_10.txt", false));
    const capped = loadFromPath(gpa, path);
    defer freeEntries(gpa, capped);
    try testing.expectEqual(@as(usize, max_entries), capped.len);
    try testing.expectEqualStrings("/file/n_10.txt", capped[0].path);
    try testing.expectEqualStrings("/file/n_14.txt", capped[1].path);
    for (capped[1..]) |e| try testing.expect(!std.mem.eql(u8, e.path, "/file/n_10.txt"));
}

test "recenti: file rovinato o troppo grande vale come elenco vuoto" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}/bad", .{tmp.sub_path}, 0);
    defer gpa.free(path);

    // 1) Magic sbagliato.
    {
        var w = diskcache.AtomicWriter.beginMode(gpa, path, 0o600).?;
        w.write("NONVALIDO");
        try testing.expect(w.commit());
        const e = loadFromPath(gpa, path);
        defer freeEntries(gpa, e);
        try testing.expectEqual(@as(usize, 0), e.len);
    }
    // 2) File troncato a metà voce.
    {
        const good = try encode(gpa, &.{.{ .path = @constCast("/a/b.txt"), .is_dir = false }});
        defer gpa.free(good);
        var w = diskcache.AtomicWriter.beginMode(gpa, path, 0o600).?;
        w.write(good[0 .. good.len - 2]);
        try testing.expect(w.commit());
        const e = loadFromPath(gpa, path);
        defer freeEntries(gpa, e);
        try testing.expectEqual(@as(usize, 0), e.len);
    }
    // 3) Byte spuri in coda.
    {
        const good = try encode(gpa, &.{.{ .path = @constCast("/a/b.txt"), .is_dir = false }});
        defer gpa.free(good);
        var w = diskcache.AtomicWriter.beginMode(gpa, path, 0o600).?;
        w.write(good);
        w.write("extra");
        try testing.expect(w.commit());
        const e = loadFromPath(gpa, path);
        defer freeEntries(gpa, e);
        try testing.expectEqual(@as(usize, 0), e.len);
    }
    // 4) File oltre max_file_bytes.
    {
        const huge = try gpa.alloc(u8, max_file_bytes + 64);
        defer gpa.free(huge);
        @memset(huge, 'A');
        var w = diskcache.AtomicWriter.beginMode(gpa, path, 0o600).?;
        w.write(huge);
        try testing.expect(w.commit());
        const e = loadFromPath(gpa, path);
        defer freeEntries(gpa, e);
        try testing.expectEqual(@as(usize, 0), e.len);
    }
}

test "recenti: unione fra due istanze senza cancellarsi a vicenda e rimozione" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(gpa, ".zig-cache/tmp/{s}/merge", .{tmp.sub_path}, 0);
    defer gpa.free(path);

    // Finestra A apre a.txt, finestra B apre b.txt, poi finestra A apre c.txt:
    // ogni salvataggio rilegge da disco, quindi b.txt non viene cancellato.
    try testing.expect(recordAt(gpa, path, "/dir/a.txt", false));
    try testing.expect(recordAt(gpa, path, "/dir/b.txt", false));
    try testing.expect(recordAt(gpa, path, "/dir/c.txt", false));

    const all = loadFromPath(gpa, path);
    defer freeEntries(gpa, all);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("/dir/c.txt", all[0].path);
    try testing.expectEqualStrings("/dir/b.txt", all[1].path);
    try testing.expectEqualStrings("/dir/a.txt", all[2].path);

    // Rimozione di una singola voce (tasto Canc).
    try testing.expect(removeAt(gpa, path, "/dir/b.txt"));
    const after = loadFromPath(gpa, path);
    defer freeEntries(gpa, after);
    try testing.expectEqual(@as(usize, 2), after.len);
    try testing.expectEqualStrings("/dir/c.txt", after[0].path);
    try testing.expectEqualStrings("/dir/a.txt", after[1].path);
}

test "recenti: frammenti rimossi e URL scartati" {
    const gpa = testing.allocator;
    try testing.expect(normalizePathAlloc(testing.io, gpa, "https://youtu.be/abc") == null);
    const p1 = normalizePathAlloc(testing.io, gpa, "/nonexistent/arch.zip#voce.txt").?;
    defer gpa.free(p1);
    try testing.expectEqualStrings("/nonexistent/arch.zip", p1);
    const p2 = normalizePathAlloc(testing.io, gpa, "/nonexistent/doc.pdf#12").?;
    defer gpa.free(p2);
    try testing.expectEqualStrings("/nonexistent/doc.pdf", p2);
}
