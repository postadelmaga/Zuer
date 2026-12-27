//! Riduzione a media per area (box filter) dei pixel decodificati, con alpha
//! composto su bianco e orientamento EXIF, verso un buffer RGBA32 allineato a 4:
//! il cuore di `resizeToFit` del plugin immagini. Puro Zig, senza dipendenze:
//! testato da `zig build test` contro l'implementazione per-pixel di riferimento,
//! byte per byte.

const std = @import("std");
const exif = @import("exif.zig");

/// Riduce `src` (`src_w`×`src_h`, `ch` = 3 RGB o 4 RGBA) a `dst_w`×`dst_h` (taglia
/// nello spazio della SORGENTE, ≤ di quella sorgente) e scrive in `out` l'immagine
/// già orientata secondo `orient` (1 = nessun orientamento): `out_w×out_h×4` byte
/// RGBA (`a = 255`), con `out_w`/`out_h` scambiati per gli orientamenti 5..8.
///
/// Ogni pixel è la media intera (troncata) del blocco sorgente
/// [x0, x1) × [y0, y1), x0 = dx·src_w / dst_w, x1 = max(x0 + 1, (dx + 1)·src_w / dst_w).
/// I bordi dei blocchi si calcolano una volta per colonna e per riga.
pub fn boxResize(
    gpa: std.mem.Allocator,
    src: [*]const u8,
    ch: usize,
    src_w: usize,
    src_h: usize,
    orient: u8,
    dst_w: usize,
    dst_h: usize,
    out: []align(4) u8,
) error{OutOfMemory}!void {
    std.debug.assert(ch == 3 or ch == 4);
    std.debug.assert(dst_w >= 1 and dst_h >= 1 and dst_w <= src_w and dst_h <= src_h);
    const swap = orient >= 5 and orient <= 8;
    const out_w = if (swap) dst_h else dst_w;
    const out_h = if (swap) dst_w else dst_h;
    std.debug.assert(out.len == out_w * out_h * 4);
    const oriented = orient >= 2 and orient <= 8;

    // Fast-path 1:1 senza orientamento: per sorgente 3 canali espande RGB→RGBA
    // (a=255) senza allocare le tabelle dei bordi.
    if (ch == 3 and !oriented and dst_w == src_w and dst_h == src_h) {
        const n = src_w * src_h;
        for (0..n) |i| {
            out[i * 4 + 0] = src[i * 3 + 0];
            out[i * 4 + 1] = src[i * 3 + 1];
            out[i * 4 + 2] = src[i * 3 + 2];
            out[i * 4 + 3] = 255;
        }
        return;
    }

    const xs = try gpa.alloc(usize, 2 * dst_w);
    defer gpa.free(xs);
    const ys = try gpa.alloc(usize, 2 * dst_h);
    defer gpa.free(ys);
    blockEdges(xs, src_w, dst_w);
    blockEdges(ys, src_h, dst_h);

    switch (ch) {
        inline 3, 4 => |c| if (oriented)
            resizeLoop(c, true, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out)
        else
            resizeLoop(c, false, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out),
        else => unreachable,
    }
}

/// Compone sul posto un buffer RGBA su sfondo bianco (`a = 255`): usato sul
/// percorso zero-copy 1:1 senza orientamento quando il codec (es. libspng) ha
/// già decodificato nel buffer finale `[]align(4) u8`.
pub fn flattenOnWhiteInPlace(rgba: []u8) void {
    var i: usize = 0;
    while (i + 4 <= rgba.len) : (i += 4) {
        const a: u64 = rgba[i + 3];
        if (a != 255) {
            inline for (0..3) |c| {
                rgba[i + c] = @intCast((@as(u64, rgba[i + c]) * a + 255 * (255 - a) + 127) / 255);
            }
            rgba[i + 3] = 255;
        }
    }
}

/// `edges[2i]`, `edges[2i + 1]` = [inizio, fine) del blocco sorgente della cella i.
fn blockEdges(edges: []usize, src_n: usize, dst_n: usize) void {
    for (0..dst_n) |i| {
        const a = i * src_n / dst_n;
        edges[2 * i] = a;
        edges[2 * i + 1] = @max(a + 1, (i + 1) * src_n / dst_n);
    }
}

fn resizeLoop(
    comptime ch: usize,
    comptime oriented: bool,
    src: [*]const u8,
    src_w: usize,
    xs: []const usize,
    ys: []const usize,
    orient: u8,
    dst_w: usize,
    dst_h: usize,
    out_w: usize,
    out_h: usize,
    out: []align(4) u8,
) void {
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            const sp = if (oriented) exif.srcCoord(orient, dst_w, dst_h, ox, oy) else [2]usize{ ox, oy };
            const x0 = xs[2 * sp[0]];
            const x1 = xs[2 * sp[0] + 1];
            const y0 = ys[2 * sp[1]];
            const y1 = ys[2 * sp[1] + 1];
            var sum = [3]u64{ 0, 0, 0 };
            for (y0..y1) |sy| {
                const row = src + sy * src_w * ch;
                for (x0..x1) |sx| {
                    const s = row + sx * ch;
                    if (ch == 4 and s[3] != 255) {
                        // Composizione su bianco: c·a + 255·(255−a), in unità 1/255.
                        const a: u64 = s[3];
                        inline for (0..3) |c| sum[c] += (@as(u64, s[c]) * a + 255 * (255 - a) + 127) / 255;
                    } else {
                        inline for (0..3) |c| sum[c] += s[c];
                    }
                }
            }
            const count: u64 = @intCast((y1 - y0) * (x1 - x0));
            const d = (oy * out_w + ox) * 4;
            inline for (0..3) |c| out[d + c] = divCount(sum[c], count);
            out[d + 3] = 255;
        }
    }
}

