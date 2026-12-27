//! La tabella dei formati: quale plugin apre quale estensione.
//!
//! È l'unica copia. Da qui vengono le estensioni che ogni plugin dichiara all'host
//! (`decoder.exportPlugin`), il manifest con cui l'host sceglie quale plugin caricare
//! senza aprirli tutti, e gli archivi di cui si può aprire una voce (fragment.zig).
//! Prima erano liste scritte a mano in ogni decoder e ricopiate in decoder.zig.
//!
//! In fondo stanno le liste con cui la GUI decide la forma della finestra PRIMA del
//! decode (`layout.winKindFromExt`). Non coincidono con la tabella — raggruppano per
//! forma, non per plugin, e contengono qualche eccezione voluta — ma un test le lega
//! a essa: un'estensione nuova o tolta di qui fa fallire il test finché non si decide
//! che forma ha.

const std = @import("std");
const builtin = @import("builtin");

pub const Entry = struct {
    /// Nome del plugin: `libdecoder_<plugin>.so`, `decoder_<plugin>.dll`.
    plugin: []const u8,
    /// Estensioni multipiattaforma in minuscolo, separate da virgola, senza punto.
    exts: []const u8,
    /// Estensioni aggiuntive presenti solo su macOS (es. `textutil` nel plugin `office`).
    macos_extra_exts: []const u8 = "",
};

pub const plugins = [_]Entry{
    .{ .plugin = "text", .exts = "txt,text,log,nfo,rst,adoc,asciidoc,org,tex,bib,srt,vtt,diff,patch," ++
        "json,jsonl,ndjson,yaml,yml,toml,ini,cfg,conf,properties,env,plist,editorconfig,gitignore,gitattributes,lock," ++
        "xml,html,htm,xhtml,css,scss,sass,less," ++
        "sh,bash,zsh,fish,ps1,bat,cmd,mk,make,cmake,gradle,dockerfile," ++
        "rs,py,pyi,js,mjs,cjs,jsx,ts,tsx,c,h,cc,cpp,cxx,hpp,hh,cs,java,kt,kts,go,rb,php,swift,scala,lua,pl,pm,r,sql,dart,ex,exs,erl,hrl,hs,clj,cljs,vim,asm,s,zig,jl,nim,proto,graphql,gql" },
    // Oltre ai formati in processo, quelli del codec di sistema (ImageIO su macOS;
    // WIC o ImageMagick altrove, secondo i codec installati): HEIC, JPEG XL, JPEG
    // 2000, OpenEXR, DDS/KTX, ICNS e i RAW delle fotocamere.
    .{ .plugin = "image", .exts = "png,jpg,jpeg,jpe,jfif,gif,bmp,dib,tga,psd,hdr,pic,pnm,pbm,pgm,ppm,svg,svgz,webp,tif,tiff,ico,avif," ++
        "heic,heif,hif,jxl,jp2,j2k,jpf,jpx,exr,dds,ktx,astc,icns,pct,pict,sgi," ++
        "dng,cr2,cr3,crw,nef,nrw,arw,srf,sr2,orf,rw2,raf,pef,srw,x3f,erf,3fr,mos,mrw,dcr,kdc,rwl,iiq" },
    .{ .plugin = "media", .exts = "mp3,wav,w64,flac,ogg,oga,ogv,opus,m4a,m4b,mka,aac,ac3,eac3,dts,wma,aif,aiff,aifc,caf,amr,awb,wv,ape,mpc,tta," ++
        "mp4,m4v,mov,qt,mkv,webm,avi,divx,wmv,asf,flv,f4v,mpg,mpeg,mpe,m1v,m2v,vob,mts,m2ts,m2t,3gp,3g2,dv,mid,midi" },
    .{ .plugin = "csv", .exts = "csv,tsv" },
    .{ .plugin = "markdown", .exts = "md,markdown" },
    .{ .plugin = "archive", .exts = "zip,jar,apk,cbz,epub,xpi,whl" },
    .{ .plugin = "tar", .exts = "tar,tgz,tar.gz,7z,rar,xz,txz,bz2,tbz,tbz2,zst,tzst,lz,lzma,tlz,iso,cab,cpio,xar,pkg,rpm,lha,lzh" },
    .{ .plugin = "glb", .exts = "glb,gltf" },
    .{ .plugin = "mesh", .exts = "obj,stl,ply" },
    // Su macOS anche i formati di `textutil`.
    .{ .plugin = "office", .exts = "docx,pptx,odt,odp,xlsx,xlsm,ods", .macos_extra_exts = "doc,dot,rtf,webarchive,wordml" },
    .{ .plugin = "pdf", .exts = "pdf" },
};

