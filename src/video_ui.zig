//! Disegno e hit-test dell'interfaccia media: oscilloscopio neon (audio-only e
//! MIDI), barra controlli overlay stile YouTube, sottotitoli e calcolo del
//! rettangolo video in aspect-fit.
//!
//! Estratto da `video.zig` (Fase B / #66) per separare la resa grafica software
//! dalla gestione di sessione, clock e sincronia A/V.

const std = @import("std");
const aspect_fit = @import("aspect_fit.zig");
const compose = @import("compose.zig");
const zicro = @import("zicro");
const paint = zicro.paint;
const glyph = @import("glyph.zig");
const i18n = @import("i18n.zig");
const video = @import("video.zig");
const VideoState = video.VideoState;

// ── Oscilloscopio e overlay media (fuori da `ui_theme`) ─────────────────────
// Tutto ciò che vive in questo file (oscilloscopio neon, controlli player e
// sottotitoli) si disegna sopra un video o un fondo audio scuro e resta
// intenzionalmente chiaro su velo scuro in entrambi i temi (#86).
const osc_bg_edge = [4]u8{ 3, 5, 9, 175 };
const osc_bg_center = [4]u8{ 10, 16, 26, 115 };

pub fn drawOscBackground(buf: []u8, W: u32, H: u32) void {
    if (W == 0 or H == 0) return;
    const words: []u32 = @alignCast(std.mem.bytesAsSlice(u32, buf[0 .. @as(usize, W) * H * 4]));
    const half: f32 = @as(f32, @floatFromInt(H)) * 0.5;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        const dy = @abs(@as(f32, @floatFromInt(y)) - half) / @max(1.0, half);
        const t = (1.0 - dy) * (1.0 - dy);
        var px: u32 = 0;
        inline for (0..4) |ch| {
            const e: f32 = @floatFromInt(osc_bg_edge[ch]);
            const m: f32 = @floatFromInt(osc_bg_center[ch]);
            const v: u32 = @intFromFloat(e + (m - e) * t);
            px |= v << (8 * ch);
        }
        const row = @as(usize, y) * W;
        @memset(words[row .. row + W], px);
    }
}

fn addPix(buf: []u8, idx: usize, r: u16, g: u16, b: u16) void {
    buf[idx + 0] = @intCast(@min(255, @as(u16, buf[idx + 0]) + r));
    buf[idx + 1] = @intCast(@min(255, @as(u16, buf[idx + 1]) + g));
    buf[idx + 2] = @intCast(@min(255, @as(u16, buf[idx + 2]) + b));
    buf[idx + 3] = @intCast(@min(255, @as(u16, buf[idx + 3]) + @max(r, @max(g, b))));
}

fn oscColor(mag: f32) [3]u8 {
    const m = std.math.clamp(mag, 0.0, 1.0);
    if (m < 0.5) {
        const t = m / 0.5;
        return .{ @intFromFloat(60.0 + 195.0 * t), 255, @intFromFloat(120.0 * (1.0 - t)) };
    }
    const t = (m - 0.5) / 0.5;
    return .{ 255, @intFromFloat(255.0 * (1.0 - 0.75 * t)), 0 };
}

pub fn drawOscilloscope(buf: []u8, W: u32, H: u32, vs: *VideoState) void {
    drawOscBackground(buf, W, H);
    if (W == 0 or H == 0) return;
    if (comptime !@import("build_options").video) return;
    if (vs.midi) |m| return drawScopeTrace(buf, W, H, vs, m);
    if (vs.audio) |a| drawScopeTrace(buf, W, H, vs, a);
}

