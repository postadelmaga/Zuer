//! Fast-path di decodifica immagini via `dlopen` (solo Linux desktop):
//! - **JPEG**: `libturbojpeg.so.0` con IDCT scale-on-decode (1/8, 1/4, 1/2…),
//!   che su miniature (max_dim = 512) e foto da decine di MP evita di decodificare
//!   l'85–95% dei blocchi DCT poi scartati dal downscale;
//! - **PNG**: `libspng.so.0` con filtri SIMD (SSE4.1/AVX2/NEON).
//!
//! Nessuna dipendenza a build-time né a runtime: se la libreria di sistema non
//! è installata o rifiuta il file (es. JPEG CMYK), ritorna `null` e `image.zig`
//! ripiega senza errori su `stb_image`.

const std = @import("std");
const builtin = @import("builtin");

const enabled = builtin.os.tag == .linux and builtin.abi != .android;

pub const RawPixels = struct {
    /// Pixel RGB24 (`channels = 3`, quando il buffer passerà da `boxResize`) o
    /// RGBA32 (`channels = 4`, ceduto zero-copy a `ImageData.pixels` quando non
    /// servono resize/EXIF), sempre allineati a 4.
    pixels: []align(4) u8,
    width: usize,
    height: usize,
    channels: usize, // 3 (RGB) o 4 (RGBA)
    has_alpha: bool,
    /// Dimensioni sorgente prima di eventuale scaling IDCT (0 = uguale a width/height).
    orig_width: usize = 0,
    orig_height: usize = 0,
};

// ── dlopen/dlsym (mai riferire extern fn delle librerie opzionali) ──────────
const RTLD_LAZY: c_int = 1;
const RTLD_LOCAL: c_int = 0;

fn dlOpen(name: [*:0]const u8) ?*anyopaque {
    if (comptime !enabled) return null;
    const c = struct {
        extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
    };
    return c.dlopen(name, RTLD_LAZY | RTLD_LOCAL);
}

fn dlSym(comptime T: type, handle: *anyopaque, name: [*:0]const u8) ?T {
    if (comptime !enabled) return null;
    const c = struct {
        extern "c" fn dlsym(h: *anyopaque, sym: [*:0]const u8) ?*anyopaque;
    };
    const p = c.dlsym(handle, name) orelse return null;
    return @ptrCast(@alignCast(p));
}

// ── libturbojpeg.so.0 ───────────────────────────────────────────────────────
const TjScalingFactor = extern struct { num: c_int, denom: c_int };
const TJPF_RGB: c_int = 0; // 3 byte/px quando il buffer passerà da `boxResize`
const TJPF_RGBA: c_int = 7; // R, G, B, 0xFF per il percorso zero-copy
const TJCS_CMYK: c_int = 3;
const TJCS_YCCK: c_int = 4;

const TjApi = struct {
    initDecompress: *const fn () callconv(.c) ?*anyopaque,
    destroy: *const fn (?*anyopaque) callconv(.c) c_int,
    decompressHeader3: *const fn (?*anyopaque, [*]const u8, c_ulong, *c_int, *c_int, *c_int, *c_int) callconv(.c) c_int,
    getScalingFactors: *const fn (*c_int) callconv(.c) ?[*]const TjScalingFactor,
    decompress2: *const fn (?*anyopaque, [*]const u8, c_ulong, [*]u8, c_int, c_int, c_int, c_int, c_int) callconv(.c) c_int,
};

var tj_state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=loading, 2=ok, 3=missing
var tj_api: TjApi = undefined;

