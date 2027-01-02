//! Decoder di archivi tar e tar.gz/tgz. Lavora dal PATH senza caricare il file:
//! itera solo gli header 512B con `std.tar.Iterator`. Per il tar NON compresso il
//! reader posizionale salta i dati di ogni entry con un seek (discard = avanzamento
//! della posizione, nessuna lettura) → listato istantaneo anche su archivi da GB.
//! Per tar.gz/tgz serve una passata di decompressione (nessun seek possibile nello
//! stream compresso), ma a memoria costante: si leggono gli header e si scartano i
//! dati. Il formato compresso è riconosciuto dai magic byte (0x1f 0x8b), non
//! dall'estensione, così anche un `.tar` gzippato viene gestito.
//!
//! Tutto il resto (7z, RAR, tar.xz/bz2/zst, ISO, CAB, CPIO, XAR/pkg, RPM, LHA) lo
//! elenca il `tar` di sistema quando è bsdtar (libarchive): `/usr/bin/tar` su
//! macOS, `System32\tar.exe` su Windows 10+, `bsdtar` su Linux se installato.
//! Si legge `bsdtar -tv`: elenca dagli header senza decomprimere i dati (un 7z
//! solido o una ISO da GB si aprono subito).

const std = @import("std");
const decoder = @import("decoder");
const Decoded = decoder.Decoded;

/// Oltre questa soglia il listato viene troncato: mantiene istantanea l'apertura
/// di archivi con moltissime voci (per tar.gz limita anche la decompressione).
const max_entries: usize = 10_000;

const builtin = @import("builtin");

pub fn decode(path: []const u8, io: std.Io, allocator: std.mem.Allocator) Decoded {
    const clean_path = decoder.stripFragment(path);
    return decodeTar(clean_path, io, allocator) catch |err| {
        const msg = decoder.allocTr(allocator, .{ .it = "Errore lettura archivio tar: {s}", .en = "Error reading tar archive: {s}" }, .{@errorName(err)}) catch "";
        return .{ .err = msg };
    };
}

fn decodeTar(path: []const u8, io: std.Io, allocator: std.mem.Allocator) !Decoded {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var rbuf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &rbuf);

    // Sniff dei magic byte: robusto rispetto all'estensione.
    var head: [263]u8 = @splat(0);
    const n_head = try file.readPositionalAll(io, &head, 0);
    const is_gzip = head[0] == 0x1f and head[1] == 0x8b;
    const is_ustar = n_head >= 262 and std.mem.eql(u8, head[257..262], "ustar");
    // tar.zst e tar.xz in processo (la std ha i decompressori): il bsdtar di macOS
    // è compilato senza zstd. Se il contenuto non è un tar (o la finestra zstd
    // supera 8 MiB) si ripiega comunque su bsdtar.
    if (std.mem.eql(u8, head[0..4], "\x28\xb5\x2f\xfd")) {
        const zstd = std.compress.zstd;
        const buf = try allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
        defer allocator.free(buf);
        var dec = zstd.Decompress.init(&reader.interface, buf, .{});
        return listFromTar(&dec.reader, allocator) catch listWithBsdtar(path, allocator);
    }
    if (std.mem.eql(u8, head[0..6], "\xfd7zXZ\x00")) {
        var dec = std.compress.xz.Decompress.init(&reader.interface, allocator, &.{}) catch
            return listWithBsdtar(path, allocator);
        defer dec.deinit();
        return listFromTar(&dec.reader, allocator) catch listWithBsdtar(path, allocator);
    }
    // Il tar v7 non ha la firma `ustar`: per quello conta l'estensione.
    if (!is_gzip and !is_ustar and !endsWithIgnoreCase(path, ".tar")) return listWithBsdtar(path, allocator);

    if (is_gzip) {
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var dec = std.compress.flate.Decompress.init(&reader.interface, .gzip, &window);
        return listFromTar(&dec.reader, allocator);
    }
    return listFromTar(&reader.interface, allocator);
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

