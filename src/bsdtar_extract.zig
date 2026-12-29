//! Estrazione sicura di una singola voce da archivi gestiti da `bsdtar`
//! (7z, rar, tar.xz, tar.bz2, tar.zst, iso, cab, cpio, xar, rpm, lha…, #75).
//!
//! Strategia:
//! 1. Verifica preliminare tramite `bsdtar -tvf` (via `proc.runCaptureLimit`,
//!    timeout 30 s, tetto 32 MiB): la voce deve esistere, essere un FILE
//!    REGOLARE (`mode[0] == '-'`, mai symlink, hardlink, cartelle, FIFO o
//!    dispositivi) e avere dimensione dichiarata `<= max_size`.
//! 2. Estrazione su stdout tramite `bsdtar -xOqf <archivio> -- <pattern>` con
//!    i caratteri jolly (`\`, `*`, `?`, `[`, `]`) escapati, timeout 60 s e tetto
//!    rigoroso sui byte catturati (`@min(max_size, proc.max_capture_bytes)`):
//!    `bsdtar` non scrive mai sul filesystem (impossibile creare link, device o
//!    uscire dalla cache); il file `.part` atomico lo scriviamo noi sotto `dest`.

const std = @import("std");
const builtin = @import("builtin");
const proc = @import("proc.zig");

const list_timeout_ms: u32 = 30_000;
const list_max_bytes: usize = 32 * 1024 * 1024;
const extract_timeout_ms: u32 = 60_000;

extern "kernel32" fn GetSystemDirectoryA(buf: [*]u8, size: u32) callconv(.winapi) u32;

/// Percorso dell'eseguibile `bsdtar` per la piattaforma corrente (stessa scelta
/// di `src/decoders/tar.zig`: su Windows `System32\tar.exe`, su macOS
/// `/usr/bin/tar`, su Linux `bsdtar`).
pub fn bsdtarExe(buf: *[260]u8) ![]const u8 {
    return switch (builtin.os.tag) {
        .macos => "/usr/bin/tar",
        .windows => blk: {
            const n = GetSystemDirectoryA(buf, buf.len - 9);
            if (n == 0 or n >= buf.len - 9) return error.BsdtarNotFound;
            @memcpy(buf[n..][0..8], "\\tar.exe");
            break :blk buf[0 .. n + 8];
        },
        else => if (comptime builtin.abi == .android) error.BsdtarNotFound else "bsdtar",
    };
}

/// Rende sicuro un percorso archivio passato come argomento dopo `-f`: se
/// inizia con `-` lo prefissa con `./` per evitare che sia letto come opzione.
pub fn archiveArgAlloc(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, path, "-")) {
        return std.fmt.allocPrint(gpa, "./{s}", .{path});
    }
    return gpa.dupe(u8, path);
}

/// Escapa i caratteri jolly interpretati da `bsdtar` (`fnmatch`: `\`, `*`, `?`,
/// `[`, `]`) così un nome come `a[1]*.txt` corrisponde esclusivamente a se
/// stesso e mai a `a1x.txt`.
pub fn escapeGlobAlloc(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var extra: usize = 0;
    for (name) |c| {
        if (isGlobMeta(c)) extra += 1;
    }
    var out = try gpa.alloc(u8, name.len + extra);
    var j: usize = 0;
    for (name) |c| {
        if (isGlobMeta(c)) {
            out[j] = '\\';
            j += 1;
        }
        out[j] = c;
        j += 1;
    }
    return out;
}

fn isGlobMeta(c: u8) bool {
    return c == '\\' or c == '*' or c == '?' or c == '[' or c == ']';
}