fn getTj() ?*const TjApi {
    if (comptime !enabled) return null;
    while (true) {
        switch (tj_state.load(.acquire)) {
            2 => return &tj_api,
            3 => return null,
            0 => {
                if (tj_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                    const ok = blk: {
                        const h = dlOpen("libturbojpeg.so.0") orelse dlOpen("libturbojpeg.so") orelse break :blk false;
                        tj_api = .{
                            .initDecompress = dlSym(@TypeOf(tj_api.initDecompress), h, "tjInitDecompress") orelse break :blk false,
                            .destroy = dlSym(@TypeOf(tj_api.destroy), h, "tjDestroy") orelse break :blk false,
                            .decompressHeader3 = dlSym(@TypeOf(tj_api.decompressHeader3), h, "tjDecompressHeader3") orelse break :blk false,
                            .getScalingFactors = dlSym(@TypeOf(tj_api.getScalingFactors), h, "tjGetScalingFactors") orelse break :blk false,
                            .decompress2 = dlSym(@TypeOf(tj_api.decompress2), h, "tjDecompress2") orelse break :blk false,
                        };
                        break :blk true;
                    };
                    tj_state.store(if (ok) 2 else 3, .release);
                    return if (ok) &tj_api else null;
                }
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

fn tjScaled(dim: usize, num: c_int, denom: c_int) usize {
    const n: usize = @intCast(num);
    const d: usize = @intCast(denom);
    return (dim * n + d - 1) / d;
}

/// Decodifica un JPEG con `libturbojpeg` applicando il più piccolo fattore di
/// scala IDCT che mantenga il lato lungo ≥ `max_dim`. Ritorna `null` se la
/// libreria non c'è o il JPEG usa uno spazio colore non-RGB (es. CMYK → fallback).
pub fn decodeJpeg(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    max_dim: usize,
    max_source_pixels: usize,
    needs_orient: bool,
) error{ ImageTooLarge, OutOfMemory }!?RawPixels {
    if (comptime !enabled) return null;
    if (bytes.len < 3 or bytes[0] != 0xFF or bytes[1] != 0xD8 or bytes[2] != 0xFF) return null;
    const api = getTj() orelse return null;

    const h = api.initDecompress() orelse return null;
    defer _ = api.destroy(h);

    var w_c: c_int = 0;
    var h_c: c_int = 0;
    var subsamp: c_int = 0;
    var cs: c_int = 0;
    if (api.decompressHeader3(h, bytes.ptr, @intCast(bytes.len), &w_c, &h_c, &subsamp, &cs) != 0) return null;
    if (w_c <= 0 or h_c <= 0) return null;
    // CMYK/YCCK: lasciamo a stb_image (che inverte i canali correttamente).
    if (cs == TJCS_CMYK or cs == TJCS_YCCK) return null;

    const src_w: usize = @intCast(w_c);
    const src_h: usize = @intCast(h_c);
    if (src_w * src_h > max_source_pixels) return error.ImageTooLarge;

    // Scegli il più piccolo fattore di scala IDCT con lato lungo ≥ max_dim:
    // qualità indistinguibile dopo boxResize, ma frazione di CPU e RAM.
    var out_w = src_w;
    var out_h = src_h;
    if (@max(src_w, src_h) > max_dim) {
        var n_factors: c_int = 0;
        if (api.getScalingFactors(&n_factors)) |factors| {
            const count: usize = @intCast(@max(n_factors, 0));
            for (factors[0..count]) |sf| {
                if (sf.num <= 0 or sf.denom <= 0 or sf.num > sf.denom) continue;
                const sw = tjScaled(src_w, sf.num, sf.denom);
                const sh = tjScaled(src_h, sf.num, sf.denom);
                if (@max(sw, sh) >= max_dim and sw * sh < out_w * out_h) {
                    out_w = sw;
                    out_h = sh;
                }
            }
        }
    }

    // Se sta già entro `max_dim` e non va orientato, decodifica direttamente in
    // RGBA32 allineato a 4 (zero-copy verso l'host). Se passerà comunque da
    // `boxResize`, 3 byte/px (RGB) tagliano del 25% traffico RAM e allocazione.
    const zero_copy = !needs_orient and out_w <= max_dim and out_h <= max_dim;
    const ch: usize = if (zero_copy) 4 else 3;
    const tj_fmt: c_int = if (zero_copy) TJPF_RGBA else TJPF_RGB;
    const total = std.math.mul(usize, out_w * out_h, ch) catch return error.ImageTooLarge;
    const buf = try allocator.alignedAlloc(u8, .@"4", total);
    errdefer allocator.free(buf);
    if (api.decompress2(h, bytes.ptr, @intCast(bytes.len), buf.ptr, @intCast(out_w), 0, @intCast(out_h), tj_fmt, 0) != 0) {
        allocator.free(buf);
        return null;
    }
    return .{
        .pixels = buf,
        .width = out_w,
        .height = out_h,
        .channels = ch,
        .has_alpha = false,
        .orig_width = src_w,
        .orig_height = src_h,
    };
}

// ── libspng.so.0 ────────────────────────────────────────────────────────────
const SpngIhdr = extern struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    compression_method: u8,
    filter_method: u8,
    interlace_method: u8,
};
const SPNG_FMT_RGBA8: c_int = 1;
const SPNG_FMT_RGB8: c_int = 4;
const SPNG_DECODE_TRNS: c_int = 1;

const SpngApi = struct {
    ctxNew: *const fn (c_int) callconv(.c) ?*anyopaque,
    ctxFree: *const fn (?*anyopaque) callconv(.c) void,
    setPngBuffer: *const fn (?*anyopaque, *const anyopaque, usize) callconv(.c) c_int,
    getIhdr: *const fn (?*anyopaque, *SpngIhdr) callconv(.c) c_int,
    getTrns: *const fn (?*anyopaque, *anyopaque) callconv(.c) c_int,
    decodedImageSize: *const fn (?*anyopaque, c_int, *usize) callconv(.c) c_int,
    decodeImage: *const fn (?*anyopaque, *anyopaque, usize, c_int, c_int) callconv(.c) c_int,
};

var spng_state: std.atomic.Value(u8) = .init(0);
var spng_api: SpngApi = undefined;

fn getSpng() ?*const SpngApi {
    if (comptime !enabled) return null;
    while (true) {
        switch (spng_state.load(.acquire)) {
            2 => return &spng_api,
            3 => return null,
            0 => {
                if (spng_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                    const ok = blk: {
                        const h = dlOpen("libspng.so.0") orelse dlOpen("libspng.so") orelse break :blk false;
                        spng_api = .{
                            .ctxNew = dlSym(@TypeOf(spng_api.ctxNew), h, "spng_ctx_new") orelse break :blk false,
                            .ctxFree = dlSym(@TypeOf(spng_api.ctxFree), h, "spng_ctx_free") orelse break :blk false,
                            .setPngBuffer = dlSym(@TypeOf(spng_api.setPngBuffer), h, "spng_set_png_buffer") orelse break :blk false,
                            .getIhdr = dlSym(@TypeOf(spng_api.getIhdr), h, "spng_get_ihdr") orelse break :blk false,
                            .getTrns = dlSym(@TypeOf(spng_api.getTrns), h, "spng_get_trns") orelse break :blk false,
                            .decodedImageSize = dlSym(@TypeOf(spng_api.decodedImageSize), h, "spng_decoded_image_size") orelse break :blk false,
                            .decodeImage = dlSym(@TypeOf(spng_api.decodeImage), h, "spng_decode_image") orelse break :blk false,
                        };
                        break :blk true;
                    };
                    spng_state.store(if (ok) 2 else 3, .release);
                    return if (ok) &spng_api else null;
                }
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

/// Decodifica un PNG con `libspng` (SIMD). Ritorna `null` se la libreria manca
/// o il file non è decodificabile (fallback su `stb_image`).
pub fn decodePng(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    max_dim: usize,
    max_source_pixels: usize,
) error{ ImageTooLarge, OutOfMemory }!?RawPixels {
    if (comptime !enabled) return null;
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return null;
    const api = getSpng() orelse return null;

    const ctx = api.ctxNew(0) orelse return null;
    defer api.ctxFree(ctx);
    if (api.setPngBuffer(ctx, bytes.ptr, bytes.len) != 0) return null;

    var ihdr: SpngIhdr = undefined;
    if (api.getIhdr(ctx, &ihdr) != 0) return null;
    if (ihdr.width == 0 or ihdr.height == 0) return null;
    const w: usize = ihdr.width;
    const h: usize = ihdr.height;
    if (w * h > max_source_pixels) return error.ImageTooLarge;

    // 4 = gray+alpha, 6 = truecolor+alpha; 0/2/3 possono avere un chunk tRNS.
    // Quando l'immagine sta entro `max_dim` (o ha alpha) decodifica in RGBA8
    // allineato a 4 per il percorso zero-copy; per PNG opachi più grandi di
    // `max_dim` (che passeranno da `boxResize`) usa RGB8 (3 byte/px).
    var trns_dummy: [272]u8 align(4) = undefined;
    const has_trns = api.getTrns(ctx, &trns_dummy) == 0;
    const has_alpha = ihdr.color_type == 4 or ihdr.color_type == 6 or has_trns;
    const use_rgb = !has_alpha and (w > max_dim or h > max_dim);
    const fmt: c_int = if (use_rgb) SPNG_FMT_RGB8 else SPNG_FMT_RGBA8;
    const ch: usize = if (use_rgb) 3 else 4;

    var out_size: usize = 0;
    if (api.decodedImageSize(ctx, fmt, &out_size) != 0) return null;
    if (out_size != w * h * ch) return null;

    const buf = try allocator.alignedAlloc(u8, .@"4", out_size);
    errdefer allocator.free(buf);
    if (api.decodeImage(ctx, buf.ptr, out_size, fmt, if (has_alpha) SPNG_DECODE_TRNS else 0) != 0) {
        allocator.free(buf);
        return null;
    }
    return .{ .pixels = buf, .width = w, .height = h, .channels = ch, .has_alpha = has_alpha };
}
