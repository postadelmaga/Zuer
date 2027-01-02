const std = @import("std");
const builtin = @import("builtin");
const decoder = @import("decoder");
const exif = @import("exif.zig");
const fit = @import("fit.zig");
const icc = @import("icc.zig");
const fast = @import("image_fast.zig");
const ImageData = decoder.ImageData;
const Decoded = decoder.Decoded;

// stb_image (vendor/stb), compilato dentro il plugin: decodifica nativa di
// PNG/JPEG/GIF/BMP/TGA/PSD/HDR/PIC/PNM direttamente dai byte già letti, senza
// processi esterni.
extern fn stbi_load_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]u8;
extern fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;
extern fn stbi_info_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, comp: *c_int) c_int;
extern fn stbi_failure_reason() ?[*:0]const u8;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// Canonicalizzazione per-OS: realpath(3) su POSIX, _fullpath (CRT) su Windows.
// Switch comptime come per `sub` in decoder.zig: solo il ramo selezionato viene
// analizzato, quindi l'extern dell'altro OS non arriva mai al link.
const canon = switch (builtin.os.tag) {
    .windows => struct {
        extern fn _fullpath(resolved: [*]u8, path: [*:0]const u8, max_len: usize) ?[*:0]u8;
        fn resolve(pz: [*:0]const u8, buf: []u8) ?[*:0]u8 {
            return _fullpath(buf.ptr, pz, buf.len);
        }
    },
    else => struct {
        extern fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
        fn resolve(pz: [*:0]const u8, buf: []u8) ?[*:0]u8 {
            return realpath(pz, buf.ptr);
        }
    },
};

/// Canonicalizza `path` in un percorso ASSOLUTO (realpath/_fullpath) prima di
/// passarlo come argv a un tool esterno: un path relativo che inizia con `-`
/// verrebbe parsato come opzione, e ImageMagick interpreta prefissi coder
/// (`msl:`, `caption:`, `pango:`…) DENTRO il filename — un path che inizia
/// con `/` li neutralizza. Fallback: se la canonicalizzazione fallisce (file
/// sparito nel frattempo), usa il path originale ma prefissato con `./` quando
/// è relativo e inizia con `-`. Il chiamante libera con lo stesso allocator.
fn absPath(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const pz = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(pz);
    var buf: [4096]u8 = undefined; // PATH_MAX
    if (canon.resolve(pz.ptr, &buf)) |res|
        return gpa.dupe(u8, std.mem.span(res));
    if (std.mem.startsWith(u8, path, "-"))
        return std.fmt.allocPrint(gpa, "./{s}", .{path});
    return gpa.dupe(u8, path);
}

pub fn decode(path: []const u8, file_bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    var max_dim: usize = 160;
    if (getenv("ZUER_GUI")) |val| {
        if (std.mem.eql(u8, std.mem.span(val), "1")) {
            max_dim = 4096; // Risoluzione di alta qualità per la GUI
        }
    }
    return decodeWithMax(path, file_bytes, filename, allocator, max_dim);
}

/// Tetto del tier coarse (miniature explorer): i pixel restituiti restano
/// piccoli anche se stb decodifica comunque a piena risoluzione in C.
pub const coarse_max_dim: usize = 512;

pub fn decodeWithMax(path: []const u8, file_bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator, max_dim: usize) Decoded {
    // I subprocess (SVG/ImageMagick) usano decoder.runCapture (fork/exec diretti),
    // quindi qui non serve l'io dell'host.
    //
    // Ordine dei motori, IDENTICO su ogni piattaforma salvo il codec di sistema:
    //   1. SVG: rsvg-convert (non su Windows), poi nanosvg (in processo, ovunque);
    //   2. WebP: libwebp (in processo, ovunque; anche i WebP animati: 1° fotogramma);
    //   3. ICO: parser in Zig, voci PNG/BMP decodificate con stb;
    //   4. stb_image: PNG, JPEG (con orientamento EXIF), GIF, BMP, TGA, PSD, HDR, PIC, PNM;
    //      i JPEG oltre `max_dim` prima dal codec che li riduce mentre decodifica
    //      (TurboJPEG su Linux, ImageIO su macOS, WIC su Windows);
    //   5. codec di sistema: ImageIO su macOS, WIC su Windows (TIFF, HEIC/AVIF…);
    //   6. ImageMagick, non su Windows (là `convert.exe` è lo strumento di sistema
    //      che converte i FILESYSTEM FAT in NTFS: mai lanciarlo).
    // La trasparenza reale (alpha non premoltiplicata) è conservata fino al
    // compositing finale (sfondo scelto dall'utente nella GUI, bianco in stampa).
    var last_err: anyerror = error.UnsupportedImageFormat;

    if (hasSvgExtension(filename)) {
        if (comptime !is_windows) {
            if (decodeWithRsvg(path, filename, max_dim, allocator)) |img| {
                return .{ .image = img };
            } else |_| {}
        }
        if (decodeSvgNano(file_bytes, filename, max_dim, allocator)) |img| {
            return .{ .image = img };
        } else |e| last_err = e;
    } else if (isWebp(file_bytes)) {
        if (decodeWebp(file_bytes, filename, max_dim, allocator)) |img| {
            return .{ .image = toSrgb(img, file_bytes, filename, allocator) };
        } else |e| last_err = e;
    } else if (isIco(file_bytes)) {
        if (decodeIco(file_bytes, filename, max_dim, allocator)) |img| {
            return .{ .image = img };
        } else |e| last_err = e;
    } else if (decodeNative(file_bytes, filename, max_dim, allocator)) |nat| {
        return .{ .image = if (nat.color_managed) nat.img else toSrgb(nat.img, file_bytes, filename, allocator) };
    } else |e| {
        last_err = e;
    }
    if (last_err == error.ImageTooLarge or last_err == error.OutOfMemory) return errResult(allocator, last_err, null);

    if (decodeSystem(file_bytes, filename, max_dim, allocator)) |sys| {
        // ImageIO su macOS converte già verso sRGB (`kCGColorSpaceSRGB`). Su
        // Windows WIC consegna di solito i valori del file; HEIF e AVIF coi colori
        // scritti come codici, HDR compreso, arrivano invece già in sRGB
        // (`color_managed`, vedi `wic_decode.c`).
        return .{ .image = if (sys.color_managed) sys.img else toSrgb(sys.img, file_bytes, filename, allocator) };
    } else |e| {
        if (e == error.ImageTooLarge or e == error.OutOfMemory) return errResult(allocator, e, null);
    }

    if (comptime is_windows) {
        // AVIF/HEIC in WIC esistono solo con le estensioni del Microsoft Store:
        // il messaggio dice quale manca invece di "formato non riconosciuto".
        if (isoBrand(file_bytes)) |brand| {
            const ext = if (brand == .avif) "AV1 Video Extension" else "HEIF Image Extensions + HEVC Video Extensions";
            const msg = decoder.allocTr(allocator, .{
                .it = "Errore caricamento immagine: {s} richiede il codec di Windows «{s}» (Microsoft Store)",
                .en = "Error loading image: {s} requires the Windows codec “{s}” (Microsoft Store)",
            }, .{ if (brand == .avif) "AVIF" else "HEIC/HEIF", ext }) catch "";
            return .{ .err = msg };
        }
        return errResult(allocator, last_err, null);
    }
    // Formati rari (TIFF, HEIC, JPEG XL, RAW…): ImageMagick, ma solo per ciò che
    // riconosciamo noi e con il coder imposto (vedi `magickCoder`). Per HEIC/AVIF
    // HDR (PQ/HLG) chiediamo 16 bit e mappiamo i toni subito, prima di ridurre a 8 bit.
    const coder = magickCoder(file_bytes, filename) orelse return errResult(allocator, last_err, null);
    const hdr_cicp: ?icc.Cicp = if (icc.cicp(file_bytes)) |c| (if (icc.isHdr(c)) c else null) else null;
    if (decodeWithImageMagick(path, coder, filename, max_dim, hdr_cicp, allocator)) |img| {
        return .{ .image = if (hdr_cicp != null) img else toSrgb(img, file_bytes, filename, allocator) };
    } else |im_err| {
        return errResult(allocator, last_err, im_err);
    }
}

