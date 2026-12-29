//! Rasterizzazione PDF su macOS con CoreGraphics (CGPDFDocument): il motore PDF
//! del sistema, quindi nessuna dipendenza da distribuire (su Linux il plugin usa
//! poppler, che su un Mac non c'è). Solo API C: CoreGraphics e CoreFoundation si
//! aprono a runtime con dlopen alla prima pagina, così il plugin compila anche in
//! cross-compilazione senza SDK e un processo che non apre PDF non le carica.
//!
//! Stessa interfaccia del ramo poppler di pdf.zig: `pageCount` e `render`, pixel
//! RGB 8 bit, errori `NoPagesRendered` per una pagina oltre la fine (il chiamante
//! clampa e riprova). Ogni chiamata apre e rilascia il proprio documento: nessuno
//! stato condiviso fra i thread del plugin, nessun handle trattenuto.

const std = @import("std");
const doc_cache_mod = @import("pdf_doc_cache.zig");
const decoder = @import("decoder");

pub const Stamp = doc_cache_mod.Stamp;
pub const SearchRect = decoder.PdfSearchRect;

pub const Scale = union(enum) {
    /// Punti per pollice (`-r` di pdftoppm).
    dpi: u32,
    /// Lato lungo della pagina in pixel (`-scale-to` di pdftoppm).
    fit: u32,
};

pub const Raster = struct { width: usize, height: usize, pixels: []align(4) u8 };

const CFTypeRef = ?*anyopaque;
const CGFloat = f64;
const CGPoint = extern struct { x: CGFloat, y: CGFloat };
const CGSize = extern struct { width: CGFloat, height: CGFloat };
const CGRect = extern struct { origin: CGPoint, size: CGSize };

const kCGPDFCropBox: c_int = 1;
const kCGImageAlphaNoneSkipLast: u32 = 5; // RGBX, 32 bit per pixel
const kCGRenderingIntentDefault: c_int = 0;

const Api = struct {
    CFURLCreateFromFileSystemRepresentation: *const fn (CFTypeRef, [*]const u8, isize, bool) callconv(.c) CFTypeRef,
    CFRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGPDFDocumentCreateWithURL: *const fn (CFTypeRef) callconv(.c) CFTypeRef,
    CGPDFDocumentRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGPDFDocumentGetNumberOfPages: *const fn (CFTypeRef) callconv(.c) usize,
    CGPDFDocumentIsUnlocked: *const fn (CFTypeRef) callconv(.c) bool,
    CGPDFDocumentGetPage: *const fn (CFTypeRef, usize) callconv(.c) CFTypeRef,
    CGPDFPageGetBoxRect: *const fn (CFTypeRef, c_int) callconv(.c) CGRect,
    CGPDFPageGetRotationAngle: *const fn (CFTypeRef) callconv(.c) c_int,
    CGColorSpaceCreateDeviceRGB: *const fn () callconv(.c) CFTypeRef,
    CGColorSpaceRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGBitmapContextCreate: *const fn (?*anyopaque, usize, usize, usize, usize, CFTypeRef, u32) callconv(.c) CFTypeRef,
    CGContextRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGContextSetRGBFillColor: *const fn (CFTypeRef, CGFloat, CGFloat, CGFloat, CGFloat) callconv(.c) void,
    CGContextFillRect: *const fn (CFTypeRef, CGRect) callconv(.c) void,
    CGContextScaleCTM: *const fn (CFTypeRef, CGFloat, CGFloat) callconv(.c) void,
    CGContextTranslateCTM: *const fn (CFTypeRef, CGFloat, CGFloat) callconv(.c) void,
    CGContextRotateCTM: *const fn (CFTypeRef, CGFloat) callconv(.c) void,
    CGContextSetRenderingIntent: *const fn (CFTypeRef, c_int) callconv(.c) void,
    CGContextDrawPDFPage: *const fn (CFTypeRef, CFTypeRef) callconv(.c) void,
};

const cf_path = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
const cg_path = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics";

var api_lock: std.atomic.Value(bool) = .init(false);
var api: ?Api = null;
var api_failed = false;

