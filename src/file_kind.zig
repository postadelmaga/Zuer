//! Classificazione condivisa delle categorie di file per desktop (`file_explorer.zig`,
//! `home.zig`) e mobile (`android_ui.zig`): un solo posto traduce l'estensione
//! (tramite la tabella unica `formats.zig`) in famiglia, sigla breve (`badge`) e
//! colore d'accento preso dai token di `zicro.theme`.

const std = @import("std");
const zicro = @import("zicro");
const formats = @import("formats.zig");
const paint = zicro.paint;

pub const Kind = enum {
    folder,
    image,
    text,
    audio,
    video,
    mesh,
    archive,
    doc,
    other,

    /// Famiglia di un file a partire dal nome (senza I/O). Per le cartelle
    /// usare `ofEntry(name, is_dir)` o `.folder` direttamente.
    pub fn of(name: []const u8) Kind {
        const ext = extension(name);
        const plugin = formats.pluginFor(ext) orelse {
            return if (inList(&formats.shape_mesh, ext)) .mesh else .other;
        };
        const eq = std.mem.eql;
        if (eq(u8, plugin, "image")) return .image;
        if (eq(u8, plugin, "text") or eq(u8, plugin, "markdown") or eq(u8, plugin, "csv")) return .text;
        if (eq(u8, plugin, "media")) return if (inList(&formats.shape_video, ext)) .video else .audio;
        if (eq(u8, plugin, "glb") or eq(u8, plugin, "mesh")) return .mesh;
        if (eq(u8, plugin, "archive") or eq(u8, plugin, "tar")) return .archive;
        if (eq(u8, plugin, "pdf") or eq(u8, plugin, "office")) return .doc;
        return .other;
    }

    pub fn ofEntry(name: []const u8, is_dir: bool) Kind {
        return if (is_dir) .folder else of(name);
    }

    /// Sigla breve sul distintivo di categoria.
    pub fn badge(self: Kind) []const u8 {
        return switch (self) {
            .folder => "DIR",
            .image => "IMG",
            .text => "TXT",
            .audio => "AUD",
            .video => "VID",
            .mesh => "3D",
            .archive => "ZIP",
            .doc => "DOC",
            .other => "•",
        };
    }

    /// Accento della famiglia dalla palette di `zicro.theme` (scura o chiara).
    pub fn color(self: Kind, a: zicro.theme.Accent) paint.Color {
        return switch (self) {
            .folder => a.blue,
            .image => a.green,
            .text => a.gray,
            .audio => a.purple,
            .video => a.pink,
            .mesh => a.orange,
            .archive => a.yellow,
            .doc => a.teal,
            .other => a.gray,
        };
    }
};

fn extension(name: []const u8) []const u8 {
    const base = std.fs.path.basename(name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 >= base.len) return "";
    return base[dot + 1 ..];
}

fn inList(list: []const []const u8, ext: []const u8) bool {
    for (list) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

test "Kind.of: famiglie, maiuscole, cartelle e sigle" {
    try std.testing.expectEqual(Kind.folder, Kind.ofEntry("cartella", true));
    try std.testing.expectEqual(Kind.image, Kind.of("foto.PNG"));
    try std.testing.expectEqual(Kind.text, Kind.of("appunti.md"));
    try std.testing.expectEqual(Kind.text, Kind.of("dati.csv"));
    try std.testing.expectEqual(Kind.audio, Kind.of("brano.mp3"));
    try std.testing.expectEqual(Kind.video, Kind.of("clip.mp4"));
    try std.testing.expectEqual(Kind.mesh, Kind.of("scena.glb"));
    try std.testing.expectEqual(Kind.mesh, Kind.of("cubo.obj"));
    try std.testing.expectEqual(Kind.archive, Kind.of("backup.7z"));
    try std.testing.expectEqual(Kind.doc, Kind.of("relazione.pdf"));
    try std.testing.expectEqual(Kind.doc, Kind.of("lettera.docx"));
    try std.testing.expectEqual(Kind.other, Kind.of("sconosciuto.xyz123"));
    try std.testing.expectEqual(Kind.other, Kind.of(".nascosto"));

    try std.testing.expectEqualStrings("IMG", Kind.image.badge());
    try std.testing.expectEqualStrings("3D", Kind.mesh.badge());
    try std.testing.expectEqualStrings("DOC", Kind.doc.badge());
    try std.testing.expectEqualStrings("DIR", Kind.folder.badge());

    const dk = zicro.theme.dark.accent;
    try std.testing.expectEqual(dk.green, Kind.image.color(dk));
    try std.testing.expectEqual(dk.orange, Kind.mesh.color(dk));
    try std.testing.expectEqual(dk.teal, Kind.doc.color(dk));
}
