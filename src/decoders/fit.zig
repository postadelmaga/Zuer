//! Riduzione a media per area (box filter) dei pixel decodificati, conservando
//! la trasparenza (media pesata per l'alpha, così ai bordi opaco/trasparente non
//! compaiono aloni) e l'orientamento EXIF, verso un buffer RGBA32 allineato a 4:
//! il cuore di `resizeToFit` del plugin immagini. Puro Zig, senza dipendenze:
//! testato da `zig build test` contro l'implementazione per-pixel di riferimento,
//! byte per byte.

const std = @import("std");
const exif = @import("exif.zig");

/// Vero se almeno un pixel del buffer RGBA ha alpha < 255. Usato per marcare
/// `ImageData.has_alpha`: i file RGBA completamente opachi non pagano il
/// percorso di composizione trasparente e `v` non fa nulla su di essi.
pub fn hasTransparency(rgba: []const u8) bool {
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i] < 255) return true;
    }
    return false;
}

/// Riduce `src` (`src_w`×`src_h`, `ch` = 3 RGB o 4 RGBA) a `dst_w`×`dst_h` (taglia
/// nello spazio della SORGENTE, ≤ di quella sorgente) e scrive in `out` l'immagine
/// già orientata secondo `orient` (1 = nessun orientamento): `out_w×out_h×4` byte
/// RGBA non premoltiplicati, con `out_w`/`out_h` scambiati per gli orientamenti 5..8.
/// `may_have_alpha`: se falso (es. JPEG, PNG RGB senza tRNS, WebP senza alpha),
/// anche con `ch == 4` usa il percorso opaco senza pesi per alpha e con lo stesso
/// troncamento intero di `ch == 3` (pixel identici al byte).
/// Ritorna true se l'output contiene almeno un pixel con alpha < 255.
pub fn boxResize(
    gpa: std.mem.Allocator,
    src: [*]const u8,
    ch: usize,
    may_have_alpha: bool,
    src_w: usize,
    src_h: usize,
    orient: u8,
    dst_w: usize,
    dst_h: usize,
    out: []align(4) u8,
) error{OutOfMemory}!bool {
    std.debug.assert(ch == 3 or ch == 4);
    std.debug.assert(dst_w >= 1 and dst_h >= 1 and dst_w <= src_w and dst_h <= src_h);
    const swap = orient >= 5 and orient <= 8;
    const out_w = if (swap) dst_h else dst_w;
    const out_h = if (swap) dst_w else dst_h;
    std.debug.assert(out.len == out_w * out_h * 4);
    const oriented = orient >= 2 and orient <= 8;
    const weighted = ch == 4 and may_have_alpha;

    // Fast-path 1:1 senza orientamento: nessuna allocazione delle tabelle bordi.
    if (!oriented and dst_w == src_w and dst_h == src_h) {
        if (ch == 3) {
            const n = src_w * src_h;
            for (0..n) |i| {
                out[i * 4 + 0] = src[i * 3 + 0];
                out[i * 4 + 1] = src[i * 3 + 1];
                out[i * 4 + 2] = src[i * 3 + 2];
                out[i * 4 + 3] = 255;
            }
            return false;
        }
        @memcpy(out, src[0..out.len]);
        return if (weighted) hasTransparency(out) else false;
    }

    const xs = try gpa.alloc(usize, 2 * dst_w);
    defer gpa.free(xs);
    const ys = try gpa.alloc(usize, 2 * dst_h);
    defer gpa.free(ys);
    blockEdges(xs, src_w, dst_w);
    blockEdges(ys, src_h, dst_h);

    return switch (ch) {
        inline 3, 4 => |c| if (weighted)
            (if (oriented)
                resizeLoop(c, true, true, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out)
            else
                resizeLoop(c, false, true, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out))
        else if (oriented)
            resizeLoop(c, true, false, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out)
        else
            resizeLoop(c, false, false, src, src_w, xs, ys, orient, dst_w, dst_h, out_w, out_h, out),
        else => unreachable,
    };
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
    comptime weighted: bool,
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
) bool {
    // Gli indici di `xs`/`ys` e `out` sono già garantiti dagli assert in
    // `boxResize` e da `blockEdges`: disattiviamo i check per-pixel in
    // ReleaseSafe così la riduzione su foto da 48 MP scala come ReleaseFast.
    @setRuntimeSafety(false);
    var has_alpha = false;
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            const sp = if (oriented) exif.srcCoord(orient, dst_w, dst_h, ox, oy) else [2]usize{ ox, oy };
            const x0 = xs[2 * sp[0]];
            const x1 = xs[2 * sp[0] + 1];
            const y0 = ys[2 * sp[1]];
            const y1 = ys[2 * sp[1] + 1];
            const count: u64 = @intCast((y1 - y0) * (x1 - x0));
            const d = (oy * out_w + ox) * 4;
            if (!weighted) {
                var sum = [3]u64{ 0, 0, 0 };
                for (y0..y1) |sy| {
                    const row = src + sy * src_w * ch;
                    for (x0..x1) |sx| {
                        const s = row + sx * ch;
                        inline for (0..3) |c| sum[c] += s[c];
                    }
                }
                out[d..][0..4].* = .{ divCount(sum[0], count), divCount(sum[1], count), divCount(sum[2], count), 255 };
            } else {
                var sum = [3]u64{ 0, 0, 0 };
                var sum_a: u64 = 0;
                for (y0..y1) |sy| {
                    const row = src + sy * src_w * 4;
                    for (x0..x1) |sx| {
                        const s = row + sx * 4;
                        const a: u64 = s[3];
                        inline for (0..3) |c| sum[c] += @as(u64, s[c]) * a;
                        sum_a += a;
                    }
                }
                const out_a: u8 = @intCast((sum_a + count / 2) / count);
                if (out_a < 255) has_alpha = true;
                if (sum_a == 0) {
                    out[d + 0] = 0;
                    out[d + 1] = 0;
                    out[d + 2] = 0;
                    out[d + 3] = 0;
                } else {
                    const half = sum_a / 2;
                    inline for (0..3) |c| out[d + c] = @intCast((sum[c] + half) / sum_a);
                    out[d + 3] = out_a;
                }
            }
        }
    }
    return has_alpha;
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