const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;

/// Profilo colore incorporato nel file (ProPhoto, Adobe RGB, Display P3…) →
/// sRGB, sui pixel già ridotti: senza, un'immagine ProPhoto appare spenta e con
/// le tinte sbagliate (gli altri visualizzatori il profilo lo applicano). Best
/// effort: senza profilo, con un profilo già sRGB o non gestito, o senza memoria,
/// i pixel restano come sono. stb, libwebp, WIC e ImageMagick (con `pam:-`, anche
/// per HEIC e AVIF via libheif) danno tutti i valori del file senza conversione.
fn toSrgb(img: ImageData, file_bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) ImageData {
    // I RAW su base TIFF (DNG, NEF, CR2, ARW…) li rende ImageMagick già in sRGB:
    // il profilo della loro IFD0 descrive l'anteprima incorporata, non quei pixel.
    if (icc.isTiff(file_bytes)) {
        const ext = std.fs.path.extension(filename);
        if (!std.ascii.eqlIgnoreCase(ext, ".tif") and !std.ascii.eqlIgnoreCase(ext, ".tiff")) return img;
    }
    // Un profilo ICC, oppure i codici CICP (box `nclx` di HEIF/AVIF, chunk `cICP` dei PNG).
    const emb = icc.extract(allocator, file_bytes);
    defer if (emb) |e| e.deinit(allocator);
    const nclx = if (emb == null) icc.cicp(file_bytes) else null;
    if (emb == null and nclx == null) return img;
    if (nclx) |c| if (icc.isHdr(c)) {
        const hdr = allocator.create(icc.HdrTransform) catch return img;
        defer allocator.destroy(hdr);
        if (hdr.init(c)) hdr.apply8(@constCast(img.pixels));
        return img;
    };
    const t = allocator.create(icc.Transform) catch return img;
    defer allocator.destroy(t);
    const ok = if (emb) |e| icc.init(t, e.data) else icc.initCicp(t, nclx.?);
    // I pixel li ha appena allocati questo plugin (resizeToFit/ImageMagick/WIC):
    // `[]const` è solo il tipo dell'ABI verso l'host.
    if (ok) t.apply(@constCast(img.pixels));
    return img;
}

/// Tetto sui pixel di una singola immagine SORGENTE (verificato prima di
/// decodificare): ~150 megapixel = 600 MB di RGBA. Oltre, un errore chiaro invece
/// di un'allocazione che può esaurire la memoria della macchina.
pub const max_source_pixels: usize = 150_000_000;

fn errResult(allocator: std.mem.Allocator, err: anyerror, im_err: ?anyerror) Decoded {
    const reason: []const u8 = switch (err) {
        error.UnsupportedImageFormat => if (stbi_failure_reason()) |r| std.mem.span(r) else decoder.tr(.{ .it = "formato non riconosciuto", .en = "unrecognized format" }),
        error.ImageTooLarge => decoder.tr(.{
            .it = "immagine troppo grande (oltre 150 megapixel)",
            .en = "image too large (over 150 megapixels)",
        }),
        error.OutOfMemory => decoder.tr(.{ .it = "memoria esaurita", .en = "out of memory" }),
        else => @errorName(err),
    };
    const msg = if (im_err) |e|
        decoder.allocTr(allocator, .{
            .it = "Errore caricamento immagine: {s} (fallback ImageMagick: {s})",
            .en = "Error loading image: {s} (ImageMagick fallback: {s})",
        }, .{ reason, @errorName(e) }) catch ""
    else
        decoder.allocTr(allocator, .{ .it = "Errore caricamento immagine: {s}", .en = "Error loading image: {s}" }, .{reason}) catch "";
    return .{ .err = msg };
}

pub fn hasSvgExtension(filename: []const u8) bool {
    inline for (.{ ".svg", ".svgz" }) |ext| {
        if (filename.len >= ext.len) {
            const tail = filename[filename.len - ext.len ..];
            var eq = true;
            for (tail, ext) |a, b| {
                if (std.ascii.toLower(a) != b) eq = false;
            }
            if (eq) return true;
        }
    }
    return false;
}

/// Rasterizza l'SVG con librsvg in un PNG in memoria (adattato al box
/// max_dim×max_dim), poi lo decodifica con stb come qualsiasi altro PNG.
fn decodeWithRsvg(path: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    const svg_dim = svgDim(max_dim);
    var dim_buf: [16]u8 = undefined;
    const dim_str = try std.fmt.bufPrint(&dim_buf, "{d}", .{svg_dim});

    // Path assoluto: mai passare il path utente as-given a un subprocess.
    const abs_path = try absPath(allocator, path);
    defer allocator.free(abs_path);

    // Nessuno sfondo forzato: rsvg-convert emette un PNG con l'alpha reale
    // dell'SVG, che `decodeNative` conserva fino al compositing della vista.
    var result = try decoder.runCapture(allocator, &.{ "rsvg-convert", "--width", dim_str, "--height", dim_str, "--keep-aspect-ratio", "--format", "png", abs_path });
    defer result.deinit(allocator);

    if (result.exit_code != 0 or result.stdout.len == 0) return error.RsvgFailed;

    return (try decodeNative(result.stdout, filename, svg_dim, allocator)).img;
}