extern "kernel32" fn GetSystemDirectoryA(buf: [*]u8, size: u32) callconv(.winapi) u32;

/// Elenco via bsdtar (vedi il commento del file). Stesse colonne del ramo tar.
fn listWithBsdtar(path: []const u8, allocator: std.mem.Allocator) !Decoded {
    var exe_buf: [260]u8 = undefined;
    const exe: []const u8 = switch (builtin.os.tag) {
        .macos => "/usr/bin/tar",
        // Percorso assoluto: col solo nome `CreateProcessW` cercherebbe prima nella
        // cartella dell'eseguibile e in quella corrente.
        .windows => blk: {
            const n = GetSystemDirectoryA(&exe_buf, exe_buf.len - 9);
            if (n == 0 or n >= exe_buf.len - 9) return error.BsdtarNotFound;
            @memcpy(exe_buf[n..][0..8], "\\tar.exe");
            break :blk exe_buf[0 .. n + 8];
        },
        else => "bsdtar",
    };
    var run = decoder.runCapture(allocator, &.{ exe, "-tvf", path }) catch |e| switch (e) {
        error.CommandNotFound => return .{ .err = try allocator.dupe(u8, if (builtin.abi == .android)
            decoder.tr(.{
                .it = "Questo formato d'archivio lo elenca bsdtar, che su Android non c'è",
                .en = "This archive format needs bsdtar, which Android does not have",
            })
        else if (builtin.os.tag == .linux)
            decoder.tr(.{
                .it = "Archivio non leggibile: serve bsdtar (pacchetto libarchive-tools o libarchive)",
                .en = "Cannot read the archive: bsdtar is required (package libarchive-tools or libarchive)",
            })
        else
            decoder.tr(.{
                .it = "Archivio non leggibile: tar di sistema (bsdtar) non trovato",
                .en = "Cannot read the archive: system tar (bsdtar) not found",
            })) },
        else => return e,
    };
    defer run.deinit(allocator);
    if (run.exit_code != 0 and run.stdout.len == 0)
        return .{ .err = try allocator.dupe(u8, decoder.tr(.{
            .it = "Formato d'archivio non supportato o archivio danneggiato (bsdtar)",
            .en = "Unsupported archive format or damaged archive (bsdtar)",
        })) };
    return listFromBsdtar(run.stdout, allocator);
}

/// Righe di `bsdtar -tv` → tabella. Formato fisso di bsdtar (stesso su macOS,
/// Windows e Linux, a ogni versione): modo, nlink, utente, gruppo, dimensione, tre
/// campi di data (in qualunque lingua: sono comunque tre parole), poi il nome fino a
/// fine riga, con ` -> destinazione` per i link simbolici.
fn listFromBsdtar(text: []const u8, allocator: std.mem.Allocator) !Decoded {
    var rows = std.ArrayList([][]const u8).empty;
    errdefer {
        for (rows.items) |row| freeRow(allocator, row);
        rows.deinit(allocator);
    }
    var total_size: u64 = 0;
    var count: u64 = 0;
    var truncated = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const e = parseBsdtarLine(line) orelse continue;
        if (e.name.len == 0 or std.mem.eql(u8, e.name, ".")) continue;
        total_size +|= e.size;
        count += 1;
        if (count > max_entries) {
            truncated = true;
            continue;
        }
        const name = try unescapeBsdtar(allocator, e.name);
        defer allocator.free(name);
        try rows.append(allocator, try makeRow(allocator, name, e.size, e.kind));
    }
    if (count == 0) return .{ .err = try allocator.dupe(u8, decoder.tr(.{ .it = "Archivio vuoto o non leggibile", .en = "Empty or unreadable archive" })) };
    var trunc_reason: []const u8 = &.{};
    errdefer if (trunc_reason.len > 0) allocator.free(trunc_reason);
    if (truncated) {
        trunc_reason = try decoder.allocTr(allocator, .{ .it = "mostrate {d} di {d} voci", .en = "showing {d} of {d} entries" }, .{ max_entries, count });
        const note = try makeRawRow(allocator, try allocator.dupe(u8, decoder.tr(.{ .it = "… elenco troncato", .en = "… list truncated" })), "", "");
        try rows.append(allocator, note);
    }
    {
        const label = try decoder.allocTrN(allocator, count, .{ .it = "TOTALE ({d} voce)", .en = "TOTAL ({d} entry)" }, .{ .it = "TOTALE ({d} voci)", .en = "TOTAL ({d} entries)" }, .{count});
        errdefer allocator.free(label);
        const size_str = try formatSize(allocator, total_size);
        errdefer allocator.free(size_str);
        try rows.append(allocator, try makeRawRow(allocator, label, size_str, ""));
    }
    var headers = try allocator.alloc([]const u8, 4);
    errdefer allocator.free(headers);
    headers[0] = try allocator.dupe(u8, decoder.tr(.{ .it = "Nome", .en = "Name" }));
    headers[1] = try allocator.dupe(u8, decoder.tr(.{ .it = "Dimensione", .en = "Size" }));
    headers[2] = try allocator.dupe(u8, decoder.tr(.{ .it = "Compressa", .en = "Compressed" }));
    headers[3] = try allocator.dupe(u8, decoder.tr(.{ .it = "Tipo", .en = "Type" }));
    return .{ .csv = .{ .headers = headers, .rows = try rows.toOwnedSlice(allocator), .truncated = trunc_reason, .summary_rows = if (truncated) 2 else 1 } };
}

