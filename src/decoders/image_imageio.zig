//! Codec immagine di sistema su macOS (ImageIO): il ripiego per i formati che
//! stb_image, libwebp e nanosvg non coprono (TIFF, HEIC, AVIF, JPEG 2000, ICNS…)
//! e il percorso di decodifica già ridotta per i JPEG grandi (> `max_dim`). Solo
//! API C: ImageIO, CoreGraphics e CoreFoundation si aprono a runtime alla prima
//! immagine (come in pdf_coregraphics.zig), quindi nessun link e nessun SDK in
//! cross-build.
//!
//! Prima di decodificare interroga `CGImageSourceCopyPropertiesAtIndex` (se i
//! simboli facoltativi sono presenti) per conoscere le dimensioni originali del
//! file e l'orientamento EXIF: così `max_pixels` viene controllato PRIMA di
//! decodificare o allocare, e `orig_width`/`orig_height` (scambiate per gli
//! orientamenti 5–8) restano disponibili per zoom profondo e copia piena.
//!
//! Si chiede a ImageIO una miniatura del lato richiesto con la trasformazione EXIF
//! applicata (`CGImageSourceCreateThumbnailAtIndex`): le foto HEIC/RAW/JPEG escono
//! dritte e un file da 50 MP si decodifica già ridotto. Se la miniatura fallisce,
//! `decode` ripiega sull'immagine intera mentre `decodeScaledJpeg` ritorna `null`
//! così `image.zig` ripiega su stb_image.
//!
//! I pixel conservano la trasparenza reale: il contesto viene azzerato prima di
//! disegnare l'immagine e i canali premoltiplicati (`kCGImageAlphaPremultipliedLast`)
//! vengono riconvertiti a straight RGBA, allocati con `gpa`.

const std = @import("std");

pub const Raster = struct {
    width: usize,
    height: usize,
    rgba: []align(4) u8,
    has_alpha: bool,
    /// Dimensioni originali del file (scambiate per orientamento EXIF 5–8 se
    /// applicato dalla trasformazione), oppure 0 se i metadati non erano disponibili.
    orig_width: u32 = 0,
    orig_height: u32 = 0,
};

const CFTypeRef = ?*anyopaque;
const CGFloat = f64;
const CGRect = extern struct { x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat };
const kCGImageAlphaPremultipliedLast: u32 = 1;