/// Piattaforma di destinazione per la generazione delle liste di packaging.
pub const Platform = enum { linux, macos, windows };

/// Come un'estensione di `plugins` partecipa al packaging di macOS/Windows:
/// - `extension`: estensione singola standard (registrata in Info.plist e NSIS);
/// - `filename_only`: nome di file senza punto (es. `dockerfile`, `gitignore`), esclusa;
/// - `compound`: estensione composta con punto (es. `tar.gz`), esclusa perché
///   CFBundleTypeExtensions e HKCU\Software\Classes\.<ext> accettano solo suffissi singoli.
pub const PkgKind = enum { extension, filename_only, compound };

/// Metadati di packaging e MIME per gruppi di estensioni.
/// Ogni estensione di `plugins` (comprese le `macos_extra_exts`) deve comparire
/// esattamente una volta qui: il test in `zig build test` fallisce se un formato
/// nuovo resta senza metadati o se una voce qui non esiste in `plugins`.
pub const FormatMeta = struct {
    plugin: []const u8,
    /// Tipo MIME freedesktop da pubblicare in `MimeType=` del `.desktop` su Linux,
    /// oppure `null` per formati secondari/esotici senza MIME registrato nel `.desktop`.
    mime: ?[]const u8,
    /// Se vero, `install.sh` imposta questo MIME con `xdg-mime default` solo alla
    /// prima installazione (mai per PDF, audio/video o suite Office).
    xdg_default: bool = false,
    /// Vero solo per le estensioni di `macos_extra_exts`.
    macos_only: bool = false,
    /// Falso per estensioni non apribili su Windows (es. formati immagine che
    /// WIC non supporta e su Windows ImageMagick è disattivato): restano su
    /// macOS (ImageIO) e Linux (ImageMagick), escluse da `windows-exts`.
    windows: bool = true,
    pkg: PkgKind = .extension,
    /// Estensioni coperte da questa voce, separate da virgola.
    exts: []const u8,
};

