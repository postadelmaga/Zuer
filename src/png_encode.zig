//! Codifica PNG in memoria (senza dipendenze esterne) e DIB 32-bit per la
//! copia negli appunti di immagini e pagine PDF (`Ctrl+C` / `⌘C`, #76).
//!
//! Applica la rotazione vista (`rotation` 0/1/2/3 quarti di giro orari, stessa
//! convenzione di `compose.zig`), preserva il canale alpha reale (tipo colore 6
//! RGBA quando `has_alpha`, tipo colore 2 RGB quando opaca), comprime con
//! `std.compress.flate` (zlib livello 1) e rispetta un tetto dichiarato sui
//! pixel (`max_copy_pixels`) così un'immagine enorme non esaurisce la RAM.

const std = @import("std");

/// Tetto dichiarato per la copia di un'immagine negli appunti: 64 megapixel
/// (es. 8192×8192, ~256 MiB RGBA). Oltre si rifiuta con `error.ImageTooLarge`.
pub const max_copy_pixels: usize = 64 * 1024 * 1024;

pub const Error = error{
    InvalidDimensions,
    ImageTooLarge,
    OutOfMemory,
};

pub fn rotatedDims(w: usize, h: usize, rotation: u2) [2]usize {
    return if (rotation == 1 or rotation == 3) .{ h, w } else .{ w, h };
}

/// Indice sorgente `(sx, sy)` corrispondente a `(dx, dy)` dopo `rotation`
/// quarti di giro in senso orario (stessa mappa di `compose.composeFrame`).
inline fn mapRotated(dx: usize, dy: usize, src_w: usize, src_h: usize, rotation: u2) [2]usize {
    return switch (rotation) {
        0 => .{ dx, dy },
        1 => .{ dy, src_h - 1 - dx },
        2 => .{ src_w - 1 - dx, src_h - 1 - dy },
        3 => .{ src_w - 1 - dy, dx },
    };
}

fn appendChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), tag: *const [4]u8, payload: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(payload.len), .big);
    try out.appendSlice(gpa, &len_be);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, payload);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(payload);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(gpa, &crc_be);
}

/// Codifica `rgba` (`src_w × src_h`, 4 byte/pixel RGBA non premoltiplicati) in
/// un file PNG valido, applicando `rotation` e conservando l'alpha se
/// `has_alpha` è vero (tipo colore 6 = RGBA, altrimenti 2 = RGB).
/// Il chiamante possiede e libera lo slice restituito con `gpa.free`.
pub fn encodeRgbaRotated(
    gpa: std.mem.Allocator,
    rgba: []const u8,
    src_w: usize,
    src_h: usize,
    rotation: u2,
    has_alpha: bool,
) ![]u8 {
    if (src_w == 0 or src_h == 0) return error.InvalidDimensions;
    const pixels = std.math.mul(usize, src_w, src_h) catch return error.ImageTooLarge;
    if (pixels > max_copy_pixels) return error.ImageTooLarge;
    const need = std.math.mul(usize, pixels, 4) catch return error.ImageTooLarge;
    if (rgba.len < need) return error.InvalidDimensions;

    const dims = rotatedDims(src_w, src_h, rotation);
    const dw = dims[0];
    const dh = dims[1];
    const bpp: usize = if (has_alpha) 4 else 3;
    const row_stride = 1 + dw * bpp;

    // Compressione zlib in streaming riga per riga: evita un secondo buffer
    // non compresso da centinaia di MB su immagini 4K/8K.
    const flate = std.compress.flate;
    var zlib_out = try std.Io.Writer.Allocating.initCapacity(gpa, pixels / 2 + 1024);
    errdefer zlib_out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const row_buf = try gpa.alloc(u8, row_stride);
    defer gpa.free(row_buf);

    var comp = try flate.Compress.init(&zlib_out.writer, window, .zlib, .level_1);
    for (0..dh) |dy| {
        row_buf[0] = 0; // filtro None
        if (rotation == 0 and has_alpha) {
            const src_row = rgba[dy * src_w * 4 ..][0 .. dw * 4];
            @memcpy(row_buf[1..], src_row);
        } else if (rotation == 0 and !has_alpha) {
            const src_row = rgba[dy * src_w * 4 ..][0 .. dw * 4];
            var dst: usize = 1;
            var sx: usize = 0;
            while (sx < dw) : (sx += 1) {
                const so = sx * 4;
                row_buf[dst + 0] = src_row[so + 0];
                row_buf[dst + 1] = src_row[so + 1];
                row_buf[dst + 2] = src_row[so + 2];
                dst += 3;
            }
        } else {
            var dst: usize = 1;
            for (0..dw) |dx| {
                const sp = mapRotated(dx, dy, src_w, src_h, rotation);
                const so = (sp[1] * src_w + sp[0]) * 4;
                row_buf[dst + 0] = rgba[so + 0];
                row_buf[dst + 1] = rgba[so + 1];
                row_buf[dst + 2] = rgba[so + 2];
                if (has_alpha) {
                    row_buf[dst + 3] = rgba[so + 3];
                    dst += 4;
                } else {
                    dst += 3;
                }
            }
        }
        try comp.writer.writeAll(row_buf);
    }
    try comp.finish();
    const idat = try zlib_out.toOwnedSlice();
    defer gpa.free(idat);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.ensureTotalCapacity(gpa, 8 + 25 + 12 + idat.len + 12);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(dw), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(dh), .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = if (has_alpha) 6 else 2; // RGBA o RGB
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendChunk(gpa, &png, "IHDR", &ihdr);
    try appendChunk(gpa, &png, "IDAT", idat);
    try appendChunk(gpa, &png, "IEND", &.{});

    return png.toOwnedSlice(gpa);
}