/// La rasterizzazione costa ~col quadrato del lato: a 4096 un SVG complesso può
/// prendere decine di secondi (35 s misurati con rsvg), mentre a 2048 è ~4× più
/// veloce con qualità indistinguibile a schermo. Lato SVG cappato a 2048 (i
/// raster restano al max_dim pieno). Override: ZUER_SVG_MAX.
fn svgDim(max_dim: usize) usize {
    var svg_dim: usize = @min(max_dim, 2048);
    if (getenv("ZUER_SVG_MAX")) |v| {
        if (std.fmt.parseInt(usize, std.mem.span(v), 10)) |m| {
            if (m > 0) svg_dim = m;
        } else |_| {}
    }
    return svg_dim;
}

// ── Codec in C compilati nel plugin (src/c/image_codecs.c, src/c/wic_decode.c) ──
extern fn zuer_img_free(p: ?*anyopaque) void;
extern fn zuer_webp_decode(data: [*]const u8, len: usize, max_pixels: c_int, out: *?[*]u8, w: *c_int, h: *c_int, ch: *c_int, has_alpha: *c_int) c_int;
extern fn zuer_svg_rgba(data: [*:0]u8, max_dim: c_int, out: *?[*]u8, w: *c_int, h: *c_int) c_int;
const wic = if (is_windows) struct {
    extern fn zuer_wic_rgba(
        data: [*]const u8,
        len: usize,
        max_pixels: c_int,
        max_dim: c_int,
        require_scaled: c_int,
        is_heif: c_int,
        is_tiff: c_int,
        out: *?[*]u8,
        w: *c_int,
        h: *c_int,
        orig_w: *c_int,
        orig_h: *c_int,
        already_srgb: *c_int,
        hdr_rows: ?*const fn (ctx: ?*anyopaque, src: [*]const f16, dst: [*]u8, n: usize) callconv(.c) void,
        hdr_ctx: ?*anyopaque,
    ) c_int;

    /// Da passare come `hdr_rows`; `ctx` è un `icc.ScRgbTransform`.
    fn hdrRows(ctx: ?*anyopaque, src: [*]const f16, dst: [*]u8, n: usize) callconv(.c) void {
        const t: *const icc.ScRgbTransform = @ptrCast(@alignCast(ctx.?));
        t.apply(src, dst, n);
    }
} else struct {};
const imageio = if (is_macos) @import("image_imageio.zig") else struct {};

/// `ZUER_IMAGE_SCALED=0` disattiva la decodifica già ridotta su macOS e Windows
/// (forza il percorso storico a piena risoluzione, per confronti di prestazione).
fn scaledDecodeEnabled() bool {
    if (getenv("ZUER_IMAGE_SCALED")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "0")) return false;
    }
    return true;
}

/// Pixel RGBA da un codec C (malloc): ridimensionati conservando la trasparenza.
fn finishC(rc: c_int, px: ?[*]u8, w: c_int, h: c_int, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    return finishCh(rc, px, 4, true, w, h, filename, max_dim, allocator);
}

fn finishCh(rc: c_int, px: ?[*]u8, ch: c_int, may_have_alpha: bool, w: c_int, h: c_int, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    switch (rc) {
        0 => {},
        -2 => return error.OutOfMemory,
        -3 => return error.ImageTooLarge,
        else => return error.UnsupportedImageFormat,
    }
    const p = px orelse return error.UnsupportedImageFormat;
    defer zuer_img_free(p);
    if (w <= 0 or h <= 0) return error.InvalidImageSize;
    if (ch != 3 and ch != 4) return error.UnsupportedImageFormat;
    return resizeToFit(p, @intCast(ch), may_have_alpha, @intCast(w), @intCast(h), 1, filename, max_dim, allocator);
}

fn decodeWebp(file_bytes: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    var px: ?[*]u8 = null;
    var w: c_int = 0;
    var h: c_int = 0;
    var ch: c_int = 0;
    var has_alpha: c_int = 0;
    const rc = zuer_webp_decode(file_bytes.ptr, file_bytes.len, @intCast(max_source_pixels), &px, &w, &h, &ch, &has_alpha);
    return finishCh(rc, px, ch, has_alpha != 0, w, h, filename, max_dim, allocator);
}

/// nanosvg: il parser lavora sul posto, quindi su una copia terminata da NUL.
/// `.svgz` (gzip) viene prima decompresso con la flate della std.
pub fn decodeSvgNano(file_bytes: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    const max_svg_bytes = 64 * 1024 * 1024;
    var text: []u8 = undefined;
    if (file_bytes.len >= 2 and file_bytes[0] == 0x1f and file_bytes[1] == 0x8b) {
        var in: std.Io.Reader = .fixed(file_bytes);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var dec: std.compress.flate.Decompress = .init(&in, .gzip, &window);
        // Il tetto vale MENTRE si decomprime: 10 MB di zeri compressi sono 10 GB.
        const raw = dec.reader.allocRemaining(allocator, .limited(max_svg_bytes)) catch |err| return switch (err) {
            error.StreamTooLong => error.ImageTooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnsupportedImageFormat,
        };
        defer allocator.free(raw);
        text = try allocator.alloc(u8, raw.len + 1);
        @memcpy(text[0 .. text.len - 1], raw);
    } else {
        if (file_bytes.len > max_svg_bytes) return error.ImageTooLarge;
        text = try allocator.alloc(u8, file_bytes.len + 1);
        @memcpy(text[0 .. text.len - 1], file_bytes);
    }
    defer allocator.free(text);
    text[text.len - 1] = 0;
    const dim = svgDim(max_dim);
    var px: ?[*]u8 = null;
    var w: c_int = 0;
    var h: c_int = 0;
    const rc = zuer_svg_rgba(text[0 .. text.len - 1 :0].ptr, @intCast(dim), &px, &w, &h);
    return finishC(rc, px, w, h, filename, dim, allocator);
}

const SystemImage = struct { img: ImageData, color_managed: bool };

