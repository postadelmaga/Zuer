//! Il frammento `#…` in coda a un percorso: la pagina di un PDF (`doc.pdf#3`,
//! `doc.pdf#page=3`), il foglio di una cartella di lavoro (`conti.xlsx#sheet=2`),
//! la voce di un archivio (`foto.zip#2024/mare.jpg`).
//!
//! Un `#` è però anche un carattere lecito nei nomi (`Track #3.mp3`, `C#/main.cs`):
//! vale da separatore solo se ciò che lo precede finisce con un'estensione che i
//! frammenti li ha davvero. Funzioni pure sulla stringa, senza toccare il disco:
//! host, GUI e plugin devono tagliare tutti nello stesso punto.

const std = @import("std");
const formats = @import("formats.zig");

/// Archivi di cui si può aprire una voce (`archivio#voce`): tutti quelli dei
/// plugin `archive` (famiglia ZIP) e `tar` (tar, tar.gz, 7z, rar, tar.xz,
/// tar.bz2, tar.zst, iso, cab, cpio, xar, rpm, lha…).
pub fn isArchiveExt(ext: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, comptime formats.extensionsOf("archive"), ',');
    while (it.next()) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    var it2 = std.mem.tokenizeScalar(u8, comptime formats.extensionsOf("tar"), ',');
    while (it2.next()) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Documenti a pagine (`#N`, `#page=N`) e cartelle di lavoro a fogli (`#sheet=N`).
const paged_exts = [_][]const u8{ "pdf", "xlsx", "xlsm", "ods" };

/// Estensione del nome del file, senza punto ("" se manca). Il doppio suffisso
/// `.tar.gz` conta come "tar.gz"; un `.gz` semplice resta "gz".
pub fn extension(path: []const u8) []const u8 {
    const filename = std.fs.path.basename(path);
    if (filename.len >= 7 and std.ascii.eqlIgnoreCase(filename[filename.len - 7 ..], ".tar.gz"))
        return "tar.gz";
    if (std.mem.lastIndexOfScalar(u8, filename, '.')) |dot| return filename[dot + 1 ..];
    return "";
}

fn hasFragments(ext: []const u8) bool {
    if (isArchiveExt(ext)) return true;
    for (paged_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Posizione del `#` che separa il percorso dal frammento, o null se il percorso
/// non ne ha (anche quando contiene dei `#`).
pub fn index(path: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, from, '#')) |i| : (from = i + 1) {
        if (hasFragments(extension(path[0..i]))) return i;
    }
    return null;
}

/// Il percorso senza frammento.
pub fn strip(path: []const u8) []const u8 {
    return if (index(path)) |i| path[0..i] else path;
}

/// Il frammento senza `#`, o null se manca o è vuoto.
pub fn of(path: []const u8) ?[]const u8 {
    const i = index(path) orelse return null;
    return if (i + 1 < path.len) path[i + 1 ..] else null;
}

/// Selezione strutturata di una sotto-unità di un documento (Fase A2):
/// un solo parser e un solo formatter per tutto il codebase (host, GUI e plugin).
pub const Selection = union(enum) {
    none,
    /// Pagina PDF (1-based).
    page: usize,
    /// Foglio di un workbook (1-based).
    sheet: usize,
    /// Voce di un archivio (`archivio.zip#dir/file.txt`).
    entry: []const u8,
};

/// Riferimento canonico `percorso + selezione`. Le slice puntano nel testo originale.
pub const DocTarget = struct {
    path: []const u8,
    sel: Selection = .none,

    pub fn parse(raw: []const u8) DocTarget {
        const h = index(raw) orelse return .{ .path = raw, .sel = .none };
        const clean = raw[0..h];
        if (h + 1 >= raw.len) return .{ .path = clean, .sel = .none };
        const frag = raw[h + 1 ..];
        const ext = extension(clean);
        if (isArchiveExt(ext)) return .{ .path = clean, .sel = .{ .entry = frag } };
        if (std.ascii.eqlIgnoreCase(ext, "pdf")) {
            const s = if (std.mem.startsWith(u8, frag, "page=")) frag["page=".len..] else frag;
            const n = std.fmt.parseInt(usize, s, 10) catch return .{ .path = clean, .sel = .none };
            return .{ .path = clean, .sel = if (n >= 1) .{ .page = n } else .none };
        }
        // xlsx / xlsm / ods
        const s = if (std.mem.startsWith(u8, frag, "sheet=")) frag["sheet=".len..] else frag;
        const n = std.fmt.parseInt(usize, s, 10) catch return .{ .path = clean, .sel = .none };
        return .{ .path = clean, .sel = if (n >= 1) .{ .sheet = n } else .none };
    }

    pub fn pageNumber(self: DocTarget) usize {
        return switch (self.sel) {
            .page => |n| n,
            else => 1,
        };
    }

    pub fn sheetNumber(self: DocTarget) ?usize {
        return switch (self.sel) {
            .sheet => |n| n,
            else => null,
        };
    }

    pub fn archiveEntry(self: DocTarget) ?[]const u8 {
        return switch (self.sel) {
            .entry => |e| e,
            else => null,
        };
    }

    /// Formatta il target nella forma canonica usata come chiave della cache:
    /// pagina 1 senza frammento (coincide col percorso aperto dalla cartella),
    /// pagina N > 1 come `#N`, foglio come `#sheet=N`, voce come `#nome`.
    pub fn formatAlloc(self: DocTarget, gpa: std.mem.Allocator) ![]u8 {
        return switch (self.sel) {
            .none => gpa.dupe(u8, self.path),
            .page => |n| if (n <= 1) gpa.dupe(u8, self.path) else std.fmt.allocPrint(gpa, "{s}#{d}", .{ self.path, n }),
            .sheet => |n| std.fmt.allocPrint(gpa, "{s}#sheet={d}", .{ self.path, n }),
            .entry => |e| std.fmt.allocPrint(gpa, "{s}#{s}", .{ self.path, e }),
        };
    }
};