fn drawScopeTrace(buf: []u8, W: u32, H: u32, vs: *VideoState, a: anytype) void {
    const Src = @TypeOf(a.*);

    const Hi: i32 = @intCast(H);
    const cyf: f32 = @as(f32, @floatFromInt(H)) * 0.5;
    const cy: i32 = @intFromFloat(cyf);

    {
        const band: i32 = @max(@as(i32, 1), @divTrunc(Hi, 260));
        var dyi: i32 = -band;
        while (dyi <= band) : (dyi += 1) {
            const yy = cy + dyi;
            if (yy < 0 or yy >= Hi) continue;
            const f = 1.0 - @abs(@as(f32, @floatFromInt(dyi))) / @as(f32, @floatFromInt(band + 1));
            const lr: u16 = @intFromFloat(4.0 * f);
            const lg: u16 = @intFromFloat(20.0 * f);
            const lb: u16 = @intFromFloat(12.0 * f);
            const row = @as(usize, @intCast(yy)) * W;
            var x: u32 = 0;
            while (x < W) : (x += 1) addPix(buf, (row + x) * 4, lr, lg, lb);
        }
    }

    var samples: [2048]f32 = undefined;
    const n: usize = @min(samples.len, @max(@as(usize, 1), @as(usize, W)));

    const cap = Src.scope_capacity;
    const w = a.scopeWritten();
    const min_end: usize = if (w > cap - n) w - (cap - n) else 0;
    var end: usize = if (vs.scope_head <= 0) 0 else @intFromFloat(vs.scope_head);
    if (end > w or end < min_end) {
        end = w;
        vs.scope_head = @floatFromInt(end);
    }
    a.copyScopeAt(samples[0..n], end);

    const amp: f32 = @as(f32, @floatFromInt(H)) * 0.44;
    const den: usize = @max(@as(usize, 1), @as(usize, W) - 1);
    const R: i32 = @max(@as(i32, 5), @divTrunc(Hi, 90));
    const invR: f32 = 1.0 / @as(f32, @floatFromInt(R + 1));
    var prev_y: i32 = cy;
    var x: u32 = 0;
    while (x < W) : (x += 1) {
        const si = (@as(usize, x) * (n - 1)) / den;
        const s = std.math.clamp(samples[@min(si, n - 1)], -1.0, 1.0);
        const y: i32 = @intFromFloat(cyf - s * amp);
        const col = oscColor(@abs(s));
        const cr: f32 = @floatFromInt(col[0]);
        const cg: f32 = @floatFromInt(col[1]);
        const cb: f32 = @floatFromInt(col[2]);
        const core_r: u16 = @intFromFloat(cr * 0.8 + 95.0);
        const core_g: u16 = @intFromFloat(cg * 0.8 + 95.0);
        const core_b: u16 = @intFromFloat(cb * 0.8 + 95.0);
        const ylo = @min(prev_y, y);
        const yhi = @max(prev_y, y);
        var yy = @max(@as(i32, 0), ylo - R);
        const yy_end = @min(Hi - 1, yhi + R);
        while (yy <= yy_end) : (yy += 1) {
            const idx = (@as(usize, @intCast(yy)) * W + x) * 4;
            if (yy >= ylo and yy <= yhi) {
                addPix(buf, idx, core_r, core_g, core_b);
            } else {
                const d: f32 = @floatFromInt(if (yy < ylo) ylo - yy else yy - yhi);
                const f = 1.0 - d * invR;
                if (f > 0) {
                    const g2 = f * f * 1.35;
                    addPix(buf, idx, @intFromFloat(cr * g2), @intFromFloat(cg * g2), @intFromFloat(cb * g2));
                }
            }
        }
        prev_y = y;
    }
}

const blendPixel = compose.blendPixel;