const BsdtarEntry = struct { name: []const u8, size: u64, kind: []const u8 };

/// Una riga di `bsdtar -tv`; null se non ha la forma attesa (avvisi, righe vuote).
fn parseBsdtarLine(line: []const u8) ?BsdtarEntry {
    var pos: usize = 0;
    var fields: [8][]const u8 = undefined;
    for (&fields) |*f| {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) pos += 1;
        const start = pos;
        while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') pos += 1;
        if (pos == start) return null;
        f.* = line[start..pos];
    }
    const mode = fields[0];
    if (mode.len != 10) return null;
    const size = std.fmt.parseInt(u64, fields[4], 10) catch return null;
    if (pos >= line.len) return null;
    var name = line[pos + 1 ..]; // un solo spazio separa la data dal nome
    if (mode[0] == 'l') {
        if (std.mem.indexOf(u8, name, " -> ")) |arrow| name = name[0..arrow];
    }
    if (std.mem.startsWith(u8, name, "./")) name = name[2..];
    if (name.len > 1 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
    return .{
        .name = name,
        .size = size,
        .kind = switch (mode[0]) {
            'd' => decoder.tr(.{ .it = "cartella", .en = "folder" }),
            'l' => "link",
            else => "file",
        },
    };
}

/// bsdtar stampa `\\` per la barra rovescia e `\ooo` ottale per i byte che il locale
/// non sa stampare (un'app aperta dal Finder gira in locale C: ogni byte non ASCII).
fn unescapeBsdtar(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, s.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and isOctal(s, i + 1)) {
            const v = (@as(u16, s[i + 1] - '0') << 6) | (@as(u16, s[i + 2] - '0') << 3) | (s[i + 3] - '0');
            out.appendAssumeCapacity(@truncate(v));
            i += 3;
        } else if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\\') {
            out.appendAssumeCapacity('\\');
            i += 1;
        } else out.appendAssumeCapacity(s[i]);
    }
    return out.toOwnedSlice(allocator);
}

fn isOctal(s: []const u8, at: usize) bool {
    if (at + 3 > s.len) return false;
    for (s[at..][0..3]) |c| if (c < '0' or c > '7') return false;
    return true;
}