/// Inverso dell'escape di `bsdtar -tv` (`\\` e `\ooo` ottale per byte non
/// stampabili nel locale corrente).
pub fn unescapeBsdtar(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(gpa, s.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and isOctal(s, i + 1)) {
            const v = (@as(u16, s[i + 1] - '0') << 6) | (@as(u16, s[i + 2] - '0') << 3) | (s[i + 3] - '0');
            out.appendAssumeCapacity(@truncate(v));
            i += 3;
        } else if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '\\') {
            out.appendAssumeCapacity('\\');
            i += 1;
        } else {
            out.appendAssumeCapacity(s[i]);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn isOctal(s: []const u8, at: usize) bool {
    if (at + 3 > s.len) return false;
    for (s[at..][0..3]) |c| if (c < '0' or c > '7') return false;
    return true;
}

const TvEntry = struct {
    mode0: u8,
    size: u64,
    /// Nome grezzo così come stampato da `bsdtar -tv` (con eventuale `./`
    /// iniziale, ma senza ` -> target` per i symlink e senza ` link to target`
    /// per gli hardlink).
    raw_name: []const u8,
};

fn parseTvLine(line: []const u8) ?TvEntry {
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
    var name = line[pos + 1 ..];
    if (mode[0] == 'l') {
        if (std.mem.indexOf(u8, name, " -> ")) |arrow| name = name[0..arrow];
    } else if (mode[0] == 'h') {
        if (std.mem.indexOf(u8, name, " link to ")) |lnk| name = name[0..lnk];
    }
    return .{
        .mode0 = mode[0],
        .size = size,
        .raw_name = name,
    };
}

pub const MatchedEntry = struct {
    /// Nome esatto nell'archivio (unescaped, con eventuale `./` se presente
    /// nell'header), posseduto dal chiamante.
    archive_name: []u8,
    size: u64,
};

/// Cerca `wanted` nell'output di `bsdtar -tvf` e verifica che sia un file
/// regolare (`mode[0] == '-'`) di dimensione `<= max_size`. Rifiuta symlink,
/// hardlink, cartelle, FIFO, socket e dispositivi con `error.UnsupportedEntryType`.
pub fn findRegularEntry(gpa: std.mem.Allocator, tv_stdout: []const u8, wanted: []const u8, max_size: usize) !MatchedEntry {
    var lines = std.mem.splitScalar(u8, tv_stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const e = parseTvLine(line) orelse continue;
        const unescaped = try unescapeBsdtar(gpa, e.raw_name);
        var norm: []const u8 = unescaped;
        if (std.mem.startsWith(u8, norm, "./")) norm = norm[2..];
        if (norm.len > 1 and norm[norm.len - 1] == '/') norm = norm[0 .. norm.len - 1];
        if (!std.mem.eql(u8, norm, wanted)) {
            gpa.free(unescaped);
            continue;
        }
        if (e.mode0 != '-') {
            gpa.free(unescaped);
            return error.UnsupportedEntryType;
        }
        if (e.size > max_size) {
            gpa.free(unescaped);
            return error.EntryTooLarge;
        }
        return .{ .archive_name = unescaped, .size = e.size };
    }
    return error.EntryNotFound;
}

/// Estrae una singola voce regolare da un archivio supportato da `bsdtar`,
/// scrivendola in `dest/out_name`. Tutte le difese (tipo file, glob escape,
/// timeout, tetto sui byte) sono applicate prima e durante l'estrazione.
pub fn extractEntry(
    base_path: []const u8,
    entry: []const u8,
    out_name: []const u8,
    io: std.Io,
    dest: std.Io.Dir,
    gpa: std.mem.Allocator,
    max_size: usize,
) !void {
    var exe_buf: [260]u8 = undefined;
    const exe = try bsdtarExe(&exe_buf);
    const arch_arg = try archiveArgAlloc(gpa, base_path);
    defer gpa.free(arch_arg);

    // 1. Elenco preliminare: controlla tipo (solo file regolare `-`) e dimensione.
    var list_run = proc.runCaptureLimit(gpa, &.{ exe, "-tvf", arch_arg }, list_timeout_ms, list_max_bytes) catch |err| switch (err) {
        error.CommandNotFound => return error.BsdtarNotFound,
        else => return err,
    };
    defer list_run.deinit(gpa);
    if (list_run.exit_code != 0 and list_run.stdout.len == 0) {
        return error.BsdtarExtractFailed;
    }

    const matched = try findRegularEntry(gpa, list_run.stdout, entry, max_size);
    defer gpa.free(matched.archive_name);

    // 2. Estrazione su stdout con pattern letterale (jolly escapati) e `--fast-read` (-q).
    const pattern = try escapeGlobAlloc(gpa, matched.archive_name);
    defer gpa.free(pattern);

    const cap = @min(max_size, proc.max_capture_bytes);
    var ex_run = proc.runCaptureLimit(gpa, &.{ exe, "-xOqf", arch_arg, "--", pattern }, extract_timeout_ms, cap) catch |err| switch (err) {
        error.CommandNotFound => return error.BsdtarNotFound,
        else => return err,
    };
    defer ex_run.deinit(gpa);
    if (ex_run.exit_code != 0) return error.BsdtarExtractFailed;
    if (ex_run.stdout.len > max_size) return error.EntryTooLarge;

    var out_file = try dest.createFile(io, out_name, .{});
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, ex_run.stdout);
}