/// Le due librerie restano aperte fino all'uscita: sono framework di sistema già
/// mappati dalla shared cache di dyld, chiuderli non libererebbe nulla.
fn getApi() !*const Api {
    while (api_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer api_lock.store(false, .release);
    if (api) |*a| return a;
    if (api_failed) return error.CoreGraphicsUnavailable;
    var cf = std.DynLib.open(cf_path) catch {
        api_failed = true;
        return error.CoreGraphicsUnavailable;
    };
    var cg = std.DynLib.open(cg_path) catch {
        cf.close();
        api_failed = true;
        return error.CoreGraphicsUnavailable;
    };
    var a: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, T| {
        const lib = if (comptime std.mem.startsWith(u8, name, "CF")) &cf else &cg;
        @field(a, name) = lib.lookup(T, name) orelse {
            api_failed = true;
            return error.CoreGraphicsUnavailable;
        };
    }
    api = a;
    return &api.?;
}

const Doc = struct {
    a: *const Api,
    doc: CFTypeRef,

    fn open(abs_path: []const u8) !Doc {
        const a = try getApi();
        const url = a.CFURLCreateFromFileSystemRepresentation(null, abs_path.ptr, @intCast(abs_path.len), false) orelse
            return error.PdfOpenFailed;
        defer a.CFRelease(url);
        const doc = a.CGPDFDocumentCreateWithURL(url) orelse return error.PdfOpenFailed;
        // Cifrato con password utente: CoreGraphics non lo apre senza.
        if (!a.CGPDFDocumentIsUnlocked(doc)) {
            a.CGPDFDocumentRelease(doc);
            return error.PdfEncrypted;
        }
        return .{ .a = a, .doc = doc };
    }

    fn close(self: Doc) void {
        self.a.CGPDFDocumentRelease(self.doc);
    }
};

var doc_cache: doc_cache_mod.DocCache(Doc, Doc.close, false) = .{};

/// Rilascia gli handle `CGPDFDocumentRef` in cache (`wait = false` su
/// navigazione, `wait = true` prima del `dlclose`).
pub fn releaseCache(wait: bool) void {
    if (wait) doc_cache.clear() else doc_cache.clearAsync();
}

pub fn pageCount(abs_path: []const u8, stamp: Stamp) !usize {
    const lease = try doc_cache.acquire(abs_path, stamp, Doc.open, .{abs_path});
    const n = lease.handle.a.CGPDFDocumentGetNumberOfPages(lease.handle.doc);
    if (n == 0) {
        doc_cache.invalidateLease(lease);
        return error.PdfNoPages;
    }
    doc_cache.releaseLease(lease);
    return n;
}

/// Rende la pagina `page` (1-based). `max_bytes` e `max_side` sono i tetti di
/// pdf.zig contro un MediaBox ostile: verificati PRIMA di allocare.
pub fn render(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, page: usize, scale: Scale, max_side: usize, max_bytes: usize) !Raster {
    // Il mutex della cache protegge solo la tabella degli slot: apertura,
    // rendering e chiusura avvengono fuori lock; uno slot in uso non viene mai
    // condiviso fra due thread (un secondo thread apre un handle privato).
    const lease = try doc_cache.acquire(abs_path, stamp, Doc.open, .{abs_path});
    var doc_invalid = false;
    defer if (doc_invalid) doc_cache.invalidateLease(lease) else doc_cache.releaseLease(lease);

    const a = lease.handle.a;
    const total = a.CGPDFDocumentGetNumberOfPages(lease.handle.doc);
    if (page < 1 or page > total) return error.NoPagesRendered;
    const pg = a.CGPDFDocumentGetPage(lease.handle.doc, page) orelse return error.NoPagesRendered;

    const box = a.CGPDFPageGetBoxRect(pg, kCGPDFCropBox);
    const bw = box.size.width;
    const bh = box.size.height;
    if (!(bw > 0 and bh > 0)) {
        doc_invalid = true;
        return error.PdfBadPage;
    }
    // /Rotate: multiplo di 90, in senso orario.
    const rot: u32 = @intCast(@mod(a.CGPDFPageGetRotationAngle(pg), 360));
    const swap = rot == 90 or rot == 270;
    const ow = if (swap) bh else bw; // in punti
    const oh = if (swap) bw else bh;

    const s: f64 = switch (scale) {
        .dpi => |dpi| @as(f64, @floatFromInt(dpi)) / 72.0,
        .fit => |side| @as(f64, @floatFromInt(side)) / @max(ow, oh),
    };
    // Come pdftoppm: per eccesso, ma senza che l'errore di arrotondamento di
    // 792 × 150/72 = 1650,000…01 aggiunga una riga (1651).
    const wf = @ceil(ow * s - 1e-6);
    const hf = @ceil(oh * s - 1e-6);
    if (!(wf >= 1 and hf >= 1) or wf > @as(f64, @floatFromInt(max_side)) or hf > @as(f64, @floatFromInt(max_side)))
        return error.PdfPageTooLarge;
    const w: usize = @intFromFloat(wf);
    const h: usize = @intFromFloat(hf);
    const rgba_len = std.math.mul(usize, w * h, 4) catch return error.PdfPageTooLarge;
    if (rgba_len > max_bytes) return error.PdfPageTooLarge;

    // Disegna direttamente nel buffer RGBA32 finale (`kCGImageAlphaNoneSkipLast`
    // su sfondo bianco opaco → nessuna premoltiplicazione né secondo buffer).
    const stride = w * 4;
    const rgba = try gpa.alignedAlloc(u8, .@"4", rgba_len);
    errdefer gpa.free(rgba);
    const cs = a.CGColorSpaceCreateDeviceRGB() orelse return error.PdfRenderFailed;
    defer a.CGColorSpaceRelease(cs);
    const ctx = a.CGBitmapContextCreate(rgba.ptr, w, h, 8, stride, cs, kCGImageAlphaNoneSkipLast) orelse
        return error.PdfRenderFailed;
    defer a.CGContextRelease(ctx);

    // Fondo bianco (la pagina PDF è trasparente dove non disegna nulla).
    a.CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    a.CGContextFillRect(ctx, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = wf, .height = hf } });
    a.CGContextSetRenderingIntent(ctx, kCGRenderingIntentDefault);

    // Spazio pagina → pixel (CoreGraphics ha l'asse y verso l'alto e applica per
    // prima l'ULTIMA trasformazione): origine del CropBox in (0,0), rotazione
    // oraria di /Rotate riportata nel quadrante positivo, poi la scala.
    a.CGContextScaleCTM(ctx, s, s);
    switch (rot) {
        90 => {
            a.CGContextTranslateCTM(ctx, 0, bw);
            a.CGContextRotateCTM(ctx, -std.math.pi / 2.0);
        },
        180 => {
            a.CGContextTranslateCTM(ctx, bw, bh);
            a.CGContextRotateCTM(ctx, -std.math.pi);
        },
        270 => {
            a.CGContextTranslateCTM(ctx, bh, 0);
            a.CGContextRotateCTM(ctx, -3.0 * std.math.pi / 2.0);
        },
        else => {},
    }
    a.CGContextTranslateCTM(ctx, -box.origin.x, -box.origin.y);
    a.CGContextDrawPDFPage(ctx, pg);

    // `NoneSkipLast` lascia il 4° byte indefinito: garantiamo A = 255 sul posto.
    for (0..w * h) |i| rgba[i * 4 + 3] = 255;
    return .{ .width = w, .height = h, .pixels = rgba };
}

/// CoreGraphics non offre un'API di ricerca testuale (servirebbe PDFKit via
/// runtime Objective-C, non verificabile in cross-compilazione senza un Mac).
/// La ricerca PDF su macOS resta quindi disattivata in modo esplicito.
pub fn searchPage(
    _: std.mem.Allocator,
    _: []const u8,
    _: Stamp,
    _: usize,
    _: []const u8,
    _: bool,
) ![]SearchRect {
    return error.Unsupported;
}