/// Implementazione per-pixel di riferimento (RGB opaco o RGBA pesato per alpha).
fn reference(src: [*]const u8, ch: usize, src_w: usize, src_h: usize, orient: u8, dst_w: usize, dst_h: usize, out: []u8) bool {
    const swap = orient >= 5 and orient <= 8;
    const out_w = if (swap) dst_h else dst_w;
    const out_h = if (swap) dst_w else dst_h;
    var has_alpha = false;
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            const sp = exif.srcCoord(orient, dst_w, dst_h, ox, oy);
            const dx = sp[0];
            const dy = sp[1];
            const y0 = dy * src_h / dst_h;
            const y1 = @max(y0 + 1, (dy + 1) * src_h / dst_h);
            const x0 = dx * src_w / dst_w;
            const x1 = @max(x0 + 1, (dx + 1) * src_w / dst_w);
            const count: u64 = @intCast((y1 - y0) * (x1 - x0));
            const d = (oy * out_w + ox) * 4;
            if (ch == 3) {
                var sum = [3]u64{ 0, 0, 0 };
                for (y0..y1) |sy| {
                    for (x0..x1) |sx| {
                        const s = (sy * src_w + sx) * 3;
                        inline for (0..3) |c| sum[c] += src[s + c];
                    }
                }
                inline for (0..3) |c| out[d + c] = @intCast(sum[c] / count);
                out[d + 3] = 255;
            } else {
                var sum = [3]u64{ 0, 0, 0 };
                var sum_a: u64 = 0;
                for (y0..y1) |sy| {
                    for (x0..x1) |sx| {
                        const s = (sy * src_w + sx) * 4;
                        const a: u64 = src[s + 3];
                        inline for (0..3) |c| sum[c] += @as(u64, src[s + c]) * a;
                        sum_a += a;
                    }
                }
                const out_a: u8 = @intCast((sum_a + count / 2) / count);
                if (out_a < 255) has_alpha = true;
                if (sum_a == 0) {
                    // Nel caso 1:1 non orientato `boxResize` fa memcpy preservando i
                    // byte RGB anche dove a==0.
                    if (dst_w == src_w and dst_h == src_h and !(orient >= 2 and orient <= 8)) {
                        const s = (y0 * src_w + x0) * 4;
                        inline for (0..4) |c| out[d + c] = src[s + c];
                    } else {
                        out[d + 0] = 0;
                        out[d + 1] = 0;
                        out[d + 2] = 0;
                        out[d + 3] = 0;
                    }
                } else {
                    const half = sum_a / 2;
                    inline for (0..3) |c| out[d + c] = @intCast((sum[c] + half) / sum_a);
                    out[d + 3] = out_a;
                }
            }
        }
    }
    return has_alpha;
}