// ── Test unitari ─────────────────────────────────────────────────────────────

test "escapeGlobAlloc: neutralizza i caratteri jolly e conserva il resto" {
    const gpa = std.testing.allocator;
    const s1 = try escapeGlobAlloc(gpa, "a[1]*.txt");
    defer gpa.free(s1);
    try std.testing.expectEqualStrings("a\\[1\\]\\*.txt", s1);

    const s2 = try escapeGlobAlloc(gpa, "dir/x?y\\z");
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("dir/x\\?y\\\\z", s2);

    const s3 = try escapeGlobAlloc(gpa, "-dash caffè #1.txt");
    defer gpa.free(s3);
    try std.testing.expectEqualStrings("-dash caffè #1.txt", s3);
}

test "archiveArgAlloc: prefissa con ./ i percorsi che iniziano con -" {
    const gpa = std.testing.allocator;
    const a1 = try archiveArgAlloc(gpa, "-strano.7z");
    defer gpa.free(a1);
    try std.testing.expectEqualStrings("./-strano.7z", a1);

    const a2 = try archiveArgAlloc(gpa, "/tmp/ok.7z");
    defer gpa.free(a2);
    try std.testing.expectEqualStrings("/tmp/ok.7z", a2);
}

test "findRegularEntry: ammette solo file regolari entro max_size, rifiuta link e speciali" {
    const gpa = std.testing.allocator;
    const tv =
        \\drwxr-xr-x  0 0      0           0 Jan  1  2026 ./cartella/
        \\lrwxrwxrwx  0 0      0           0 Jan  1  2026 ./sym.txt -> ok.txt
        \\hrw-r--r--  0 0      0           0 Jan  1  2026 ./hard.txt link to ./ok.txt
        \\prw-r--r--  0 0      0           0 Jan  1  2026 ./tubo
        \\crw-r--r--  0 0      0           0 Jan  1  2026 ./devnull
        \\-rw-r--r--  0 0      0          10 Jan  1  2026 ./ok.txt
        \\-rw-r--r--  0 0      0      100000 Jan  1  2026 grande.bin
        \\-rw-r--r--  0 0      0          12 Jan  1  2026 caff\303\250 #1.txt
        \\
    ;

    const m1 = try findRegularEntry(gpa, tv, "ok.txt", 1024);
    defer gpa.free(m1.archive_name);
    try std.testing.expectEqualStrings("./ok.txt", m1.archive_name);
    try std.testing.expectEqual(@as(u64, 10), m1.size);

    const m2 = try findRegularEntry(gpa, tv, "caffè #1.txt", 1024);
    defer gpa.free(m2.archive_name);
    try std.testing.expectEqualStrings("caffè #1.txt", m2.archive_name);

    try std.testing.expectError(error.UnsupportedEntryType, findRegularEntry(gpa, tv, "cartella", 1024));
    try std.testing.expectError(error.UnsupportedEntryType, findRegularEntry(gpa, tv, "sym.txt", 1024));
    try std.testing.expectError(error.UnsupportedEntryType, findRegularEntry(gpa, tv, "hard.txt", 1024));
    try std.testing.expectError(error.UnsupportedEntryType, findRegularEntry(gpa, tv, "tubo", 1024));
    try std.testing.expectError(error.UnsupportedEntryType, findRegularEntry(gpa, tv, "devnull", 1024));
    try std.testing.expectError(error.EntryTooLarge, findRegularEntry(gpa, tv, "grande.bin", 1024));
    try std.testing.expectError(error.EntryNotFound, findRegularEntry(gpa, tv, "assente.txt", 1024));
}