/// Codec di sistema: ImageIO (macOS) o WIC (Windows). Altrove non c'è.
fn decodeSystem(file_bytes: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !SystemImage {
    if (comptime is_windows) {
        var px: ?[*]u8 = null;
        var w: c_int = 0;
        var h: c_int = 0;
        var orig_w: c_int = 0;
        var orig_h: c_int = 0;
        var already_srgb: c_int = 0;
        const is_heif: c_int = if (isoBrand(file_bytes) != null) 1 else 0;
        const is_tiff: c_int = if (icc.isTiff(file_bytes)) 1 else 0;
        // HEIF/AVIF con PQ o HLG: i toni li mappa `icc`, come sugli altri sistemi.
        const hdr: ?*icc.ScRgbTransform = blk: {
            if (is_heif == 0) break :blk null;
            const c = icc.cicp(file_bytes) orelse break :blk null;
            if (!icc.isHdr(c)) break :blk null;
            const t = try allocator.create(icc.ScRgbTransform);
            if (t.init(c)) break :blk t;
            allocator.destroy(t);
            break :blk null;
        };
        defer if (hdr) |t| allocator.destroy(t);
        const wic_max: c_int = if (scaledDecodeEnabled()) @intCast(@min(max_dim, std.math.maxInt(c_int))) else 0;
        const rc = wic.zuer_wic_rgba(
            file_bytes.ptr,
            file_bytes.len,
            @intCast(max_source_pixels),
            wic_max,
            0,
            is_heif,
            is_tiff,
            &px,
            &w,
            &h,
            &orig_w,
            &orig_h,
            &already_srgb,
            if (hdr != null) &wic.hdrRows else null,
            hdr,
        );
        var img = try finishC(rc, px, w, h, filename, max_dim, allocator);
        if (orig_w > 0 and orig_h > 0) {
            img.orig_width = @intCast(orig_w);
            img.orig_height = @intCast(orig_h);
        }
        return .{ .img = img, .color_managed = already_srgb != 0 };
    } else if (comptime is_macos) {
        const r = try imageio.decode(allocator, file_bytes, max_dim, max_source_pixels);
        if (r.width <= max_dim and r.height <= max_dim) {
            errdefer allocator.free(r.rgba);
            return .{ .img = .{
                .width = r.width,
                .height = r.height,
                .pixels = r.rgba,
                .name = try allocator.dupe(u8, filename),
                .has_alpha = r.has_alpha,
                .orig_width = r.orig_width,
                .orig_height = r.orig_height,
            }, .color_managed = true };
        }
        defer allocator.free(r.rgba);
        var img = try resizeToFit(r.rgba.ptr, 4, r.has_alpha, r.width, r.height, 1, filename, max_dim, allocator);
        if (r.orig_width > 0 and r.orig_height > 0) {
            img.orig_width = r.orig_width;
            img.orig_height = r.orig_height;
        }
        return .{ .img = img, .color_managed = true };
    } else return error.UnsupportedImageFormat;
}

fn decodeNative(file_bytes: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !SystemImage {
    if (file_bytes.len == 0 or file_bytes.len > std.math.maxInt(c_int)) return error.UnsupportedImageFormat;

    // Fast-path runtime (dlopen su Linux): TurboJPEG con IDCT scale-on-decode e
    // libspng SIMD. Quando le dimensioni stanno già entro `max_dim` e non c'è
    // rotazione EXIF, cedono direttamente il proprio buffer `[]align(4) u8` RGBA
    // senza alcuna copia intermedia.
    const orient = exif.orientation(file_bytes);
    if (try fast.decodeJpeg(allocator, file_bytes, max_dim, max_source_pixels, orient > 1)) |raw| {
        const ow_raw = if (raw.orig_width > 0) raw.orig_width else raw.width;
        const oh_raw = if (raw.orig_height > 0) raw.orig_height else raw.height;
        const ow: u32 = @intCast(if (orient >= 5) oh_raw else ow_raw);
        const oh: u32 = @intCast(if (orient >= 5) ow_raw else oh_raw);
        if (raw.channels == 4 and orient <= 1 and raw.width <= max_dim and raw.height <= max_dim) {
            errdefer allocator.free(raw.pixels);
            return .{ .img = .{
                .width = raw.width,
                .height = raw.height,
                .pixels = raw.pixels,
                .name = try allocator.dupe(u8, filename),
                .has_alpha = false,
                .orig_width = ow,
                .orig_height = oh,
            }, .color_managed = false };
        }
        defer allocator.free(raw.pixels);
        var img = try resizeToFit(raw.pixels.ptr, raw.channels, raw.has_alpha, raw.width, raw.height, orient, filename, max_dim, allocator);
        img.orig_width = ow;
        img.orig_height = oh;
        return .{ .img = img, .color_managed = false };
    }
    if (try fast.decodePng(allocator, file_bytes, max_dim, max_source_pixels)) |raw| {
        if (raw.channels == 4 and raw.width <= max_dim and raw.height <= max_dim) {
            errdefer allocator.free(raw.pixels);
            return .{ .img = .{
                .width = raw.width,
                .height = raw.height,
                .pixels = raw.pixels,
                .name = try allocator.dupe(u8, filename),
                .has_alpha = if (raw.has_alpha) fit.hasTransparency(raw.pixels) else false,
            }, .color_managed = false };
        }
        defer allocator.free(raw.pixels);
        return .{ .img = try resizeToFit(raw.pixels.ptr, raw.channels, raw.has_alpha, raw.width, raw.height, 1, filename, max_dim, allocator), .color_managed = false };
    }

    // JPEG grandi su macOS (ImageIO) e Windows (WIC con riduzione DCT): prima
    // di stb quando il lato lungo supera `max_dim`, escludendo CMYK/YCCK
    // (`components == 4`). Ogni fallimento o simbolo mancante (JPEG troncato,
    // Wine senza IWICBitmapSourceTransform, Darling senza Thumbnail) ripiega
    // su stb_image. `ZUER_IMAGE_SCALED=0` forza il percorso storico.
    if (comptime (is_macos or is_windows)) {
        if (scaledDecodeEnabled()) {
            if (exif.jpegHeader(file_bytes)) |jh| {
                const src_px = std.math.mul(usize, jh.width, jh.height) catch return error.ImageTooLarge;
                if (src_px > max_source_pixels) return error.ImageTooLarge;
                if ((jh.components == 1 or jh.components == 3) and @max(jh.width, jh.height) > max_dim) {
                    const ow: u32 = @intCast(if (orient >= 5) jh.height else jh.width);
                    const oh: u32 = @intCast(if (orient >= 5) jh.width else jh.height);
                    if (comptime is_macos) {
                        if (try imageio.decodeScaledJpeg(allocator, file_bytes, max_dim, max_source_pixels)) |r| {
                            // ImageIO applica già orientamento EXIF (`ThumbnailWithTransform`)
                            // e converte verso `kCGColorSpaceSRGB` (`color_managed = true`).
                            if (r.width <= max_dim and r.height <= max_dim) {
                                errdefer allocator.free(r.rgba);
                                return .{ .img = .{
                                    .width = r.width,
                                    .height = r.height,
                                    .pixels = r.rgba,
                                    .name = try allocator.dupe(u8, filename),
                                    .has_alpha = r.has_alpha,
                                    .orig_width = if (r.orig_width > 0) r.orig_width else ow,
                                    .orig_height = if (r.orig_height > 0) r.orig_height else oh,
                                }, .color_managed = true };
                            }
                            defer allocator.free(r.rgba);
                            var img = try resizeToFit(r.rgba.ptr, 4, r.has_alpha, r.width, r.height, 1, filename, max_dim, allocator);
                            img.orig_width = if (r.orig_width > 0) r.orig_width else ow;
                            img.orig_height = if (r.orig_height > 0) r.orig_height else oh;
                            return .{ .img = img, .color_managed = true };
                        }
                    } else if (comptime is_windows) {
                        var px: ?[*]u8 = null;
                        var w_c: c_int = 0;
                        var h_c: c_int = 0;
                        var orig_w_c: c_int = 0;
                        var orig_h_c: c_int = 0;
                        var already_srgb: c_int = 0;
                        const wic_max: c_int = @intCast(@min(max_dim, std.math.maxInt(c_int)));
                        const rc = wic.zuer_wic_rgba(
                            file_bytes.ptr,
                            file_bytes.len,
                            @intCast(max_source_pixels),
                            wic_max,
                            1,
                            0,
                            0,
                            &px,
                            &w_c,
                            &h_c,
                            &orig_w_c,
                            &orig_h_c,
                            &already_srgb,
                            null,
                            null,
                        );
                        switch (rc) {
                            0 => if (px) |p| {
                                defer zuer_img_free(p);
                                if (w_c > 0 and h_c > 0) {
                                    // WIC non applica EXIF né converte il profilo ICC:
                                    // `resizeToFit` orienta e riduce una volta sola, e
                                    // `decodeWithMax` applica `toSrgb` una volta sola.
                                    var img = try resizeToFit(p, 4, false, @intCast(w_c), @intCast(h_c), orient, filename, max_dim, allocator);
                                    img.orig_width = ow;
                                    img.orig_height = oh;
                                    return .{ .img = img, .color_managed = already_srgb != 0 };
                                }
                            },
                            -2 => return error.OutOfMemory,
                            -3 => return error.ImageTooLarge,
                            else => {},
                        }
                    }
                }
            }
        }
    }

    // Dimensioni dall'header PRIMA di decodificare: il tetto vale anche per stb.
    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    if (stbi_info_from_memory(file_bytes.ptr, @intCast(file_bytes.len), &w, &h, &channels) == 0)
        return error.UnsupportedImageFormat;
    if (w <= 0 or h <= 0) return error.InvalidImageSize;
    if (@as(usize, @intCast(w)) * @as(usize, @intCast(h)) > max_source_pixels) return error.ImageTooLarge;

    // Alfa solo se il file ce l'ha (grigio+alfa o RGBA): un JPEG o un PNG opaco a 3
    // canali costa un quarto di memoria in meno e niente composizione su bianco.
    const want: c_int = if (channels == 2 or channels == 4) 4 else 3;
    const data = stbi_load_from_memory(file_bytes.ptr, @intCast(file_bytes.len), &w, &h, &channels, want) orelse
        return error.UnsupportedImageFormat;
    defer stbi_image_free(data);

    if (w <= 0 or h <= 0) return error.InvalidImageSize;
    return .{
        .img = try resizeToFit(data, @intCast(want), want == 4, @intCast(w), @intCast(h), orient, filename, max_dim, allocator),
        .color_managed = false,
    };
}

/// Contenitore ISO-BMFF d'immagine (`....ftyp<brand>`): AVIF o HEIF.
fn isoBrand(b: []const u8) ?enum { avif, heif } {
    if (b.len < 12 or !std.mem.eql(u8, b[4..8], "ftyp")) return null;
    const brand = b[8..12];
    if (std.mem.eql(u8, brand, "avif") or std.mem.eql(u8, brand, "avis")) return .avif;
    inline for (.{ "heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1" }) |h| {
        if (std.mem.eql(u8, brand, h)) return .heif;
    }
    return null;
}

fn isWebp(b: []const u8) bool {
    return b.len >= 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP");
}

// ── ICO ─────────────────────────────────────────────────────────────────────
// Un contenitore di più immagini: si sceglie la più grande (a parità, quella con
// più bit per pixel). Una voce è un PNG intero oppure un DIB "nudo" (header
// BITMAPINFOHEADER con altezza raddoppiata, pixel XOR, poi la maschera AND a 1 bit).

fn isIco(b: []const u8) bool {
    return b.len >= 6 and b[0] == 0 and b[1] == 0 and b[2] == 1 and b[3] == 0 and
        std.mem.readInt(u16, b[4..6], .little) > 0;
}

fn decodeIco(bytes: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    const count = std.mem.readInt(u16, bytes[4..6], .little);
    var best: ?struct { off: usize, size: usize, area: usize, bpp: u16 } = null;
    for (0..count) |i| {
        const e = 6 + i * 16;
        if (e + 16 > bytes.len) break;
        const ew: usize = if (bytes[e] == 0) 256 else bytes[e];
        const eh: usize = if (bytes[e + 1] == 0) 256 else bytes[e + 1];
        const bpp = std.mem.readInt(u16, bytes[e + 6 ..][0..2], .little);
        const size = std.mem.readInt(u32, bytes[e + 8 ..][0..4], .little);
        const off = std.mem.readInt(u32, bytes[e + 12 ..][0..4], .little);
        if (size == 0 or off >= bytes.len or size > bytes.len - off) continue;
        const area = ew * eh;
        if (best == null or area > best.?.area or (area == best.?.area and bpp > best.?.bpp))
            best = .{ .off = off, .size = size, .area = area, .bpp = bpp };
    }
    const b = best orelse return error.UnsupportedImageFormat;
    const entry = bytes[b.off..][0..b.size];
    if (entry.len >= 8 and std.mem.eql(u8, entry[0..8], "\x89PNG\r\n\x1a\n"))
        return (try decodeNative(entry, filename, max_dim, allocator)).img;
    return decodeIcoDib(entry, filename, max_dim, allocator);
}

/// DIB di un'icona → file BMP ricostruito (header di 14 byte, altezza dimezzata)
/// decodificato da stb; poi la maschera AND rende trasparenti i pixel che la
/// richiedono (le icone a 32 bit hanno già l'alpha e la maschera si ignora).
fn decodeIcoDib(dib: []const u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    if (dib.len < 40) return error.UnsupportedImageFormat;
    const hdr_size = std.mem.readInt(u32, dib[0..4], .little);
    if (hdr_size < 40 or hdr_size > dib.len) return error.UnsupportedImageFormat;
    const w = std.mem.readInt(i32, dib[4..8], .little);
    const h2 = std.mem.readInt(i32, dib[8..12], .little);
    const bpp = std.mem.readInt(u16, dib[14..16], .little);
    const clr_used = std.mem.readInt(u32, dib[32..36], .little);
    if (w <= 0 or w > 4096 or h2 <= 0 or h2 > 8192 or @rem(h2, 2) != 0) return error.UnsupportedImageFormat;
    const uw: usize = @intCast(w);
    const uh: usize = @intCast(@divExact(h2, 2));
    const colors: usize = if (bpp <= 8) (if (clr_used != 0) clr_used else @as(usize, 1) << @intCast(bpp)) else clr_used;
    // `biClrUsed` viene dal file: una tavolozza ha al più 256 voci, e un valore
    // enorme farebbe uscire `pix_off` dai 32 bit dell'intestazione BMP.
    if (colors > 256) return error.UnsupportedImageFormat;
    const pix_off = 14 + hdr_size + colors * 4;
    const xor_row = ((uw * bpp + 31) / 32) * 4;
    const and_row = ((uw + 31) / 32) * 4;

    const bmp = try allocator.alloc(u8, 14 + dib.len);
    defer allocator.free(bmp);
    @memcpy(bmp[0..2], "BM");
    std.mem.writeInt(u32, bmp[2..6], @intCast(bmp.len), .little);
    std.mem.writeInt(u32, bmp[6..10], 0, .little);
    std.mem.writeInt(u32, bmp[10..14], @intCast(pix_off), .little);
    @memcpy(bmp[14..], dib);
    std.mem.writeInt(i32, bmp[14 + 8 ..][0..4], @intCast(uh), .little);

    var ow: c_int = 0;
    var oh: c_int = 0;
    var ch: c_int = 0;
    const data = stbi_load_from_memory(bmp.ptr, @intCast(bmp.len), &ow, &oh, &ch, 4) orelse
        return error.UnsupportedImageFormat;
    defer stbi_image_free(data);
    if (ow != w or oh != @as(c_int, @intCast(uh))) return error.UnsupportedImageFormat;

    // Maschera AND (righe dal basso verso l'alto): 1 = trasparente.
    const mask_off = pix_off - 14 + xor_row * uh;
    if (bpp < 32 and mask_off + and_row * uh <= dib.len) {
        for (0..uh) |y| {
            const row = dib[mask_off + (uh - 1 - y) * and_row ..][0..and_row];
            for (0..uw) |x| {
                if ((row[x / 8] >> @intCast(7 - x % 8)) & 1 != 0) data[(y * uw + x) * 4 + 3] = 0;
            }
        }
    }
    return resizeToFit(data, 4, true, uw, uh, 1, filename, max_dim, allocator);
}

/// Ridimensiona i pixel (`ch` = 3 RGB o 4 RGBA) per stare entro max_dim×max_dim
/// (media per area pesata per alpha se `may_have_alpha`, altrimenti media opaca
/// senza pesi), conservando la trasparenza e applicando l'orientamento EXIF
/// `orient` (1 = nessuno), in un buffer RGBA32 allineato a 4.
fn resizeToFit(src: [*]const u8, ch: usize, may_have_alpha: bool, src_w: usize, src_h: usize, orient: u8, filename: []const u8, max_dim: usize, allocator: std.mem.Allocator) !ImageData {
    const fw: f32 = @floatFromInt(src_w);
    const fh: f32 = @floatFromInt(src_h);
    const fmax: f32 = @floatFromInt(max_dim);
    const scale = @min(1.0, @min(fmax / fw, fmax / fh));

    // Dimensioni ridotte nello spazio della SORGENTE; l'orientamento le scambia dopo.
    const dst_w = @max(1, @as(usize, @intFromFloat(@round(fw * scale))));
    const dst_h = @max(1, @as(usize, @intFromFloat(@round(fh * scale))));
    const swap = orient >= 5 and orient <= 8;
    const out_w = if (swap) dst_h else dst_w;
    const out_h = if (swap) dst_w else dst_h;

    const name = try allocator.dupe(u8, filename);
    errdefer allocator.free(name);
    const pixels = try allocator.alignedAlloc(u8, .@"4", dst_w * dst_h * 4);
    errdefer allocator.free(pixels);
    const has_alpha = try fit.boxResize(allocator, src, ch, may_have_alpha, src_w, src_h, orient, dst_w, dst_h, pixels);

    const orig_w: u32 = @intCast(if (orient >= 5) src_h else src_w);
    const orig_h: u32 = @intCast(if (orient >= 5) src_w else src_h);
    return .{
        .width = out_w,
        .height = out_h,
        .pixels = pixels,
        .name = name,
        .has_alpha = has_alpha,
        .orig_width = orig_w,
        .orig_height = orig_h,
    };
}

const raw_exts = [_][]const u8{ "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "orf", "rw2", "raf", "pef", "srw", "x3f", "erf", "3fr", "mos", "mrw", "dcr", "kdc", "rwl", "iiq" };

fn extIs(filename: []const u8, comptime list: []const []const u8) bool {
    const ext = decoder.getExtension(filename);
    inline for (list) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Coder con cui passare il file a ImageMagick, o null se non ci va passato.
///
/// ImageMagick sceglie il coder dai BYTE del file, non dall'estensione: un
/// `foto.png` che contiene PostScript finirebbe a Ghostscript, un `.tif` con
/// dentro SVG al coder SVG e ai suoi delegati esterni — e basta aprire la
/// cartella, perché di qui passano anche le miniature. Quindi ci vanno solo i
/// formati che riconosciamo NOI (byte magici di detect.zig), e con il coder
/// scritto nell'argomento (`tiff:/percorso[0]`): col prefisso ImageMagick non
/// annusa più il contenuto, e un file che mente dà «improper image header».
fn magickCoder(file_bytes: []const u8, filename: []const u8) ?[]const u8 {
    const probe = file_bytes[0..@min(file_bytes.len, decoder.detect.probe_bytes)];
    switch (decoder.detect.detect(probe, file_bytes.len).format) {
        // Ciò che stb non regge (JPEG aritmetici, BMP RLE, PNG rari).
        .png => return "png",
        .jpeg => return "jpeg",
        .gif => return "gif",
        .bmp => return "bmp",
        .webp => return "webp",
        .ico => return "ico",
        .psd => return "psd",
        .hdr => return "hdr",
        .heif => return "heic",
        .avif => return "avif",
        .jxl => return "jxl",
        .jp2 => return if (probe[0] == 0xff) "j2k" else "jp2", // codestream nudo o contenitore
        .exr => return "exr",
        .dds => return "dds",
        // Molti RAW hanno il contenitore del TIFF (DNG, CR2, NEF, ARW…): il coder
        // dei RAW (libraw) li distingue da sé. Lo si sceglie solo se lo dice il nome.
        .tiff => return if (extIs(filename, &raw_exts)) "dng" else "tiff",
        .cr3 => return "dng",
        .unknown => {},
        // Riconosciuto, ma come altro (PDF, ZIP, eseguibile…): non è un'immagine.
        else => return null,
    }
    // BigTIFF (versione 43 invece di 42): detect.zig non lo conosce.
    if (std.mem.startsWith(u8, probe, "II+\x00") or std.mem.startsWith(u8, probe, "MM\x00+"))
        return if (extIs(filename, &raw_exts)) "dng" else "tiff";
    // Senza firma in detect.zig: i RAW con contenitore proprio (dal nome E dai
    // byte) e i formati che una firma non ce l'hanno (dal nome: con il coder
    // imposto un contenuto diverso viene solo rifiutato).
    if (extIs(filename, &raw_exts)) {
        inline for (.{ "IIRO", "IIRS", "MMOR", "IIU\x00", "FUJIFILM", "FOVb", "\x00MRM", "II\x1a\x00\x00\x00HEAPCCDR" }) |magic| {
            if (std.mem.startsWith(u8, probe, magic)) return "dng";
        }
        return null;
    }
    if (extIs(filename, &.{"tga"})) return "tga";
    if (extIs(filename, &.{ "pct", "pict" })) return "pict";
    if (extIs(filename, &.{"sgi"}) and std.mem.startsWith(u8, probe, "\x01\xda")) return "sgi";
    if (extIs(filename, &.{ "pnm", "pbm", "pgm", "ppm" }) and probe.len >= 2 and probe[0] == 'P') {
        if (probe[1] >= '1' and probe[1] <= '7') return "pnm";
        if (probe[1] == 'F' or probe[1] == 'f') return "pfm"; // in virgola mobile
    }
    // DIB senza l'intestazione di file del BMP: comincia dalla taglia
    // dell'intestazione dell'immagine (12, 40, 52, 56, 108 o 124).
    if (extIs(filename, &.{"dib"}) and probe.len >= 4) {
        const header_size = std.mem.readInt(u32, probe[0..4], .little);
        inline for (.{ 12, 40, 52, 56, 108, 124 }) |n| if (header_size == n) return "dib";
    }
    return null;
}

fn ppmToken(bytes: []const u8, pos: *usize) ![]const u8 {
    while (pos.* < bytes.len) {
        const c = bytes[pos.*];
        if (c == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') pos.* += 1;
        } else if (std.ascii.isWhitespace(c)) {
            pos.* += 1;
        } else break;
    }
    const start = pos.*;
    while (pos.* < bytes.len and !std.ascii.isWhitespace(bytes[pos.*])) pos.* += 1;
    if (pos.* == start) return error.IncompleteImagePixels;
    return bytes[start..pos.*];
}

const PamHeader = struct {
    width: usize,
    height: usize,
    depth: usize,
    maxval: usize,
    data_offset: usize,
};

/// Analizza l'intestazione P7 (PAM) emessa da ImageMagick e accetta solo i tipi
/// supportati (`BLACKANDWHITE`, `GRAYSCALE`, `RGB`, con o senza `_ALPHA`) con
/// `DEPTH` coerente. Qualsiasi altro `TUPLTYPE` (es. `CMYK`) o assente è rifiutato
/// come errore invece di essere interpretato come RGBA.
fn parsePamHeader(raw: []const u8) !PamHeader {
    var pos: usize = 0;
    const magic = try ppmToken(raw, &pos);
    if (!std.mem.eql(u8, magic, "P7")) return error.InvalidImageMetadata;
    var width: usize = 0;
    var height: usize = 0;
    var depth: usize = 0;
    var maxval: usize = 0;
    var tupltype: []const u8 = "";
    var end_hdr = false;
    while (pos < raw.len) {
        const line_start = pos;
        const nl = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse return error.InvalidImageMetadata;
        pos = nl + 1;
        const line = std.mem.trim(u8, raw[line_start..nl], " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.eql(u8, line, "ENDHDR")) {
            end_hdr = true;
            break;
        }
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const key = it.next() orelse continue;
        const val = it.next() orelse continue;
        if (std.mem.eql(u8, key, "WIDTH")) {
            width = std.fmt.parseInt(usize, val, 10) catch return error.InvalidImageMetadata;
        } else if (std.mem.eql(u8, key, "HEIGHT")) {
            height = std.fmt.parseInt(usize, val, 10) catch return error.InvalidImageMetadata;
        } else if (std.mem.eql(u8, key, "DEPTH")) {
            depth = std.fmt.parseInt(usize, val, 10) catch return error.InvalidImageMetadata;
        } else if (std.mem.eql(u8, key, "MAXVAL")) {
            maxval = std.fmt.parseInt(usize, val, 10) catch return error.InvalidImageMetadata;
        } else if (std.mem.eql(u8, key, "TUPLTYPE")) {
            tupltype = val;
        }
    }
    if (!end_hdr or width == 0 or height == 0 or tupltype.len == 0) return error.InvalidImageMetadata;
    const expected_depth: usize = if (std.mem.eql(u8, tupltype, "BLACKANDWHITE") or std.mem.eql(u8, tupltype, "GRAYSCALE"))
        1
    else if (std.mem.eql(u8, tupltype, "BLACKANDWHITE_ALPHA") or std.mem.eql(u8, tupltype, "GRAYSCALE_ALPHA"))
        2
    else if (std.mem.eql(u8, tupltype, "RGB"))
        3
    else if (std.mem.eql(u8, tupltype, "RGB_ALPHA"))
        4
    else
        return error.InvalidImageMetadata;
    if (depth != expected_depth) return error.InvalidImageMetadata;
    if ((std.mem.eql(u8, tupltype, "BLACKANDWHITE") or std.mem.eql(u8, tupltype, "BLACKANDWHITE_ALPHA")) and maxval != 1)
        return error.InvalidImageMetadata;
    return .{
        .width = width,
        .height = height,
        .depth = depth,
        .maxval = maxval,
        .data_offset = pos,
    };
}

fn decodeWithImageMagick(path: []const u8, coder: []const u8, filename: []const u8, max_dim: usize, hdr_cicp: ?icc.Cicp, allocator: std.mem.Allocator) !ImageData {
    // Coder imposto (vedi `magickCoder`) + path assoluto + selettore `[0]`
    // esplicito. `pam:-` (Netpbm P7) conserva il canale alpha quando presente,
    // supporta 8 e 16 bit e porta larghezza/altezza/profondità nell'intestazione.
    // `-colorspace sRGB` (dopo `-depth` e `-resize`, come faceva il coder `ppm:-`)
    // converte gli spazi non-RGB (CMYK, CIELab, YCbCr…) in sRGB senza toccare
    // i valori dei file RGB con profilo ICC/CICP o HDR a 16 bit (che passano
    // poi da `toSrgb` / `HdrTransform`).
    const abs_path = try absPath(allocator, path);
    defer allocator.free(abs_path);
    const first_frame = try std.fmt.allocPrint(allocator, "{s}:{s}[0]", .{ coder, abs_path });
    defer allocator.free(first_frame);

    var resize_buf: [32]u8 = undefined;
    const resize_str = try std.fmt.bufPrint(&resize_buf, "{d}x{d}>", .{ max_dim, max_dim });
    const depth_arg = if (hdr_cicp != null) "16" else "8";

    var convert_result = try decoder.runCapture(allocator, &.{ "convert", first_frame, "-depth", depth_arg, "-resize", resize_str, "-colorspace", "sRGB", "pam:-" });
    defer convert_result.deinit(allocator);
    if (convert_result.exit_code != 0) return error.ConvertProcessFailed;

    const raw = convert_result.stdout;
    const pam = try parsePamHeader(raw);
    const width = pam.width;
    const height = pam.height;
    const depth = pam.depth;
    const maxval = pam.maxval;
    const pos = pam.data_offset;
    if (width * height > max_source_pixels) return error.ImageTooLarge;
    const sample_bytes: usize = if (maxval > 255) 2 else 1;
    if (hdr_cicp != null and maxval != 65535) return error.InvalidImageMetadata;
    if (hdr_cicp == null and maxval != 255 and maxval != 1) return error.InvalidImageMetadata;
    const expected_bytes = width * height * depth * sample_bytes;
    if (pos > raw.len or raw.len - pos < expected_bytes) return error.IncompleteImagePixels;

    const name = try allocator.dupe(u8, filename);
    errdefer allocator.free(name);

    const out = try allocator.alignedAlloc(u8, .@"4", width * height * 4);
    errdefer allocator.free(out);
    const src = raw[pos .. pos + expected_bytes];
    const n = width * height;
    var has_alpha = false;

    if (hdr_cicp) |c| {
        const hdr = try allocator.create(icc.HdrTransform);
        defer allocator.destroy(hdr);
        if (!hdr.init(c)) return error.InvalidImageMetadata;
        if (depth == 3) {
            hdr.apply16BeTo8(src, out);
        } else if (depth == 4) {
            // Estrae RGB16 (6 byte/px) per la mappatura HDR e copia l'alpha
            // dal byte alto del 4° canale.
            const rgb16 = try allocator.alloc(u8, n * 6);
            defer allocator.free(rgb16);
            for (0..n) |i| {
                @memcpy(rgb16[i * 6 ..][0..6], src[i * 8 ..][0..6]);
            }
            hdr.apply16BeTo8(rgb16, out);
            for (0..n) |i| {
                const a = src[i * 8 + 6];
                out[i * 4 + 3] = a;
                if (a < 255) has_alpha = true;
            }
        } else {
            return error.InvalidImageMetadata;
        }
    } else {
        const scale1: u8 = if (maxval == 1) 255 else 1;
        switch (depth) {
            1 => for (0..n) |i| {
                const v = src[i] * scale1;
                out[i * 4 + 0] = v;
                out[i * 4 + 1] = v;
                out[i * 4 + 2] = v;
                out[i * 4 + 3] = 255;
            },
            2 => for (0..n) |i| {
                const v = src[i * 2] * scale1;
                const a = src[i * 2 + 1] * scale1;
                out[i * 4 + 0] = v;
                out[i * 4 + 1] = v;
                out[i * 4 + 2] = v;
                out[i * 4 + 3] = a;
                if (a < 255) has_alpha = true;
            },
            3 => for (0..n) |i| {
                out[i * 4 + 0] = src[i * 3 + 0];
                out[i * 4 + 1] = src[i * 3 + 1];
                out[i * 4 + 2] = src[i * 3 + 2];
                out[i * 4 + 3] = 255;
            },
            4 => {
                @memcpy(out, src);
                has_alpha = fit.hasTransparency(out);
            },
            else => unreachable,
        }
    }

    return .{
        .width = width,
        .height = height,
        .pixels = out,
        .name = name,
        .has_alpha = has_alpha,
    };
}

// In processo su ogni piattaforma: stb_image (PNG/JPEG/GIF/BMP/TGA/PSD/HDR/PIC/PNM),
// libwebp (WebP), nanosvg (SVG/SVGZ), il parser ICO. TIFF e AVIF passano dal codec
// di sistema (ImageIO su macOS, WIC su Windows) o da ImageMagick su Linux; così le
// ultime due righe della sua lista in formats.zig (vedi `decodeSystem`): su macOS
// ImageIO le apre tutte.
pub const plugin_name = "image";

fn decodeRequest(req: decoder.PluginRequest, coarse: bool) decoder.Decoded {
    const filename = std.fs.path.basename(req.path);
    const decoded = if (coarse)
        decodeWithMax(req.path, req.content, filename, req.allocator, coarse_max_dim)
    else
        decode(req.path, req.content, filename, req.allocator);
    // decode() non conserva i byte del file (stb copia i pixel nel buffer
    // ridimensionato, ImageMagick rilegge dal path): vanno liberati qui o
    // trapelano a ogni immagine.
    req.allocator.free(req.content);
    return decoded;
}

// (I subprocess usano fork/exec diretti, non l'io dell'host.)
pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    return decodeRequest(req, false);
}

/// Tier coarse: stessa pipeline ma pixel entro `coarse_max_dim` — per le
/// miniature (explorer) che a piena risoluzione peserebbero ~64 MB l'una.
pub fn pluginDecodeCoarse(req: decoder.PluginRequest) decoder.Decoded {
    return decodeRequest(req, true);
}

/// Ri-decode ad alta risoluzione per zoom profondo e copia PNG piena (#73):
/// `max_dim` è il lato massimo richiesto (clampato a 16384).
pub fn pluginDecodeHiRes(req: decoder.PluginRequest, max_dim: u32) decoder.Decoded {
    defer req.allocator.free(req.content);
    const filename = std.fs.path.basename(req.path);
    const dim: usize = std.math.clamp(max_dim, 512, 16384);
    return decodeWithMax(req.path, req.content, filename, req.allocator, dim);
}

comptime {
    decoder.exportPlugin(@This());
}