fn expectSame(gpa: std.mem.Allocator, src: []const u8, ch: usize, sw: usize, sh: usize, orient: u8, dw: usize, dh: usize) !void {
    const want = try gpa.alignedAlloc(u8, .@"4", dw * dh * 4);
    defer gpa.free(want);
    const got = try gpa.alignedAlloc(u8, .@"4", dw * dh * 4);
    defer gpa.free(got);
    const want_alpha = reference(src.ptr, ch, sw, sh, orient, dw, dh, want);
    const got_alpha = try boxResize(gpa, src.ptr, ch, ch == 4, sw, sh, orient, dw, dh, got);
    try testing.expectEqual(want_alpha, got_alpha);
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

test "boxResize: RGBA opaco identico al byte a RGB su tutte le scale e gli orientamenti EXIF" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x09a4);
    const rnd = prng.random();

    const cases = [_]struct { sw: usize, sh: usize, dw: usize, dh: usize }{
        .{ .sw = 1, .sh = 1, .dw = 1, .dh = 1 },
        .{ .sw = 17, .sh = 13, .dw = 17, .dh = 13 },
        .{ .sw = 17, .sh = 13, .dw = 11, .dh = 7 },
        .{ .sw = 32, .sh = 24, .dw = 16, .dh = 12 },
        .{ .sw = 25, .sh = 19, .dw = 3, .dh = 2 },
    };
    for (cases) |c| {
        const rgb = try gpa.alloc(u8, c.sw * c.sh * 3);
        defer gpa.free(rgb);
        rnd.bytes(rgb);
        const rgba = try gpa.alloc(u8, c.sw * c.sh * 4);
        defer gpa.free(rgba);
        for (0..c.sw * c.sh) |i| {
            rgba[i * 4 + 0] = rgb[i * 3 + 0];
            rgba[i * 4 + 1] = rgb[i * 3 + 1];
            rgba[i * 4 + 2] = rgb[i * 3 + 2];
            rgba[i * 4 + 3] = 255;
        }
        const out_rgb = try gpa.alignedAlloc(u8, .@"4", c.dw * c.dh * 4);
        defer gpa.free(out_rgb);
        const out_rgba = try gpa.alignedAlloc(u8, .@"4", c.dw * c.dh * 4);
        defer gpa.free(out_rgba);
        for (0..10) |o| {
            const ha3 = try boxResize(gpa, rgb.ptr, 3, false, c.sw, c.sh, @intCast(o), c.dw, c.dh, out_rgb);
            const ha4 = try boxResize(gpa, rgba.ptr, 4, false, c.sw, c.sh, @intCast(o), c.dw, c.dh, out_rgba);
            try testing.expect(!ha3);
            try testing.expect(!ha4);
            try testing.expectEqualSlices(u8, out_rgb, out_rgba);
        }
    }
}

test "boxResize: bordo netto opaco/trasparente senza aloni" {
    const gpa = testing.allocator;
    // 4×2 RGBA: metà sinistra rosso pieno (255,0,0,255), metà destra trasparente
    // con RGB nero (0,0,0,0) nella prima riga e bianco (255,255,255,0) nella seconda.
    // Riducendo a 2×1 (blocchi 2×2 su ciascuna metà) o a 1×1 (tutto il bordo):
    // il colore risultante DEVE restare rosso puro (255,0,0), senza alone nero né bianco.
    const src_black_t = [_]u8{
        255, 0, 0, 255, 0, 0, 0, 0,
        255, 0, 0, 255, 0, 0, 0, 0,
    };
    var out: [4]u8 align(4) = undefined;
    const ha1 = try boxResize(gpa, &src_black_t, 4, true, 2, 2, 1, 1, 1, &out);
    try testing.expect(ha1);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128 }, &out);

    const src_white_t = [_]u8{
        255, 0, 0, 255, 255, 255, 255, 0,
        255, 0, 0, 255, 255, 255, 255, 0,
    };
    const ha2 = try boxResize(gpa, &src_white_t, 4, true, 2, 2, 1, 1, 1, &out);
    try testing.expect(ha2);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128 }, &out);

    // Immagine RGBA completamente opaca → has_alpha = false.
    const src_opaque = [_]u8{
        10, 20, 30, 255, 30, 40, 50, 255,
    };
    var out2: [4]u8 align(4) = undefined;
    const ha3 = try boxResize(gpa, &src_opaque, 4, true, 2, 1, 1, 1, 1, &out2);
    try testing.expect(!ha3);
    try testing.expectEqualSlices(u8, &.{ 20, 30, 40, 255 }, &out2);
}