fn fillPlayTriangle(buf: []u8, W: u32, H: u32, cx: f32, cy: f32, s: f32, a: f32) void {
    const half = s / 2.0;
    const left = cx - s * 0.35;
    const right = cx + s * 0.45;
    const alpha: u8 = @intFromFloat(@round(255.0 * std.math.clamp(a, 0.0, 1.0)));
    var y: i32 = @intFromFloat(@floor(cy - half));
    const y1: i32 = @intFromFloat(@ceil(cy + half));
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    while (y < y1) : (y += 1) {
        if (y < 0 or y >= hi) continue;
        const fy = @as(f32, @floatFromInt(y)) + 0.5;
        const dy = @abs(fy - cy);
        if (dy > half) continue;
        const frac = 1.0 - dy / half;
        const xr = left + (right - left) * frac;
        var x: i32 = @intFromFloat(@floor(left));
        const xend: i32 = @intFromFloat(@ceil(xr));
        while (x < xend) : (x += 1) {
            if (x < 0 or x >= wi) continue;
            const off = (@as(usize, @intCast(y)) * W + @as(usize, @intCast(x))) * 4;
            blendPixel(buf, off, 255, 255, 255, alpha);
        }
    }
}

pub const FitRect = struct { w: u32, h: u32 };

pub fn videoFitRect(panel_w: u32, panel_h: u32, vid_w: u32, vid_h: u32) FitRect {
    const fit = aspect_fit.sizePx(vid_w, vid_h, panel_w, panel_h) orelse
        return .{ .w = @max(1, panel_w), .h = @max(1, panel_h) };
    const p = aspect_fit.pixels(fit, 1);
    return .{ .w = p[0], .h = p[1] };
}

const Ctrl = struct {
    cy: f32,
    play_x: f32,
    el_x: f32,
    tl_x0: f32,
    tl_x1: f32,
    dur_x: f32,
    scrim_h: f32,
};

pub fn controlsBandRows(vh: u32) u32 {
    return @intFromFloat(ctrlLayout(1, vh).scrim_h);
}

fn ctrlLayout(vw: u32, vh: u32) Ctrl {
    const w: f32 = @floatFromInt(vw);
    const h: f32 = @floatFromInt(vh);
    const pad: f32 = 18.0;
    const time_w: f32 = 52.0;
    const gap: f32 = 12.0;
    const cy = h - 26.0;
    const play_x = pad + 8.0;
    const el_x = play_x + 22.0;
    const tl_x0 = el_x + time_w + gap;
    const tl_x1 = w - pad - time_w - gap;
    const dur_x = w - pad - time_w;
    return .{ .cy = cy, .play_x = play_x, .el_x = el_x, .tl_x0 = tl_x0, .tl_x1 = tl_x1, .dur_x = dur_x, .scrim_h = @min(h, 96.0) };
}

fn formatTime(sec: f64, out: []u8) []const u8 {
    const total: u64 = if (sec > 0) @intFromFloat(sec) else 0;
    const s = total % 60;
    const m = (total / 60) % 60;
    const hh = total / 3600;
    if (hh > 0) return std.fmt.bufPrint(out, "{d}:{d:0>2}:{d:0>2}", .{ hh, m, s }) catch out[0..0];
    return std.fmt.bufPrint(out, "{d}:{d:0>2}", .{ m, s }) catch out[0..0];
}

fn drawText(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, x: i32, baseline: i32, text: []const u8, a: f32) void {
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const cell = raster.advance;
    if (cell <= 0) return;
    var pen_x = x;
    var view = std.unicode.Utf8View.init(text) catch return;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const gph = raster.getGlyph(.regular, cp) catch {
            pen_x += cell;
            continue;
        };
        if (gph.bitmap.len != 0) {
            const gx0 = pen_x + gph.xoff;
            const gy0 = baseline + gph.yoff;
            var gy: i32 = 0;
            while (gy < gph.h) : (gy += 1) {
                const py = gy0 + gy;
                if (py < 0 or py >= hi) continue;
                var gx: i32 = 0;
                while (gx < gph.w) : (gx += 1) {
                    const px = gx0 + gx;
                    if (px < 0 or px >= wi) continue;
                    const cov = gph.bitmap[@intCast(gy * gph.w + gx)];
                    if (cov == 0) continue;
                    const av: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(cov)) * a));
                    if (av == 0) continue;
                    blendPixel(buf, @intCast((py * wi + px) * 4), 235, 238, 245, av);
                }
            }
        }
        pen_x += cell;
    }
}