/// Simboli indispensabili: se ne manca uno ImageIO è inutilizzabile.
const Core = struct {
    CFDataCreate: *const fn (CFTypeRef, [*]const u8, isize) callconv(.c) CFTypeRef,
    CFRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGImageSourceCreateWithData: *const fn (CFTypeRef, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageSourceGetCount: *const fn (CFTypeRef) callconv(.c) usize,
    CGImageSourceCreateImageAtIndex: *const fn (CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageGetWidth: *const fn (CFTypeRef) callconv(.c) usize,
    CGImageGetHeight: *const fn (CFTypeRef) callconv(.c) usize,
    CGImageRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGColorSpaceCreateDeviceRGB: *const fn () callconv(.c) CFTypeRef,
    CGColorSpaceRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGBitmapContextCreate: *const fn (?*anyopaque, usize, usize, usize, usize, CFTypeRef, u32) callconv(.c) CFTypeRef,
    CGContextRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGContextDrawImage: *const fn (CFTypeRef, CGRect, CFTypeRef) callconv(.c) void,
};

/// Miniatura con orientamento: facoltativa (Darling non ha
/// `CGImageSourceCreateThumbnailAtIndex`), senza si decodifica l'immagine intera.
const Thumb = struct {
    CGImageSourceCreateThumbnailAtIndex: *const fn (CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CFDictionaryCreate: *const fn (CFTypeRef, [*]const CFTypeRef, [*]const CFTypeRef, isize, *const anyopaque, *const anyopaque) callconv(.c) CFTypeRef,
    CFNumberCreate: *const fn (CFTypeRef, isize, *const anyopaque) callconv(.c) CFTypeRef,
    // Costanti (simboli di DATI: `lookup` dà il loro indirizzo).
    kCFTypeDictionaryKeyCallBacks: *const anyopaque,
    kCFTypeDictionaryValueCallBacks: *const anyopaque,
    kCFBooleanTrue: *const CFTypeRef,
    kCGImageSourceCreateThumbnailFromImageAlways: *const CFTypeRef,
    kCGImageSourceCreateThumbnailWithTransform: *const CFTypeRef,
    kCGImageSourceThumbnailMaxPixelSize: *const CFTypeRef,
};

/// Metadati dall'header prima della decodifica: dimensioni originali e
/// orientamento EXIF. Facoltativi come `Thumb` per tollerare runtime parziali.
const Props = struct {
    CGImageSourceCopyPropertiesAtIndex: *const fn (CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CFDictionaryGetValue: *const fn (CFTypeRef, CFTypeRef) callconv(.c) CFTypeRef,
    CFNumberGetValue: *const fn (CFTypeRef, isize, *anyopaque) callconv(.c) u8,
    CFGetTypeID: *const fn (CFTypeRef) callconv(.c) usize,
    CFNumberGetTypeID: *const fn () callconv(.c) usize,
    kCGImagePropertyPixelWidth: *const CFTypeRef,
    kCGImagePropertyPixelHeight: *const CFTypeRef,
    kCGImagePropertyOrientation: *const CFTypeRef,
};

/// Spazio colore sRGB esplicito: preferito a `DeviceRGB` così su macOS
/// CoreGraphics converte verso sRGB definito (uguale a Linux e Windows) invece
/// che verso lo spazio del dispositivo. Facoltativo per tollerare runtime parziali.
const Srgb = struct {
    CGColorSpaceCreateWithName: *const fn (CFTypeRef) callconv(.c) CFTypeRef,
    kCGColorSpaceSRGB: *const CFTypeRef,
};

/// Pool di autorelease del runtime Objective-C. ImageIO e CoreGraphics vi lasciano
/// oggetti temporanei (anche i pixel della miniatura) che si liberano solo allo
/// svuotamento: i thread che decodificano non hanno un run loop che lo faccia, e
/// senza un pool nostro la memoria crescerebbe a ogni immagine.
const Pool = struct {
    objc_autoreleasePoolPush: *const fn () callconv(.c) ?*anyopaque,
    objc_autoreleasePoolPop: *const fn (?*anyopaque) callconv(.c) void,
};

const Api = struct { core: Core, thumb: ?Thumb, props: ?Props, srgb: ?Srgb, pool: ?Pool };

const PoolScope = struct {
    pool: ?*const Pool,
    token: ?*anyopaque,

    fn begin(a: *const Api) PoolScope {
        const p = if (a.pool) |*x| x else return .{ .pool = null, .token = null };
        return .{ .pool = p, .token = p.objc_autoreleasePoolPush() };
    }

    fn end(self: PoolScope) void {
        if (self.pool) |p| p.objc_autoreleasePoolPop(self.token);
    }
};

const kCFNumberSInt64Type: isize = 4;
const kCFNumberFloat64Type: isize = 6;

const libs = [_][]const u8{
    "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
    "/System/Library/Frameworks/ImageIO.framework/ImageIO",
    "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
};

var api_lock: std.atomic.Value(bool) = .init(false);
var api: ?Api = null;
var api_failed = false;

fn getApi() !*const Api {
    while (api_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer api_lock.store(false, .release);
    if (api) |*a| return a;
    if (api_failed) return error.ImageIoUnavailable;
    api_failed = true;
    var handles: [libs.len]std.DynLib = undefined;
    for (libs, 0..) |p, i| handles[i] = std.DynLib.open(p) catch return error.ImageIoUnavailable;
    api = .{
        .core = lookupAll(Core, &handles) orelse return error.ImageIoUnavailable,
        .thumb = lookupAll(Thumb, &handles),
        .props = lookupAll(Props, &handles),
        .srgb = lookupAll(Srgb, &handles),
        .pool = lookupPool(),
    };
    api_failed = false;
    return &api.?;
}

/// Tutti i simboli di `S` (null se ne manca anche uno solo).
fn lookupAll(comptime S: type, handles: *[libs.len]std.DynLib) ?S {
    var out: S = undefined;
    inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, T| {
        const lib = if (comptime std.mem.startsWith(u8, name, "CF") or std.mem.startsWith(u8, name, "kCF"))
            &handles[0]
        else if (comptime std.mem.startsWith(u8, name, "CGImageSource") or
            std.mem.startsWith(u8, name, "kCGImageSource") or
            std.mem.startsWith(u8, name, "kCGImageProperty"))
            &handles[1]
        else
            &handles[2];
        @field(out, name) = lib.lookup(T, name) orelse return null;
    }
    return out;
}

fn lookupPool() ?Pool {
    var lib = std.DynLib.open("/usr/lib/libobjc.A.dylib") catch return null;
    return .{
        .objc_autoreleasePoolPush = lib.lookup(@FieldType(Pool, "objc_autoreleasePoolPush"), "objc_autoreleasePoolPush") orelse return null,
        .objc_autoreleasePoolPop = lib.lookup(@FieldType(Pool, "objc_autoreleasePoolPop"), "objc_autoreleasePoolPop") orelse return null,
    };
}

const SourceProps = struct {
    width: usize = 0,
    height: usize = 0,
    orient: u8 = 1,
};

fn dictNumber(p: *const Props, dict: CFTypeRef, key: CFTypeRef) ?usize {
    const val = p.CFDictionaryGetValue(dict, key) orelse return null;
    if (p.CFGetTypeID(val) != p.CFNumberGetTypeID()) return null;
    var i: i64 = 0;
    if (p.CFNumberGetValue(val, kCFNumberSInt64Type, &i) != 0) {
        return if (i > 0) @intCast(i) else null;
    }
    var f: f64 = 0;
    if (p.CFNumberGetValue(val, kCFNumberFloat64Type, &f) != 0) {
        if (std.math.isFinite(f) and f >= 1.0 and f <= @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
            return @intFromFloat(@round(f));
        }
    }
    return null;
}

fn readProps(c: *const Core, p: *const Props, src: CFTypeRef) SourceProps {
    const dict = p.CGImageSourceCopyPropertiesAtIndex(src, 0, null) orelse return .{};
    defer c.CFRelease(dict);
    const w = dictNumber(p, dict, p.kCGImagePropertyPixelWidth.*) orelse 0;
    const h = dictNumber(p, dict, p.kCGImagePropertyPixelHeight.*) orelse 0;
    const o_raw = dictNumber(p, dict, p.kCGImagePropertyOrientation.*) orelse 1;
    const orient: u8 = if (o_raw >= 1 and o_raw <= 8) @intCast(o_raw) else 1;
    return .{ .width = w, .height = h, .orient = orient };
}

fn origDimsFromProps(sp: SourceProps, applied_transform: bool, fallback_w: usize, fallback_h: usize, allow_fallback: bool) struct { w: u32, h: u32 } {
    if (sp.width > 0 and sp.height > 0) {
        const swap = applied_transform and sp.orient >= 5 and sp.orient <= 8;
        const ow = if (swap) sp.height else sp.width;
        const oh = if (swap) sp.width else sp.height;
        return .{
            .w = std.math.cast(u32, ow) orelse 0,
            .h = std.math.cast(u32, oh) orelse 0,
        };
    }
    if (allow_fallback) {
        return .{
            .w = std.math.cast(u32, fallback_w) orelse 0,
            .h = std.math.cast(u32, fallback_h) orelse 0,
        };
    }
    return .{ .w = 0, .h = 0 };
}

/// Miniatura ImageIO di lato massimo `max_dim`, orientamento EXIF applicato.
fn thumbnail(c: *const Core, a: *const Thumb, src: CFTypeRef, max_dim: usize) CFTypeRef {
    const side: i64 = @intCast(@max(max_dim, 1));
    const num = a.CFNumberCreate(null, kCFNumberSInt64Type, &side) orelse return null;
    defer c.CFRelease(num);
    const yes = a.kCFBooleanTrue.*;
    const keys = [_]CFTypeRef{ a.kCGImageSourceCreateThumbnailFromImageAlways.*, a.kCGImageSourceCreateThumbnailWithTransform.*, a.kCGImageSourceThumbnailMaxPixelSize.* };
    const vals = [_]CFTypeRef{ yes, yes, num };
    const opts = a.CFDictionaryCreate(null, &keys, &vals, keys.len, a.kCFTypeDictionaryKeyCallBacks, a.kCFTypeDictionaryValueCallBacks) orelse return null;
    defer c.CFRelease(opts);
    return a.CGImageSourceCreateThumbnailAtIndex(src, 0, opts);
}

fn drawImage(gpa: std.mem.Allocator, a: *const Core, img: CFTypeRef, w: usize, h: usize, cs: CFTypeRef) !struct { rgba: []align(4) u8, has_alpha: bool } {
    const total = std.math.mul(usize, w * h, 4) catch return error.ImageTooLarge;
    const rgba = try gpa.alignedAlloc(u8, .@"4", total);
    errdefer gpa.free(rgba);
    @memset(rgba, 0);
    const ctx = a.CGBitmapContextCreate(rgba.ptr, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast) orelse
        return error.ImageIoFailed;
    defer a.CGContextRelease(ctx);
    const rect: CGRect = .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) };
    a.CGContextDrawImage(ctx, rect, img);

    // CoreGraphics scrive RGB premoltiplicati per alpha: riconverti a straight RGBA.
    var has_alpha = false;
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) {
        const al = rgba[i + 3];
        if (al < 255) {
            has_alpha = true;
            if (al == 0) {
                rgba[i + 0] = 0;
                rgba[i + 1] = 0;
                rgba[i + 2] = 0;
            } else {
                inline for (0..3) |c| {
                    const v = (@as(u32, rgba[i + c]) * 255 + al / 2) / al;
                    rgba[i + c] = @intCast(@min(v, 255));
                }
            }
        }
    }
    return .{ .rgba = rgba, .has_alpha = has_alpha };
}

/// Primo fotogramma di `bytes`, lato massimo `max_dim` (orientamento applicato).
/// `max_pixels` è verificato prima di decodificare quando `Props` è disponibile,
/// e comunque prima di allocare il buffer RGBA.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, max_dim: usize, max_pixels: usize) !Raster {
    const api_ = try getApi();
    const pool = PoolScope.begin(api_);
    defer pool.end(); // per ultimo, dopo i CFRelease qui sotto
    const a = &api_.core;
    const data = a.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer a.CFRelease(data);
    const src = a.CGImageSourceCreateWithData(data, null) orelse return error.UnsupportedImageFormat;
    defer a.CFRelease(src);
    if (a.CGImageSourceGetCount(src) == 0) return error.UnsupportedImageFormat;

    const sp = if (api_.props) |*p| readProps(a, p, src) else SourceProps{};
    if (sp.width > 0 and sp.height > 0) {
        const src_px = std.math.mul(usize, sp.width, sp.height) catch return error.ImageTooLarge;
        if (src_px > max_pixels) return error.ImageTooLarge;
    }

    const thumb = if (api_.thumb) |*t| thumbnail(a, t, src, max_dim) else null;
    const used_thumb = thumb != null;
    const img = thumb orelse
        a.CGImageSourceCreateImageAtIndex(src, 0, null) orelse return error.UnsupportedImageFormat;
    defer a.CGImageRelease(img);
    const w = a.CGImageGetWidth(img);
    const h = a.CGImageGetHeight(img);
    if (w == 0 or h == 0) return error.InvalidImageSize;
    const out_px = std.math.mul(usize, w, h) catch return error.ImageTooLarge;
    if (out_px > max_pixels) return error.ImageTooLarge;

    const cs = (if (api_.srgb) |*s| s.CGColorSpaceCreateWithName(s.kCGColorSpaceSRGB.*) else null) orelse
        a.CGColorSpaceCreateDeviceRGB() orelse return error.ImageIoFailed;
    defer a.CGColorSpaceRelease(cs);

    const drawn = try drawImage(gpa, a, img, w, h, cs);
    const orig = origDimsFromProps(sp, used_thumb, w, h, !used_thumb);
    return .{
        .width = w,
        .height = h,
        .rgba = drawn.rgba,
        .has_alpha = drawn.has_alpha,
        .orig_width = orig.w,
        .orig_height = orig.h,
    };
}

/// Decodifica ridotta di un JPEG grande su macOS (lato lungo > `max_dim`):
/// usa `CGImageSourceCreateThumbnailAtIndex` con trasformazione EXIF e spazio
/// colore `kCGColorSpaceSRGB` esplicito. Se i simboli facoltativi (`Thumb` o
/// `Srgb`) mancano (es. Darling) o ImageIO rifiuta il file (es. JPEG troncato),
/// ritorna `null` così `image.zig` ripiega su stb_image.
pub fn decodeScaledJpeg(gpa: std.mem.Allocator, bytes: []const u8, max_dim: usize, max_pixels: usize) error{ ImageTooLarge, OutOfMemory }!?Raster {
    const api_ = getApi() catch return null;
    const pool = PoolScope.begin(api_);
    defer pool.end(); // per ultimo, dopo i CFRelease qui sotto
    const a = &api_.core;
    const t = if (api_.thumb) |*th| th else return null;
    const srgb = if (api_.srgb) |*sr| sr else return null;

    const data = a.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer a.CFRelease(data);
    const src = a.CGImageSourceCreateWithData(data, null) orelse return null;
    defer a.CFRelease(src);
    if (a.CGImageSourceGetCount(src) == 0) return null;

    const sp = if (api_.props) |*p| readProps(a, p, src) else SourceProps{};
    if (sp.width > 0 and sp.height > 0) {
        const src_px = std.math.mul(usize, sp.width, sp.height) catch return error.ImageTooLarge;
        if (src_px > max_pixels) return error.ImageTooLarge;
    }

    const img = thumbnail(a, t, src, max_dim) orelse return null;
    defer a.CGImageRelease(img);
    const w = a.CGImageGetWidth(img);
    const h = a.CGImageGetHeight(img);
    if (w == 0 or h == 0) return null;
    const out_px = std.math.mul(usize, w, h) catch return error.ImageTooLarge;
    if (out_px > max_pixels) return error.ImageTooLarge;

    const cs = srgb.CGColorSpaceCreateWithName(srgb.kCGColorSpaceSRGB.*) orelse return null;
    defer a.CGColorSpaceRelease(cs);

    const drawn = drawImage(gpa, a, img, w, h, cs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ImageTooLarge => return error.ImageTooLarge,
        else => return null,
    };
    const orig = origDimsFromProps(sp, true, w, h, false);
    return .{
        .width = w,
        .height = h,
        .rgba = drawn.rgba,
        .has_alpha = drawn.has_alpha,
        .orig_width = orig.w,
        .orig_height = orig.h,
    };
}
