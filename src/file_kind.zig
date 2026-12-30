//! Classificazione condivisa delle categorie di file per desktop (`file_explorer.zig`,
//! `home.zig`) e mobile (`android_ui.zig`): un solo posto traduce l'estensione
//! (tramite la tabella unica `formats.zig`) in famiglia, sigla breve (`badge`) e
//! colore d'accento preso dai token di `zicro.theme`.

const std = @import("std");
const zicro = @import("zicro");
const paint = zicro.paint;

/// Le famiglie sopra la tabella `formats` di chi chiama. È un parametro e non un
/// `@import`: su Android `formats.zig` sta nel modulo `decoder`, e lo stesso file in
/// due moduli non compila.
pub fn KindFor(comptime formats: type) type {
    return enum {
        folder,
        image,
        text,
        audio,
        video,
        mesh,
        archive,
        doc,
        other,

        const Self = @This();

        /// Famiglia di un file a partire dal nome (senza I/O). Per le cartelle
        /// usare `ofEntry(name, is_dir)` o `.folder` direttamente.
        pub fn of(name: []const u8) Self {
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

        pub fn ofEntry(name: []const u8, is_dir: bool) Self {
            return if (is_dir) .folder else of(name);
        }

        /// Sigla breve sul distintivo di categoria.
        pub fn badge(self: Self) []const u8 {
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
        pub fn color(self: Self, a: zicro.theme.Accent) paint.Color {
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
}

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