/// Scrim dei controlli: sfuma da trasparente a scuro verso il basso, una riga alla
/// volta e senza sovrapposizioni (sul piano dmabuf una riga coperta due volte
/// diventava una striscia più scura). Su buffer trasparente (`under_clear`) compone
/// un pixel solo per riga e lo ripete con `@memset`; sopra un frame video clippa
/// alla singola riga.
fn drawScrim(canvas: *paint.Canvas, px: []u32, W: u32, H: u32, rows: u32, a: f32, under_clear: bool) void {
    const y_top = H - rows;
    if (under_clear) {
        var one_px = [1]u32{0};
        var one = paint.Canvas.initRgba8(&one_px, 1, 1);
        var i: u32 = 0;
        while (i < rows) : (i += 1) {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rows));
            one_px[0] = 0;
            one.fillRoundedRect(0, 0, 1, 1, 0, paint.Color.rgba(0, 0, 0, 0.55 * t * t * a));
            const row = @as(usize, y_top + i) * W;
            @memset(px[row .. row + W], one_px[0]);
        }
        return;
    }
    const saved_clip = canvas.clip;
    var i: u32 = 0;
    while (i < rows) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rows));
        _ = canvas.setClip(0, y_top + i, W, 1);
        canvas.fillRoundedRect(0, @floatFromInt(y_top + i), @floatFromInt(W), 1, 0, paint.Color.rgba(0, 0, 0, 0.55 * t * t * a));
    }
    canvas.clip = saved_clip;
}

pub fn drawVideoControls(buf: []u8, W: u32, H: u32, vs: *VideoState, raster: ?*glyph.Raster, under_clear: bool) void {
    const a = std.math.clamp(vs.controls, 0.0, 1.0);
    if (a <= 0.01) return;
    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const L = ctrlLayout(W, H);

    drawScrim(&canvas, u32px[0 .. @as(usize, W) * H], W, H, @intFromFloat(L.scrim_h), a, under_clear);

    const bar_h: f32 = 4.0;
    const tl_y = L.cy - bar_h / 2.0;
    const tl_x = L.tl_x0;
    const tl_w = @max(1.0, L.tl_x1 - L.tl_x0);
    const prog: f32 = if (vs.dur_s > 0) @floatCast(std.math.clamp(vs.pos_s / vs.dur_s, 0.0, 1.0)) else 0.0;
    canvas.fillProgressBar(tl_x, tl_y, tl_w, bar_h, bar_h / 2.0, prog, paint.Color.rgba(255, 255, 255, 0.28 * a), paint.Color.rgba(237, 45, 45, 0.98 * a));
    const knob_x = tl_x + tl_w * prog;
    const knob_r: f32 = if (vs.scrubbing) 8.0 else 6.0;
    canvas.fillRoundedRect(knob_x - knob_r, L.cy - knob_r, knob_r * 2.0, knob_r * 2.0, knob_r, paint.Color.rgba(255, 255, 255, a));

    const btn_cx = L.play_x;
    const btn_cy = L.cy;
    const s: f32 = 15.0;
    if (vs.playing) {
        const bw: f32 = 3.5;
        const gap: f32 = 3.0;
        canvas.fillRoundedRect(btn_cx - gap - bw, btn_cy - s / 2.0, bw, s, 1.5, paint.Color.rgba(255, 255, 255, a));
        canvas.fillRoundedRect(btn_cx + gap, btn_cy - s / 2.0, bw, s, 1.5, paint.Color.rgba(255, 255, 255, a));
    } else {
        fillPlayTriangle(buf, W, H, btn_cx, btn_cy, s, a);
    }

    if (raster) |r| {
        const baseline = @as(i32, @intFromFloat(L.cy)) + @divFloor(r.ascent + r.descent, 2);
        var el_buf: [16]u8 = undefined;
        var du_buf: [16]u8 = undefined;
        drawText(buf, W, H, r, @intFromFloat(L.el_x), baseline, formatTime(vs.pos_s, &el_buf), a);
        if (vs.dur_s > 0) drawText(buf, W, H, r, @intFromFloat(L.dur_x), baseline, formatTime(vs.dur_s, &du_buf), a);
        if (vs.pitch != 0) {
            var p_buf: [32]u8 = undefined;
            const label = pitchLabel(vs.pitch, &p_buf);
            const x = @as(i32, @intFromFloat(@as(f32, @floatFromInt(W)) - 18.0)) - @as(i32, @intCast(cpCount(label))) * r.advance;
            drawText(buf, W, H, r, x, baseline - 2 * (r.ascent - r.descent), label, a);
        }
    }
}