/// `sum / count` (troncata), con la divisione a 64 bit solo dove serve: i blocchi
/// di una riduzione sotto 2× sono 1×1, 1×2, 2×1 o 2×2 (potenze di due: uno shift).
inline fn divCount(sum: u64, count: u64) u8 {
    if (count & (count - 1) == 0) return @intCast(sum >> @intCast(@ctz(count)));
    if (sum <= std.math.maxInt(u32) and count <= std.math.maxInt(u32))
        return @intCast(@as(u32, @intCast(sum)) / @as(u32, @intCast(count)));
    return @intCast(sum / count);
}

// ── Test ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Implementazione per-pixel di riferimento (RGBA opaco con alpha composta su bianco).
fn reference(src: [*]const u8, ch: usize, src_w: usize, src_h: usize, orient: u8, dst_w: usize, dst_h: usize, out: []u8) void {
    const swap = orient >= 5 and orient <= 8;
    const out_w = if (swap) dst_h else dst_w;
    const out_h = if (swap) dst_w else dst_h;
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            const sp = exif.srcCoord(orient, dst_w, dst_h, ox, oy);
            const dx = sp[0];
            const dy = sp[1];
            const y0 = dy * src_h / dst_h;
            const y1 = @max(y0 + 1, (dy + 1) * src_h / dst_h);
            const x0 = dx * src_w / dst_w;
            const x1 = @max(x0 + 1, (dx + 1) * src_w / dst_w);
            var sum = [3]u64{ 0, 0, 0 };
            for (y0..y1) |sy| {
                for (x0..x1) |sx| {
                    const s = (sy * src_w + sx) * ch;
                    if (ch == 4 and src[s + 3] != 255) {
                        const a: u64 = src[s + 3];
                        inline for (0..3) |c| sum[c] += (@as(u64, src[s + c]) * a + 255 * (255 - a) + 127) / 255;
                    } else {
                        inline for (0..3) |c| sum[c] += src[s + c];
                    }
                }
            }
            const count: u64 = @intCast((y1 - y0) * (x1 - x0));
            const d = (oy * out_w + ox) * 4;
            inline for (0..3) |c| out[d + c] = @intCast(sum[c] / count);
            out[d + 3] = 255;
        }
    }
}

fn expectSame(gpa: std.mem.Allocator, src: []const u8, ch: usize, sw: usize, sh: usize, orient: u8, dw: usize, dh: usize) !void {
    const want = try gpa.alignedAlloc(u8, .@"4", dw * dh * 4);
    defer gpa.free(want);
    const got = try gpa.alignedAlloc(u8, .@"4", dw * dh * 4);
    defer gpa.free(got);
    reference(src.ptr, ch, sw, sh, orient, dw, dh, want);
    try boxResize(gpa, src.ptr, ch, sw, sh, orient, dw, dh, got);
    try testing.expectEqualSlices(u8, want, got);
}

test "boxResize: identico al riferimento su RGB/RGBA, scale e tutti gli orientamenti EXIF" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();

    const cases = [_]struct { sw: usize, sh: usize, dw: usize, dh: usize }{
        .{ .sw = 1, .sh = 1, .dw = 1, .dh = 1 },
        .{ .sw = 17, .sh = 13, .dw = 17, .dh = 13 }, // 1:1
        .{ .sw = 17, .sh = 13, .dw = 11, .dh = 7 }, // non multiplo
        .{ .sw = 32, .sh = 24, .dw = 16, .dh = 12 }, // 2× esatto (blocchi 2×2)
        .{ .sw = 25, .sh = 19, .dw = 3, .dh = 2 }, // forte riduzione (blocchi grandi)
    };
    for ([_]usize{ 3, 4 }) |ch| {
        for (cases) |c| {
            const src = try gpa.alloc(u8, c.sw * c.sh * ch);
            defer gpa.free(src);
            rnd.bytes(src);
            // Forza qualche alpha 0 e 255 nei test 4 canali.
            if (ch == 4) {
                for (0..c.sw * c.sh) |i| {
                    if (i % 7 == 0) src[i * 4 + 3] = 0;
                    if (i % 5 == 0) src[i * 4 + 3] = 255;
                }
            }
            for (0..10) |o| {
                try expectSame(gpa, src, ch, c.sw, c.sh, @intCast(o), c.dw, c.dh);
            }
        }
    }
}

test "boxResize: composizione su bianco (alpha 0, 128, 255)" {
    const gpa = testing.allocator;
    // 3×1 RGBA: nero trasparente → bianco; rosso a metà → rosa (255,128,128); blu opaco → blu.
    const src = [_]u8{
        0,   0, 0,   0,
        255, 0, 0,   128,
        0,   0, 200, 255,
    };
    var out: [12]u8 align(4) = undefined;
    try boxResize(gpa, &src, 4, 3, 1, 1, 3, 1, &out);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 255, 127, 127, 255, 0, 0, 200, 255 }, &out);

    // Verifica anche `flattenOnWhiteInPlace` identico al byte.
    var inp = src;
    flattenOnWhiteInPlace(&inp);
    try testing.expectEqualSlices(u8, &out, &inp);
}