test "bsdtar -tv: tipi, dimensioni, nomi con spazi, link, escape, date localizzate" {
    const a = std.testing.allocator;
    const text =
        \\drwxr-xr-x  0 0      0           0 nov 11 12:13 ./
        \\lrwxrwxrwx  0 0      0           0 nov 11 12:13 ./link -> a b.txt
        \\-rw-r--r--  0 0      0           5 nov 11 12:13 ./a b.txt
        \\drwxr-xr-x  2 1000   1000        0 11 Nov 12:13 ./sotto/
        \\-rw-r--r--  1 fra    staff    2048 Jan  1  2024 sotto/caff\303\250 \\ x.bin
        \\bsdtar: avviso qualunque
        \\
    ;
    var d = try listFromBsdtar(text, a);
    defer d.deinit(a);
    const rows = d.csv.rows;
    try std.testing.expectEqual(@as(usize, 5), rows.len); // 4 voci + totale
    try std.testing.expectEqualStrings("link", rows[0][0]);
    try std.testing.expectEqualStrings("link", rows[0][3]);
    try std.testing.expectEqualStrings("a b.txt", rows[1][0]);
    try std.testing.expectEqualStrings("5 B", rows[1][1]);
    try std.testing.expectEqualStrings("sotto", rows[2][0]);
    try std.testing.expectEqualStrings("folder", rows[2][3]);
    try std.testing.expectEqualStrings("sotto/caffè \\ x.bin", rows[3][0]);
    try std.testing.expectEqualStrings("2.0 KiB", rows[3][1]);
    // Archivio intero: nessun motivo di troncamento.
    try std.testing.expectEqualStrings("", d.truncationReason());

    // Oltre max_entries: segnala troncamento strutturato.
    var big: std.Io.Writer.Allocating = .init(a);
    defer big.deinit();
    for (0..max_entries + 5) |k| {
        try big.writer.print("-rw-r--r--  0 0      0           1 Jan  1  2024 f{d}.txt\n", .{k});
    }
    var d2 = try listFromBsdtar(big.written(), a);
    defer d2.deinit(a);
    try std.testing.expect(d2.truncationReason().len > 0);
}