pub const format_meta = [_]FormatMeta{
    // ── text ────────────────────────────────────────────────────────────────
    .{ .plugin = "text", .mime = "text/plain", .xdg_default = true, .exts = "txt,text,log,nfo,rst,adoc,asciidoc,org,tex,bib,srt,vtt,diff,patch," ++
        "json,jsonl,ndjson,yaml,yml,toml,ini,cfg,conf,properties,env,plist,lock," ++
        "xml,html,htm,xhtml,css,scss,sass,less," ++
        "sh,bash,zsh,fish,ps1,bat,cmd,mk,cmake,gradle," ++
        "rs,py,pyi,js,mjs,cjs,jsx,ts,tsx,c,h,cc,cpp,cxx,hpp,hh,cs,java,kt,kts,go,rb,php,swift,scala,lua,pl,pm,r,sql,dart,ex,exs,erl,hrl,hs,clj,cljs,vim,asm,s,zig,jl,nim,proto,graphql,gql" },
    .{ .plugin = "text", .mime = null, .pkg = .filename_only, .exts = "editorconfig,gitignore,gitattributes,make,dockerfile" },

    // ── image ───────────────────────────────────────────────────────────────
    .{ .plugin = "image", .mime = "image/png", .xdg_default = true, .exts = "png" },
    .{ .plugin = "image", .mime = "image/jpeg", .xdg_default = true, .exts = "jpg,jpeg,jpe,jfif" },
    .{ .plugin = "image", .mime = "image/gif", .xdg_default = true, .exts = "gif" },
    .{ .plugin = "image", .mime = "image/bmp", .xdg_default = true, .exts = "bmp,dib" },
    .{ .plugin = "image", .mime = "image/webp", .xdg_default = true, .exts = "webp" },
    .{ .plugin = "image", .mime = "image/svg+xml", .xdg_default = true, .exts = "svg,svgz" },
    .{ .plugin = "image", .mime = "image/tiff", .xdg_default = true, .exts = "tif,tiff" },
    .{ .plugin = "image", .mime = "image/avif", .xdg_default = true, .exts = "avif" },
    .{ .plugin = "image", .mime = "image/heif", .exts = "heif,hif" },
    .{ .plugin = "image", .mime = "image/heic", .exts = "heic" },
    .{ .plugin = "image", .mime = "image/jxl", .exts = "jxl" },
    .{ .plugin = "image", .mime = "image/vnd.microsoft.icon", .exts = "ico" },
    // Formati secondari/RAW decodificati via stb, ImageIO, WIC (incluso DDS e RAW
    // Store extension) o ImageMagick.
    .{ .plugin = "image", .mime = null, .exts = "tga,psd,hdr,pic,pnm,pbm,pgm,ppm,dds," ++
        "dng,cr2,cr3,crw,nef,nrw,arw,srf,sr2,orf,rw2,raf,pef,srw,x3f,erf,3fr,mos,mrw,dcr,kdc,rwl,iiq" },
    // Formati immagine supportati da ImageIO (macOS) / ImageMagick (Linux), ma non
    // da WIC né in-process su Windows (dove ImageMagick non esiste).
    .{ .plugin = "image", .mime = null, .windows = false, .exts = "jp2,j2k,jpf,jpx,exr,ktx,astc,icns,pct,pict,sgi" },

    // ── pdf ─────────────────────────────────────────────────────────────────
    .{ .plugin = "pdf", .mime = "application/pdf", .exts = "pdf" },

    // ── mesh / glb ──────────────────────────────────────────────────────────
    .{ .plugin = "mesh", .mime = "model/obj", .xdg_default = true, .exts = "obj" },
    .{ .plugin = "mesh", .mime = "model/stl", .xdg_default = true, .exts = "stl" },
    .{ .plugin = "mesh", .mime = null, .exts = "ply" },
    .{ .plugin = "glb", .mime = "model/gltf-binary", .xdg_default = true, .exts = "glb" },
    .{ .plugin = "glb", .mime = "model/gltf+json", .xdg_default = true, .exts = "gltf" },

    // ── archive / tar ───────────────────────────────────────────────────────
    .{ .plugin = "archive", .mime = "application/zip", .xdg_default = true, .exts = "zip" },
    .{ .plugin = "archive", .mime = null, .exts = "jar,apk,cbz,epub,xpi,whl" },
    .{ .plugin = "tar", .mime = "application/x-tar", .exts = "tar" },
    .{ .plugin = "tar", .mime = null, .pkg = .compound, .exts = "tar.gz" },
    .{ .plugin = "tar", .mime = "application/x-7z-compressed", .exts = "7z" },
    .{ .plugin = "tar", .mime = "application/vnd.rar", .exts = "rar" },
    .{ .plugin = "tar", .mime = null, .exts = "tgz,xz,txz,bz2,tbz,tbz2,zst,tzst,lz,lzma,tlz,iso,cab,cpio,xar,pkg,rpm,lha,lzh" },

    // ── csv / markdown ──────────────────────────────────────────────────────
    .{ .plugin = "csv", .mime = "text/csv", .xdg_default = true, .exts = "csv,tsv" },
    .{ .plugin = "markdown", .mime = "text/markdown", .xdg_default = true, .exts = "md,markdown" },

    // ── office ──────────────────────────────────────────────────────────────
    .{ .plugin = "office", .mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .exts = "docx" },
    .{ .plugin = "office", .mime = "application/vnd.openxmlformats-officedocument.presentationml.presentation", .exts = "pptx" },
    .{ .plugin = "office", .mime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", .exts = "xlsx" },
    .{ .plugin = "office", .mime = "application/vnd.oasis.opendocument.text", .exts = "odt" },
    .{ .plugin = "office", .mime = "application/vnd.oasis.opendocument.presentation", .exts = "odp" },
    .{ .plugin = "office", .mime = "application/vnd.oasis.opendocument.spreadsheet", .exts = "ods" },
    .{ .plugin = "office", .mime = null, .exts = "xlsm" },
    .{ .plugin = "office", .mime = null, .macos_only = true, .exts = "doc,dot,rtf,webarchive,wordml" },

    // ── media (audio / video) ───────────────────────────────────────────────
    .{ .plugin = "media", .mime = "audio/mpeg", .exts = "mp3" },
    .{ .plugin = "media", .mime = "audio/flac", .exts = "flac" },
    .{ .plugin = "media", .mime = "audio/ogg", .exts = "ogg,oga,opus" },
    .{ .plugin = "media", .mime = "audio/x-wav", .exts = "wav,w64" },
    .{ .plugin = "media", .mime = "video/mp4", .exts = "mp4,m4v" },
    .{ .plugin = "media", .mime = "video/x-matroska", .exts = "mkv" },
    .{ .plugin = "media", .mime = "video/webm", .exts = "webm" },
    .{ .plugin = "media", .mime = "video/x-msvideo", .exts = "avi,divx" },
    .{ .plugin = "media", .mime = "video/quicktime", .exts = "mov,qt" },
    .{ .plugin = "media", .mime = null, .exts = "ogv,m4a,m4b,mka,aac,ac3,eac3,dts,wma,aif,aiff,aifc,caf,amr,awb,wv,ape,mpc,tta," ++
        "wmv,asf,flv,f4v,mpg,mpeg,mpe,m1v,m2v,vob,mts,m2ts,m2t,3gp,3g2,dv,mid,midi" },
};

/// Le estensioni di `plugin`, come le dichiara all'host sul target corrente.
pub fn extensionsOf(comptime plugin: []const u8) []const u8 {
    inline for (plugins) |p| {
        if (comptime std.mem.eql(u8, p.plugin, plugin)) {
            if (builtin.os.tag == .macos and p.macos_extra_exts.len > 0) {
                return p.exts ++ "," ++ p.macos_extra_exts;
            }
            return p.exts;
        }
    }
    @compileError("formats.zig non conosce il plugin '" ++ plugin ++ "'");
}

/// Scrive le estensioni registrabili in packaging per `platform` (una per riga),
/// escludendo nomi senza punto (`filename_only`) ed estensioni composte (`compound`).
/// `include_media = false` esclude il plugin `media` (es. bundle senza FFmpeg).
pub fn writePlatformExts(writer: anytype, platform: Platform, include_media: bool) !void {
    for (&format_meta) |*m| {
        if (m.pkg != .extension) continue;
        if (m.macos_only and platform != .macos) continue;
        if (!m.windows and platform == .windows) continue;
        if (!include_media and std.mem.eql(u8, m.plugin, "media")) continue;
        var it = std.mem.tokenizeScalar(u8, m.exts, ',');
        while (it.next()) |e| {
            try writer.writeAll(e);
            try writer.writeByte('\n');
        }
    }
}

/// Scrive la riga `MimeType=` per il `.desktop` Linux (separata e terminata da `;`).
pub fn writeDesktopMimes(writer: anytype) !void {
    for (&format_meta) |*m| {
        if (m.macos_only) continue;
        const mime = m.mime orelse continue;
        try writer.writeAll(mime);
        try writer.writeByte(';');
    }
}

/// Scrive i tipi MIME separati da spazio per `xdg-mime default` (prima installazione).
pub fn writeXdgDefaultMimes(writer: anytype) !void {
    var first = true;
    for (&format_meta) |*m| {
        if (m.macos_only or !m.xdg_default) continue;
        const mime = m.mime orelse continue;
        if (!first) try writer.writeByte(' ');
        first = false;
        try writer.writeAll(mime);
    }
}

const ext_map = blk: {
    @setEvalBranchQuota(200_000);
    var total: usize = 0;
    for (plugins) |p| {
        var it = std.mem.tokenizeScalar(u8, p.exts, ',');
        while (it.next()) |_| total += 1;
        if (builtin.os.tag == .macos and p.macos_extra_exts.len > 0) {
            var mit = std.mem.tokenizeScalar(u8, p.macos_extra_exts, ',');
            while (mit.next()) |_| total += 1;
        }
    }
    const KV = struct { []const u8, []const u8 };
    var kvs: [total]KV = undefined;
    var idx: usize = 0;
    for (plugins) |p| {
        var it = std.mem.tokenizeScalar(u8, p.exts, ',');
        while (it.next()) |e| {
            kvs[idx] = .{ e, p.plugin };
            idx += 1;
        }
        if (builtin.os.tag == .macos and p.macos_extra_exts.len > 0) {
            var mit = std.mem.tokenizeScalar(u8, p.macos_extra_exts, ',');
            while (mit.next()) |e| {
                kvs[idx] = .{ e, p.plugin };
                idx += 1;
            }
        }
    }
    break :blk std.StaticStringMap([]const u8).initComptime(kvs);
};

/// Il plugin che apre `ext` (senza punto, maiuscole indifferenti), o null.
/// Ricerca O(1) sulla mappa generata a comptime da `plugins`.
pub fn pluginFor(ext: []const u8) ?[]const u8 {
    if (ext.len == 0 or ext.len > 24) return null;
    var lower: [24]u8 = undefined;
    for (ext, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return ext_map.get(lower[0..ext.len]);
}

pub fn hasPlugin(name: []const u8) bool {
    for (&plugins) |*p| {
        if (std.mem.eql(u8, p.plugin, name)) return true;
    }
    return false;
}

// ── Forma della finestra per estensione ─────────────────────────────────────

pub const shape_image = [_][]const u8{ "png", "jpg", "jpeg", "gif", "bmp", "webp", "tif", "tiff", "avif", "heic", "heif", "jxl", "jp2", "exr", "ico", "dng", "cr2", "cr3", "nef", "arw", "orf", "rw2", "raf" };
pub const shape_mesh = [_][]const u8{ "obj", "stl", "glb", "gltf", "ply" };
pub const shape_video = [_][]const u8{ "mp4", "mkv", "webm", "mov", "qt", "avi", "divx", "m4v", "wmv", "asf", "flv", "f4v", "mpg", "mpeg", "mpe", "m1v", "m2v", "vob", "ts", "mts", "m2ts", "m2t", "3gp", "3g2", "ogv", "dv" };
/// Audio: stessa strada del player (`.video`), che senza traccia video ripiega
/// sull'oscilloscopio. mid/midi restano al loro synth, fuori da qui.
pub const shape_audio = [_][]const u8{ "mp3", "wav", "w64", "flac", "ogg", "oga", "opus", "m4a", "m4b", "mka", "aac", "ac3", "eac3", "dts", "wma", "aiff", "aif", "aifc", "caf", "amr", "awb", "wv", "ape", "mpc", "tta" };
pub const shape_table = [_][]const u8{ "csv", "tsv", "xlsx", "xls", "ods", "zip", "jar", "apk", "cbz", "epub", "xpi", "whl" };

/// Estensioni delle liste qui sopra che la tabella dei plugin non conferma, e perché.
const shape_exceptions = [_][]const u8{
    // Formati riconosciuti per la forma ma che nessun plugin apre.
    "xls",
    // `.ts` è MPEG-TS per il player e TypeScript per il plugin `text`: il player
    // prova per primo, e se non è un video il decode per contenuto fa il resto.
    "ts",
};

test "nessuna estensione sta sotto due plugin" {
    for (&plugins, 0..) |*p, i| {
        var it = std.mem.tokenizeScalar(u8, p.exts, ',');
        while (it.next()) |e| {
            try std.testing.expect(e.len > 0);
            for (e) |ch| try std.testing.expect(!std.ascii.isUpper(ch));
            // Il primo plugin che la dichiara deve essere questo.
            const first = pluginFor(e).?;
            if (!std.mem.eql(u8, first, p.plugin)) {
                std.debug.print("'{s}' sta sotto '{s}' e sotto '{s}' (riga {d})\n", .{ e, first, p.plugin, i });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "pluginFor ed extensionsOf" {
    try std.testing.expectEqualStrings("csv", pluginFor("TSV").?);
    try std.testing.expectEqualStrings("tar", pluginFor("tar.gz").?);
    try std.testing.expectEqualStrings("media", pluginFor("Mp4").?);
    try std.testing.expectEqualStrings("glb", pluginFor("GLTF").?);
    try std.testing.expectEqualStrings("mesh", pluginFor("ply").?);
    try std.testing.expect(pluginFor("") == null);
    try std.testing.expect(pluginFor("xyz") == null);
    try std.testing.expectEqualStrings("csv,tsv", comptime extensionsOf("csv"));
    try std.testing.expect(hasPlugin("pdf"));
    try std.testing.expect(!hasPlugin("gltf"));
}

test "le forme di finestra della GUI stanno alla tabella dei plugin" {
    const Check = struct {
        fn run(list: []const []const u8, allowed: []const []const u8) !void {
            for (list) |e| {
                const excepted = for (shape_exceptions) |x| {
                    if (std.mem.eql(u8, x, e)) break true;
                } else false;
                const got = pluginFor(e);
                const ok = if (got) |g| for (allowed) |a| {
                    if (std.mem.eql(u8, a, g)) break true;
                } else false else false;
                // Deve essere confermata dalla tabella, oppure essere un'eccezione
                // dichiarata — non le due cose insieme (eccezione rimasta in giro).
                if (ok == excepted) {
                    std.debug.print("'{s}': plugin {?s}, eccezione dichiarata: {}\n", .{ e, got, excepted });
                    return error.TestUnexpectedResult;
                }
            }
        }
    };
    try Check.run(&shape_image, &.{"image"});
    try Check.run(&shape_mesh, &.{ "mesh", "glb" });
    try Check.run(&shape_video, &.{"media"});
    try Check.run(&shape_audio, &.{"media"});
    try Check.run(&shape_table, &.{ "csv", "office", "archive" });
}

test "ogni formato di plugins ha metadati MIME e packaging coerenti" {
    const gpa = std.testing.allocator;
    // 1. Ogni estensione in `format_meta` esiste in `plugins` sotto lo stesso plugin
    //    (e lo stesso flag `macos_only`), senza duplicati.
    var seen_ext = std.StringHashMap(void).init(gpa);
    defer seen_ext.deinit();
    var seen_mime = std.StringHashMap(void).init(gpa);
    defer seen_mime.deinit();
    var plugin_has_mime = std.StringHashMap(void).init(gpa);
    defer plugin_has_mime.deinit();

    for (&format_meta) |*m| {
        try std.testing.expect(hasPlugin(m.plugin));
        if (m.xdg_default) try std.testing.expect(m.mime != null and !m.macos_only);
        if (m.mime) |mime| {
            try std.testing.expect(std.mem.indexOfScalar(u8, mime, '/') != null);
            try std.testing.expect(std.mem.indexOfAny(u8, mime, " ;\t\n") == null);
            for (mime) |ch| try std.testing.expect(!std.ascii.isUpper(ch));
            const dup = try seen_mime.getOrPut(mime);
            if (dup.found_existing) {
                std.debug.print("MIME duplicato in format_meta: '{s}'\n", .{mime});
                return error.TestUnexpectedResult;
            }
            try plugin_has_mime.put(m.plugin, {});
        }
        var it = std.mem.tokenizeScalar(u8, m.exts, ',');
        var count: usize = 0;
        while (it.next()) |e| {
            count += 1;
            const has_dot = std.mem.indexOfScalar(u8, e, '.') != null;
            if (has_dot != (m.pkg == .compound)) {
                std.debug.print("estensione '{s}': punto={any} ma pkg={s}\n", .{ e, has_dot, @tagName(m.pkg) });
                return error.TestUnexpectedResult;
            }
            const gop = try seen_ext.getOrPut(e);
            if (gop.found_existing) {
                std.debug.print("estensione duplicata in format_meta: '{s}'\n", .{e});
                return error.TestUnexpectedResult;
            }
        }
        try std.testing.expect(count > 0);
    }

    // 2. Ogni plugin e ogni sua estensione (multipiattaforma + macOS) deve avere metadati.
    for (&plugins) |*p| {
        if (!plugin_has_mime.contains(p.plugin)) {
            std.debug.print("plugin '{s}' senza alcun MIME in format_meta\n", .{p.plugin});
            return error.TestUnexpectedResult;
        }
        const CheckList = struct {
            fn verify(plugin_name: []const u8, csv_exts: []const u8, expect_macos_only: bool) !void {
                var it = std.mem.tokenizeScalar(u8, csv_exts, ',');
                while (it.next()) |e| {
                    var found = false;
                    for (&format_meta) |*m| {
                        var mit = std.mem.tokenizeScalar(u8, m.exts, ',');
                        while (mit.next()) |me| {
                            if (std.mem.eql(u8, me, e)) {
                                if (!std.mem.eql(u8, m.plugin, plugin_name) or m.macos_only != expect_macos_only) {
                                    std.debug.print("metadati incoerenti per '{s}': plugin {s}/{s}, macos_only {}/{}\n", .{ e, plugin_name, m.plugin, expect_macos_only, m.macos_only });
                                    return error.TestUnexpectedResult;
                                }
                                found = true;
                                break;
                            }
                        }
                        if (found) break;
                    }
                    if (!found) {
                        std.debug.print("formato '{s}' (plugin '{s}') senza metadati in format_meta\n", .{ e, plugin_name });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        };
        try CheckList.verify(p.plugin, p.exts, false);
        if (p.macos_extra_exts.len > 0) try CheckList.verify(p.plugin, p.macos_extra_exts, true);
    }

    // 3. Controllo esatto del numero totale: nessuna voce orfana in format_meta.
    var total_plugin_exts: usize = 0;
    for (&plugins) |*p| {
        var it = std.mem.tokenizeScalar(u8, p.exts, ',');
        while (it.next()) |_| total_plugin_exts += 1;
        var mit = std.mem.tokenizeScalar(u8, p.macos_extra_exts, ',');
        while (mit.next()) |_| total_plugin_exts += 1;
    }
    try std.testing.expectEqual(total_plugin_exts, seen_ext.count());
}

test "generatori di packaging (macOS, Windows, Linux desktop e xdg-default)" {
    var buf: [8192]u8 = undefined;

    var mac_all = std.Io.Writer.fixed(&buf);
    try writePlatformExts(&mac_all, .macos, true);
    const mac_s = mac_all.buffered();
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "\ndoc\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "\ngltf\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "\nply\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "\nmp4\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "dockerfile") == null);
    try std.testing.expect(std.mem.indexOf(u8, mac_s, "tar.gz") == null);

    var mac_nomedia = std.Io.Writer.fixed(&buf);
    try writePlatformExts(&mac_nomedia, .macos, false);
    const mac_nm = mac_nomedia.buffered();
    try std.testing.expect(std.mem.indexOf(u8, mac_nm, "\nmp4\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, mac_nm, "\npdf\n") != null);

    var win_all = std.Io.Writer.fixed(&buf);
    try writePlatformExts(&win_all, .windows, true);
    const win_s = win_all.buffered();
    try std.testing.expect(std.mem.indexOf(u8, win_s, "\ndoc\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, win_s, "\ndocx\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_s, "\ngltf\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, win_s, "\nply\n") != null);
    // Estensioni non-WIC escluse da Windows ma presenti su macOS (ImageIO).
    const no_win_img = [_][]const u8{ "exr", "ktx", "astc", "icns", "pct", "pict", "sgi", "jp2", "j2k", "jpf", "jpx" };
    for (no_win_img) |e| {
        var needle_buf: [16]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "\n{s}\n", .{e}) catch unreachable;
        try std.testing.expect(std.mem.indexOf(u8, win_s, needle) == null);
    }
    // Altre immagini (stb / WIC) restano registrate su Windows.
    for ([_][]const u8{ "png", "tiff", "dds", "avif", "heic", "jxl", "dng", "tga", "psd", "hdr", "ppm" }) |e| {
        var needle_buf: [16]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "\n{s}\n", .{e}) catch unreachable;
        try std.testing.expect(std.mem.indexOf(u8, win_s, needle) != null);
    }
    // Le 11 estensioni restano invece presenti su macOS.
    var mac_chk_buf: [8192]u8 = undefined;
    var mac_chk = std.Io.Writer.fixed(&mac_chk_buf);
    try writePlatformExts(&mac_chk, .macos, true);
    const mac_chk_s = mac_chk.buffered();
    for (no_win_img) |e| {
        var needle_buf: [16]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "\n{s}\n", .{e}) catch unreachable;
        try std.testing.expect(std.mem.indexOf(u8, mac_chk_s, needle) != null);
    }

    var desk = std.Io.Writer.fixed(&buf);
    try writeDesktopMimes(&desk);
    const desk_s = desk.buffered();
    try std.testing.expect(std.mem.endsWith(u8, desk_s, ";"));
    try std.testing.expect(std.mem.indexOf(u8, desk_s, "image/webp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, desk_s, "image/tiff;") != null);
    try std.testing.expect(std.mem.indexOf(u8, desk_s, "model/gltf+json;") != null);
    try std.testing.expect(std.mem.indexOf(u8, desk_s, "application/pdf;") != null);

    var xdg = std.Io.Writer.fixed(&buf);
    try writeXdgDefaultMimes(&xdg);
    const xdg_s = xdg.buffered();
    try std.testing.expect(std.mem.indexOf(u8, xdg_s, "image/webp") != null);
    try std.testing.expect(std.mem.indexOf(u8, xdg_s, "application/pdf") == null);
    try std.testing.expect(std.mem.indexOf(u8, xdg_s, "video/mp4") == null);
}