/// Costruisce un buffer `CF_DIB` Windows (`BITMAPINFOHEADER` 40 byte + pixel
/// BGRA 32-bit bottom-up) con la rotazione applicata. I programmi moderni
/// leggono il formato `"PNG"` registrato negli appunti, mentre Paint e i tool
/// legacy leggono `CF_DIB`.
pub fn encodeDibRotated(
    gpa: std.mem.Allocator,
    rgba: []const u8,
    src_w: usize,
    src_h: usize,
    rotation: u2,
) ![]u8 {
    if (src_w == 0 or src_h == 0) return error.InvalidDimensions;
    const pixels = std.math.mul(usize, src_w, src_h) catch return error.ImageTooLarge;
    if (pixels > max_copy_pixels) return error.ImageTooLarge;
    const need = std.math.mul(usize, pixels, 4) catch return error.ImageTooLarge;
    if (rgba.len < need) return error.InvalidDimensions;

    const dims = rotatedDims(src_w, src_h, rotation);
    const dw = dims[0];
    const dh = dims[1];
    const img_bytes = dw * dh * 4;
    const total = 40 + img_bytes;

    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    @memset(out[0..40], 0);
    std.mem.writeInt(u32, out[0..4], 40, .little); // biSize
    std.mem.writeInt(i32, out[4..8], @intCast(dw), .little); // biWidth
    std.mem.writeInt(i32, out[8..12], @intCast(dh), .little); // biHeight > 0 => bottom-up
    std.mem.writeInt(u16, out[12..14], 1, .little); // biPlanes
    std.mem.writeInt(u16, out[14..16], 32, .little); // biBitCount
    std.mem.writeInt(u32, out[16..20], 0, .little); // BI_RGB
    std.mem.writeInt(u32, out[20..24], @intCast(img_bytes), .little); // biSizeImage

    for (0..dh) |dy| {
        const dst_row = dh - 1 - dy; // bottom-up
        const row_off = 40 + dst_row * dw * 4;
        for (0..dw) |dx| {
            const sp = mapRotated(dx, dy, src_w, src_h, rotation);
            const so = (sp[1] * src_w + sp[0]) * 4;
            const do = row_off + dx * 4;
            out[do + 0] = rgba[so + 2]; // B
            out[do + 1] = rgba[so + 1]; // G
            out[do + 2] = rgba[so + 0]; // R
            out[do + 3] = rgba[so + 3]; // A
        }
    }
    return out;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn decodeIdatZlib(gpa: std.mem.Allocator, png: []const u8) !struct { w: u32, h: u32, color: u8, raw: []u8 } {
    try testing.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    var pos: usize = 8;
    var w: u32 = 0;
    var h: u32 = 0;
    var color: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (pos + 12 <= png.len) {
        const len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const tag = png[pos + 4 ..][0..4];
        const data = png[pos + 8 ..][0..len];
        const crc_got = std.mem.readInt(u32, png[pos + 8 + len ..][0..4], .big);
        var crc = std.hash.Crc32.init();
        crc.update(tag);
        crc.update(data);
        try testing.expectEqual(crc.final(), crc_got);
        if (std.mem.eql(u8, tag, "IHDR")) {
            w = std.mem.readInt(u32, data[0..4], .big);
            h = std.mem.readInt(u32, data[4..8], .big);
            color = data[9];
        } else if (std.mem.eql(u8, tag, "IDAT")) {
            try idat.appendSlice(gpa, data);
        }
        pos += 12 + len;
    }
    var in_reader = std.Io.Reader.fixed(idat.items);
    var out = std.Io.Writer.Allocating.init(gpa);
    errdefer out.deinit();
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, &.{});
    _ = try decomp.reader.streamRemaining(&out.writer);
    return .{ .w = w, .h = h, .color = color, .raw = try out.toOwnedSlice() };
}