/// Itera gli header tar dallo stream `src` (file grezzo o output gzip) e produce
/// la tabella Nome/Dimensione/Compressa/Metodo.
fn listFromTar(src: *std.Io.Reader, allocator: std.mem.Allocator) !Decoded {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(src, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var rows = std.ArrayList([][]const u8).empty;
    errdefer {
        for (rows.items) |row| freeRow(allocator, row);
        rows.deinit(allocator);
    }

    var total_size: u64 = 0;
    var count: u64 = 0;
    var truncated = false;
    var hit_limit = false;

    while (true) {
        const entry = it.next() catch |err| {
            // Stream troncato/entry insolita: se abbiamo già voci mostriamo il
            // parziale, altrimenti propaghiamo l'errore.
            if (count == 0) return err;
            truncated = true;
            break;
        } orelse break;

        total_size +|= entry.size;

        if (count < max_entries) {
            const row = try makeRow(allocator, entry.name, entry.size, kindLabel(entry.kind));
            try rows.append(allocator, row);
        } else {
            // Superato il tetto: fermiamo la scansione per restare istantanei
            // (soprattutto su tar.gz, dove ogni entry costa decompressione).
            truncated = true;
            hit_limit = true;
            break;
        }
        count += 1;
    }

    var trunc_reason: []const u8 = &.{};
    errdefer if (trunc_reason.len > 0) allocator.free(trunc_reason);
    if (truncated) {
        trunc_reason = if (hit_limit)
            try decoder.allocTr(allocator, .{ .it = "mostrate le prime {d} voci", .en = "showing the first {d} entries" }, .{max_entries})
        else
            try allocator.dupe(u8, decoder.tr(.{ .it = "archivio troncato", .en = "truncated archive" }));
        const note = try makeRawRow(allocator, try allocator.dupe(u8, decoder.tr(.{ .it = "… elenco troncato", .en = "… list truncated" })), "", "");
        try rows.append(allocator, note);
    }

    {
        const label = if (truncated)
            try decoder.allocTr(allocator, .{ .it = "TOTALE (≥ {d} voci)", .en = "TOTAL (≥ {d} entries)" }, .{count})
        else
            try decoder.allocTrN(allocator, count, .{ .it = "TOTALE ({d} voce)", .en = "TOTAL ({d} entry)" }, .{ .it = "TOTALE ({d} voci)", .en = "TOTAL ({d} entries)" }, .{count});
        errdefer allocator.free(label);
        const size_str = try formatSize(allocator, total_size);
        errdefer allocator.free(size_str);
        const row = try makeRawRow(allocator, label, size_str, "");
        try rows.append(allocator, row);
    }

    var headers = try allocator.alloc([]const u8, 4);
    errdefer allocator.free(headers);
    headers[0] = try allocator.dupe(u8, decoder.tr(.{ .it = "Nome", .en = "Name" }));
    headers[1] = try allocator.dupe(u8, decoder.tr(.{ .it = "Dimensione", .en = "Size" }));
    headers[2] = try allocator.dupe(u8, decoder.tr(.{ .it = "Compressa", .en = "Compressed" }));
    headers[3] = try allocator.dupe(u8, decoder.tr(.{ .it = "Tipo", .en = "Type" }));

    return .{ .csv = .{
        .headers = headers,
        .rows = try rows.toOwnedSlice(allocator),
        .truncated = trunc_reason,
        .summary_rows = if (truncated) 2 else 1,
    } };
}

fn kindLabel(k: std.tar.FileKind) []const u8 {
    return switch (k) {
        .directory => decoder.tr(.{ .it = "cartella", .en = "folder" }),
        .sym_link => "link",
        .file => "file",
    };
}

/// Riga di una entry: Nome, Dimensione, Compressa ("—": il tar non comprime per
/// entry), Tipo.
fn makeRow(allocator: std.mem.Allocator, name: []const u8, size: u64, kind: []const u8) ![][]const u8 {
    const size_str = try formatSize(allocator, size);
    errdefer allocator.free(size_str);
    const name_dup = try allocator.dupe(u8, name);
    errdefer allocator.free(name_dup);
    const dash = try allocator.dupe(u8, "—");
    errdefer allocator.free(dash);
    const kind_dup = try allocator.dupe(u8, kind);
    errdefer allocator.free(kind_dup);

    const row = try allocator.alloc([]const u8, 4);
    row[0] = name_dup;
    row[1] = size_str;
    row[2] = dash;
    row[3] = kind_dup;
    return row;
}

/// Riga con celle già formattate; `label` è adottato (non duplicato).
fn makeRawRow(allocator: std.mem.Allocator, label: []const u8, c1: []const u8, c3: []const u8) ![][]const u8 {
    const d1 = if (c1.len == 0) try allocator.dupe(u8, "") else c1;
    errdefer if (c1.len == 0) allocator.free(d1);
    const d2 = try allocator.dupe(u8, "");
    errdefer allocator.free(d2);
    const d3 = try allocator.dupe(u8, c3);
    errdefer allocator.free(d3);

    const row = try allocator.alloc([]const u8, 4);
    row[0] = label;
    row[1] = d1;
    row[2] = d2;
    row[3] = d3;
    return row;
}

fn freeRow(allocator: std.mem.Allocator, row: [][]const u8) void {
    for (row) |cell| allocator.free(cell);
    allocator.free(row);
}

fn formatSize(allocator: std.mem.Allocator, n: u64) ![]const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    while (v >= 1024.0 and u < units.len - 1) : (u += 1) v /= 1024.0;
    if (u == 0) return std.fmt.allocPrint(allocator, "{d} B", .{n});
    return std.fmt.allocPrint(allocator, "{d:.1} {s}", .{ v, units[u] });
}

/// Le ultime voci della sua lista passano da bsdtar (vedi il commento del file).
pub const plugin_name = "tar";

/// Come archive.zig: si legge dal path in streaming, nessun byte caricato dall'host.
pub const plugin_content_prefix: usize = 0;

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    // Per contratto il plugin libera comunque `content` (qui vuoto).
    req.allocator.free(req.content);
    return decode(req.path, req.io, req.allocator);
}

comptime {
    decoder.exportPlugin(@This());
}