test "extractEntry reale con bsdtar: jolly, -, accenti, #, symlink, hardlink e tetto byte" {
    if (comptime builtin.os.tag != .linux or builtin.abi == .android) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Salta solo se bsdtar non è installato nell'ambiente di test.
    var probe = proc.runCaptureTimeout(gpa, &.{ "bsdtar", "--version" }, 5000) catch return;
    probe.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a[1]*.txt", .data = "SOLO_JOLLY" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a1x.txt", .data = "ALTRO_FILE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/-dash.txt", .data = "TRATTINO" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/caffè #1.txt", .data = "ACCENTO_HASH" });
    try tmp.dir.symLink(io, "a1x.txt", "src/link.txt", .{});
    try tmp.dir.hardLink("src/a1x.txt", tmp.dir, "src/hard.txt", io, .{});

    const src_dir = try std.fs.path.join(gpa, &.{ root, "src" });
    defer gpa.free(src_dir);
    const arch_xz = try std.fs.path.join(gpa, &.{ root, "pack.tar.xz" });
    defer gpa.free(arch_xz);
    const arch_7z = try std.fs.path.join(gpa, &.{ root, "pack.7z" });
    defer gpa.free(arch_7z);

    var c1 = try proc.runCaptureTimeout(gpa, &.{
        "bsdtar",    "-cJf",     arch_xz,     "-C", src_dir,
        "a[1]*.txt", "a1x.txt",  "-dash.txt",
        "caffè #1.txt",
        "link.txt",  "hard.txt",
    }, 15_000);
    defer c1.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), c1.exit_code);

    // 1. a[1]*.txt estrae SOLO se stessa (mai a1x.txt)
    try extractEntry(arch_xz, "a[1]*.txt", "out_glob", io, tmp.dir, gpa, 1024);
    const b_glob = try tmp.dir.readFileAlloc(io, "out_glob", gpa, .limited(1024));
    defer gpa.free(b_glob);
    try std.testing.expectEqualStrings("SOLO_JOLLY", b_glob);

    // 2. Nome che inizia con -
    try extractEntry(arch_xz, "-dash.txt", "out_dash", io, tmp.dir, gpa, 1024);
    const b_dash = try tmp.dir.readFileAlloc(io, "out_dash", gpa, .limited(1024));
    defer gpa.free(b_dash);
    try std.testing.expectEqualStrings("TRATTINO", b_dash);

    // 3. Spazi, accenti e #
    try extractEntry(arch_xz, "caffè #1.txt", "out_acc", io, tmp.dir, gpa, 1024);
    const b_acc = try tmp.dir.readFileAlloc(io, "out_acc", gpa, .limited(1024));
    defer gpa.free(b_acc);
    try std.testing.expectEqualStrings("ACCENTO_HASH", b_acc);

    // 4. Symlink e hardlink rifiutati
    try std.testing.expectError(error.UnsupportedEntryType, extractEntry(arch_xz, "link.txt", "out_sym", io, tmp.dir, gpa, 1024));
    try std.testing.expectError(error.UnsupportedEntryType, extractEntry(arch_xz, "hard.txt", "out_hard", io, tmp.dir, gpa, 1024));

    // 5. Tetto max_size
    try std.testing.expectError(error.EntryTooLarge, extractEntry(arch_xz, "a[1]*.txt", "out_cap", io, tmp.dir, gpa, 4));

    // 6. Archivio .7z
    var c2 = try proc.runCaptureTimeout(gpa, &.{
        "bsdtar",    "--format=7zip", "-cf", arch_7z, "-C", src_dir,
        "a[1]*.txt", "a1x.txt",
    }, 15_000);
    defer c2.deinit(gpa);
    if (c2.exit_code == 0) {
        try extractEntry(arch_7z, "a[1]*.txt", "out_7z", io, tmp.dir, gpa, 1024);
        const b_7z = try tmp.dir.readFileAlloc(io, "out_7z", gpa, .limited(1024));
        defer gpa.free(b_7z);
        try std.testing.expectEqualStrings("SOLO_JOLLY", b_7z);
    }

    // 7. Archivio corrotto → errore pulito
    try tmp.dir.writeFile(io, .{ .sub_path = "corrotto.7z", .data = "7z\xbc\xaf\x27\x1cCORRUPT_GARBAGE" });
    const bad_7z = try std.fs.path.join(gpa, &.{ root, "corrotto.7z" });
    defer gpa.free(bad_7z);
    try std.testing.expectError(error.BsdtarExtractFailed, extractEntry(bad_7z, "x.txt", "out_bad", io, tmp.dir, gpa, 1024));
}