test "DocTarget: parse e format canonici" {
    const gpa = std.testing.allocator;

    const p1 = DocTarget.parse("doc.pdf#page=3");
    try std.testing.expectEqualStrings("doc.pdf", p1.path);
    try std.testing.expectEqual(@as(usize, 3), p1.pageNumber());
    const f1 = try p1.formatAlloc(gpa);
    defer gpa.free(f1);
    try std.testing.expectEqualStrings("doc.pdf#3", f1);

    const p_first = DocTarget{ .path = "doc.pdf", .sel = .{ .page = 1 } };
    const f_first = try p_first.formatAlloc(gpa);
    defer gpa.free(f_first);
    try std.testing.expectEqualStrings("doc.pdf", f_first);

    const s1 = DocTarget.parse("conti.xlsx#sheet=2");
    try std.testing.expectEqualStrings("conti.xlsx", s1.path);
    try std.testing.expectEqual(@as(?usize, 2), s1.sheetNumber());
    const fs1 = try s1.formatAlloc(gpa);
    defer gpa.free(fs1);
    try std.testing.expectEqualStrings("conti.xlsx#sheet=2", fs1);

    const e1 = DocTarget.parse("foto.zip#2024/Track #3.mp3");
    try std.testing.expectEqualStrings("foto.zip", e1.path);
    try std.testing.expectEqualStrings("2024/Track #3.mp3", e1.archiveEntry().?);
}

test "un # nel nome non è un frammento" {
    try std.testing.expectEqual(@as(?usize, null), index("nota #3.txt"));
    try std.testing.expectEqual(@as(?usize, null), index("/musica/Track #3.mp3"));
    try std.testing.expectEqual(@as(?usize, null), index("/src/C#/main.cs"));
    try std.testing.expectEqual(@as(?usize, null), index("#hashtag"));
    try std.testing.expectEqual(@as(?usize, null), index("senza cancelletto.pdf"));
    // Lo spazio fa parte dell'estensione: "pdf " non è "pdf".
    try std.testing.expectEqual(@as(?usize, null), index("bozza.pdf #2.txt"));
    try std.testing.expectEqualStrings("/src/C#/main.cs", strip("/src/C#/main.cs"));
}

test "pagine, fogli e voci" {
    try std.testing.expectEqualStrings("doc.pdf", strip("doc.pdf#3"));
    try std.testing.expectEqualStrings("3", of("doc.pdf#3").?);
    try std.testing.expectEqualStrings("page=3", of("/a/DOC.PDF#page=3").?);
    try std.testing.expectEqualStrings("sheet=2", of("conti.xlsx#sheet=2").?);
    try std.testing.expectEqualStrings("2024/mare.jpg", of("foto.zip#2024/mare.jpg").?);
    try std.testing.expectEqualStrings("a/b.txt", of("dati.tar.gz#a/b.txt").?);
    try std.testing.expectEqualStrings("a[1]*.txt", of("dati.tar.xz#a[1]*.txt").?);
    try std.testing.expectEqualStrings("sotto/caffè #1.txt", of("pack.7z#sotto/caffè #1.txt").?);
    try std.testing.expectEqualStrings("-dash.txt", of("arch.rar#-dash.txt").?);
    try std.testing.expectEqualStrings("note.txt", of("backup.tar.zst#note.txt").?);
    try std.testing.expectEqualStrings("note.txt", of("backup.tar.bz2#note.txt").?);
    try std.testing.expectEqual(@as(?[]const u8, null), of("doc.pdf#"));
    try std.testing.expectEqualStrings("doc.pdf", strip("doc.pdf#"));
}

test "il # del nome e quello del frammento insieme" {
    // Cartella con #, poi la pagina.
    try std.testing.expectEqualStrings("/src/C#/manuale.pdf", strip("/src/C#/manuale.pdf#12"));
    try std.testing.expectEqualStrings("12", of("/src/C#/manuale.pdf#12").?);
    // Nome con #, poi la pagina.
    try std.testing.expectEqualStrings("verbale #4.pdf", strip("verbale #4.pdf#2"));
    // La voce di un archivio può contenere a sua volta un #: vale il primo separatore.
    try std.testing.expectEqualStrings("x.zip", strip("x.zip#brani/Track #3.mp3"));
    try std.testing.expectEqualStrings("brani/Track #3.mp3", of("x.zip#brani/Track #3.mp3").?);
    // Il file estratto da un archivio si riapre senza frammento.
    try std.testing.expectEqual(@as(?usize, null), index("/cache/extract/ab12/brani/Track #3.mp3"));
}