fn pitchLabel(semis: i8, out: []u8) []const u8 {
    const n = @abs(semis);
    const sign = if (semis > 0) "+" else "−";
    return i18n.bufPrintPlural(out, .video_pitch_semitones, n, .{ .sign = sign, .n = n }) catch out[0..0];
}

fn cpCount(s: []const u8) usize {
    var n: usize = 0;
    var view = std.unicode.Utf8View.init(s) catch return s.len;
    var it = view.iterator();
    while (it.nextCodepoint()) |_| n += 1;
    return n;
}

pub fn drawSubtitle(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, text: []const u8) void {
    const cell = raster.advance;
    if (cell <= 0 or W < 120 or H < 120) return;
    const max_cols: usize = @intCast(@max(@divTrunc(@as(i32, @intCast(W)) - 48, cell), 8));

    const Line = struct { s: usize, e: usize, cols: usize };
    var lines_arr: [4]Line = undefined;
    var nl: usize = 0;
    var cur: ?Line = null;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        const w_cols = cpCount(word);
        const off = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
        if (cur) |*c| {
            if (c.cols + 1 + w_cols <= max_cols) {
                c.e = off + word.len;
                c.cols += 1 + w_cols;
                continue;
            }
            if (nl >= lines_arr.len) break;
            lines_arr[nl] = c.*;
            nl += 1;
        }
        cur = .{ .s = off, .e = off + word.len, .cols = w_cols };
    }
    if (cur) |c| {
        if (nl < lines_arr.len) {
            lines_arr[nl] = c;
            nl += 1;
        }
    }
    if (nl == 0) return;

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const line_h = raster.ascent - raster.descent;
    const pill_h = line_h + 8;
    const line_gap: i32 = 4;
    var y = @as(i32, @intCast(H)) - 48 - @as(i32, @intCast(nl)) * (pill_h + line_gap);
    for (lines_arr[0..nl]) |ln| {
        const tw = @as(i32, @intCast(ln.cols)) * cell;
        const px = @divTrunc(@as(i32, @intCast(W)) - tw, 2);
        canvas.fillRoundedRect(@floatFromInt(px - 8), @floatFromInt(y), @floatFromInt(tw + 16), @floatFromInt(pill_h), 5.0, paint.Color.rgba(0, 0, 0, 0.72));
        drawText(buf, W, H, raster, px, y + 4 + raster.ascent, text[ln.s..ln.e], 1.0);
        y += pill_h + line_gap;
    }
}

pub const VideoHit = enum { none, toggle, timeline };

pub fn videoControlsHit(vw: u32, vh: u32, x: f32, y: f32) VideoHit {
    const L = ctrlLayout(vw, vh);
    if (@abs(x - L.play_x) <= 16.0 and @abs(y - L.cy) <= 16.0) return .toggle;
    if (y >= L.cy - 12.0 and y <= L.cy + 12.0 and x >= L.tl_x0 - 8.0 and x <= L.tl_x1 + 8.0) return .timeline;
    return .none;
}

pub fn videoTimelineFrac(vw: u32, vh: u32, x: f32) f32 {
    const L = ctrlLayout(vw, vh);
    const w = L.tl_x1 - L.tl_x0;
    if (w <= 0) return 0;
    return std.math.clamp((x - L.tl_x0) / w, 0.0, 1.0);
}