test "encodeRgbaRotated: 4 angoli, RGB opaco e RGBA trasparente, CRC e decompressione" {
    const gpa = testing.allocator;
    // Immagine 2x3: ogni pixel ha (R, G, B, A) unico.
    // Riga 0: (10,20,30,255) (40,50,60,128)
    // Riga 1: (70,80,90,64)  (100,110,120,0)
    // Riga 2: (130,140,150,200) (160,170,180,255)
    const src = [_]u8{
        10,  20,  30,  255, 40,  50,  60,  128,
        70,  80,  90,  64,  100, 110, 120, 0,
        130, 140, 150, 200, 160, 170, 180, 255,
    };

    // Rotazione 0 con alpha → 2x3, tipo colore 6 (RGBA).
    {
        const png = try encodeRgbaRotated(gpa, &src, 2, 3, 0, true);
        defer gpa.free(png);
        const dec = try decodeIdatZlib(gpa, png);
        defer gpa.free(dec.raw);
        try testing.expectEqual(@as(u32, 2), dec.w);
        try testing.expectEqual(@as(u32, 3), dec.h);
        try testing.expectEqual(@as(u8, 6), dec.color);
        // Riga 0: filtro 0 + 8 byte identici a src[0..8]
        try testing.expectEqual(@as(u8, 0), dec.raw[0]);
        try testing.expectEqualSlices(u8, src[0..8], dec.raw[1..9]);
        // Riga 1 pixel (1,1) ha alpha 0 preservata
        try testing.expectEqual(@as(u8, 0), dec.raw[9 + 1 + 4 + 3]);
    }

    // Rotazione 90° oraria (rot=1) con alpha → 3x2:
    // (dx=0,dy=0) viene da (sx=0,sy=2) = (130,140,150,200)
    // (dx=2,dy=0) viene da (sx=0,sy=0) = (10,20,30,255)
    // (dx=0,dy=1) viene da (sx=1,sy=2) = (160,170,180,255)
    {
        const png = try encodeRgbaRotated(gpa, &src, 2, 3, 1, true);
        defer gpa.free(png);
        const dec = try decodeIdatZlib(gpa, png);
        defer gpa.free(dec.raw);
        try testing.expectEqual(@as(u32, 3), dec.w);
        try testing.expectEqual(@as(u32, 2), dec.h);
        try testing.expectEqualSlices(u8, &.{ 130, 140, 150, 200 }, dec.raw[1..5]);
        try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, dec.raw[1 + 8 ..][0..4]);
        const row1 = 1 + 3 * 4;
        try testing.expectEqualSlices(u8, &.{ 160, 170, 180, 255 }, dec.raw[row1 + 1 ..][0..4]);
    }

    // Rotazione 180° (rot=2) opaca → 2x3, tipo colore 2 (RGB):
    // (dx=0,dy=0) viene da (sx=1,sy=2) = (160,170,180)
    {
        const png = try encodeRgbaRotated(gpa, &src, 2, 3, 2, false);
        defer gpa.free(png);
        const dec = try decodeIdatZlib(gpa, png);
        defer gpa.free(dec.raw);
        try testing.expectEqual(@as(u32, 2), dec.w);
        try testing.expectEqual(@as(u32, 3), dec.h);
        try testing.expectEqual(@as(u8, 2), dec.color);
        try testing.expectEqualSlices(u8, &.{ 160, 170, 180 }, dec.raw[1..4]);
    }

    // Rotazione 270° (rot=3) opaca → 3x2:
    // (dx=0,dy=0) viene da (sx=1,sy=0) = (40,50,60)
    {
        const png = try encodeRgbaRotated(gpa, &src, 2, 3, 3, false);
        defer gpa.free(png);
        const dec = try decodeIdatZlib(gpa, png);
        defer gpa.free(dec.raw);
        try testing.expectEqual(@as(u32, 3), dec.w);
        try testing.expectEqual(@as(u32, 2), dec.h);
        try testing.expectEqualSlices(u8, &.{ 40, 50, 60 }, dec.raw[1..4]);
    }

    // Tetto max_copy_pixels rispettato (es. 9000x9000 = 81 MP > 64 MP).
    try testing.expectError(error.ImageTooLarge, encodeRgbaRotated(gpa, &src, 9000, 9000, 0, false));
}

test "encodeDibRotated: BITMAPINFOHEADER 40B e BGRA bottom-up ruotato" {
    const gpa = testing.allocator;
    const src = [_]u8{
        10, 20, 30, 255, // (0,0)
        40, 50, 60, 128, // (1,0)
    };
    const dib = try encodeDibRotated(gpa, &src, 2, 1, 1); // ruotato 90° -> 1x2
    defer gpa.free(dib);
    try testing.expectEqual(@as(usize, 40 + 8), dib.len);
    try testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, dib[4..8], .little));
    try testing.expectEqual(@as(i32, 2), std.mem.readInt(i32, dib[8..12], .little));
    // Bottom-up: prima riga nel DIB è dy=1 -> (sx=1,sy=0) = RGBA(40,50,60,128) -> BGRA(60,50,40,128).
    try testing.expectEqualSlices(u8, &.{ 60, 50, 40, 128 }, dib[40..44]);
    // Seconda riga nel DIB è dy=0 -> (sx=0,sy=0) = RGBA(10,20,30,255) -> BGRA(30,20,10,255).
    try testing.expectEqualSlices(u8, &.{ 30, 20, 10, 255 }, dib[44..48]);
}
