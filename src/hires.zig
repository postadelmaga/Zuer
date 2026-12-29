//! Logica pura per la nitidezza allo zoom profondo (#73): soglie di ingresso e
//! uscita con isteresi, calcolo del DPI/lato bersaglio entro il tetto di memoria
//! dichiarato (`max_hires_bytes` = 128 MiB RGBA, ~32 megapixel) e pausa di
//! debounce prima del ri-render asincrono.

const std = @import("std");
const aspect_fit = @import("aspect_fit.zig");

/// Tetto di memoria dichiarato per il buffer RGBA ad alta risoluzione (128 MiB = 32 MP).
pub const max_hires_bytes: usize = 128 * 1024 * 1024;
/// DPI base dei PDF nella GUI (vedi `src/decoders/pdf.zig`).
pub const base_pdf_dpi: u32 = 200;
/// DPI massimo richiesto per i PDF allo zoom profondo.
pub const max_pdf_dpi: u32 = 600;
/// Rapporto fra pixel richiesti a schermo e pixel del buffer base oltre il
/// quale si pianifica il ri-render ad alta risoluzione.
pub const enter_ratio: f32 = 1.45;
/// Rapporto sotto il quale si libera il buffer hi-res e si torna al base
/// (isteresi rispetto a `enter_ratio` per evitare oscillazioni).
pub const exit_ratio: f32 = 1.15;
/// Breve pausa dopo l'ultimo cambio di zoom prima di lanciare il job (secondi).
pub const debounce_s: f32 = 0.22;

pub const Params = struct {
    is_pdf: bool,
    /// Dimensioni del buffer base (o corrente se `!hires_active`), nell'orientamento nativo.
    base_w: u32,
    base_h: u32,
    /// Dimensioni originali dell'immagine (0 se non ridotta o sconosciute).
    orig_w: u32,
    orig_h: u32,
    /// Dimensioni correnti di `static_rgba` (uguali a base se `!hires_active`).
    cur_w: u32,
    cur_h: u32,
    /// Dimensioni finestra e zoom effettivo (`viewZoom`, include fit-width PDF).
    win_w: u32,
    win_h: u32,
    rotation: u2,
    view_zoom: f32,
    hires_active: bool,
    hires_level: u32,
};

pub const Decision = union(enum) {
    keep,
    release_to_base,
    /// Richiede `decoder.decodeHiRes(path, ..., target_param)` (DPI per PDF, max_dim per immagine).
    upgrade: u32,
};

/// Lato massimo che mantiene `w * h * 4 <= max_bytes` preservando le proporzioni.
pub fn maxDimForBytes(w: u32, h: u32, max_bytes: usize) u32 {
    if (w == 0 or h == 0 or max_bytes < 4) return 0;
    const max_px: f64 = @floatFromInt(max_bytes / 4);
    const cur_px: f64 = @as(f64, @floatFromInt(w)) * @as(f64, @floatFromInt(h));
    const long_side: u32 = @max(w, h);
    if (cur_px <= max_px) return long_side;
    const scale = @sqrt(max_px / cur_px);
    const capped: u32 = @intFromFloat(@floor(@as(f64, @floatFromInt(long_side)) * scale));
    return @max(@as(u32, 1), capped);
}

/// DPI massimo che mantiene la pagina PDF (nota a `base_pdf_dpi` con `base_w × base_h`)
/// entro `max_bytes` RGBA.
pub fn maxPdfDpiForBytes(base_w: u32, base_h: u32, max_bytes: usize) u32 {
    if (base_w == 0 or base_h == 0 or max_bytes < 4) return base_pdf_dpi;
    const max_px: f64 = @floatFromInt(max_bytes / 4);
    const base_px: f64 = @as(f64, @floatFromInt(base_w)) * @as(f64, @floatFromInt(base_h));
    if (base_px <= 0) return base_pdf_dpi;
    const max_scale = @sqrt(max_px / base_px);
    const raw: u32 = @intFromFloat(@floor(@as(f64, @floatFromInt(base_pdf_dpi)) * max_scale));
    return std.math.clamp(raw, base_pdf_dpi, max_pdf_dpi);
}

/// Decide se restare sul buffer corrente, tornare al base liberando memoria o
/// richiedere un livello più definito (DPI per PDF, `max_dim` per immagini > 4096 px).
pub fn decideTarget(p: Params) Decision {
    if (p.base_w == 0 or p.base_h == 0 or p.win_w == 0 or p.win_h == 0) return .keep;
    const rot_w = if ((p.rotation & 1) != 0) p.base_h else p.base_w;
    const rot_h = if ((p.rotation & 1) != 0) p.base_w else p.base_h;
    const fit = aspect_fit.sizePx(rot_w, rot_h, p.win_w, p.win_h) orelse return .keep;
    const disp_w = fit[0] * p.view_zoom;
    const disp_h = fit[1] * p.view_zoom;
    const ratio = @max(
        disp_w / @as(f32, @floatFromInt(rot_w)),
        disp_h / @as(f32, @floatFromInt(rot_h)),
    );

    if (p.hires_active and ratio < exit_ratio) return .release_to_base;
    if (ratio < enter_ratio) return .keep;

    if (p.is_pdf) {
        const cap_dpi = maxPdfDpiForBytes(p.base_w, p.base_h, max_hires_bytes);
        if (cap_dpi <= base_pdf_dpi) return .keep;
        // Gradini puliti (400 DPI fino a ~2x, 600 DPI oltre) per evitare
        // ri-render continui a ogni tacca della rotella.
        const raw_want: u32 = if (ratio >= 2.2) 600 else 400;
        const want_dpi = @min(raw_want, cap_dpi);
        if (want_dpi <= base_pdf_dpi) return .keep;
        if (p.hires_active and p.hires_level >= want_dpi) return .keep;
        return .{ .upgrade = want_dpi };
    }

    // Immagine raster ridotta (es. > 4096 px): sblocca fino a risoluzione piena
    // entro il tetto dichiarato di 128 MiB RGBA.
    if (p.orig_w > p.base_w or p.orig_h > p.base_h) {
        const want_dim = maxDimForBytes(p.orig_w, p.orig_h, max_hires_bytes);
        const cur_long = @max(p.cur_w, p.cur_h);
        if (want_dim <= @max(p.base_w, p.base_h)) return .keep;
        if (p.hires_active and cur_long >= want_dim) return .keep;
        return .{ .upgrade = want_dim };
    }

    return .keep;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

test "maxDimForBytes e maxPdfDpiForBytes rispettano il tetto di 128 MiB" {
    // 6000x4000 = 24 MP -> 96 MiB <= 128 MiB -> risoluzione piena 6000!
    try std.testing.expectEqual(@as(u32, 6000), maxDimForBytes(6000, 4000, max_hires_bytes));
    // 10000x8000 = 80 MP -> 128 MiB/4 = 33.55 MP -> scala a ~6476x5181 (<= 128 MiB)
    const d = maxDimForBytes(10000, 8000, max_hires_bytes);
    try std.testing.expect(d >= 6450 and d <= 6500);
    const scaled_h = (@as(u64, d) * 8000) / 10000;
    try std.testing.expect(@as(u64, d) * scaled_h * 4 <= max_hires_bytes);

    // PDF Letter a 200 DPI = 1700x2200 -> 600 DPI = 5100x6600 = 33.6 MP > 32 MP -> cappato ~585 DPI
    const dpi = maxPdfDpiForBytes(1700, 2200, max_hires_bytes);
    try std.testing.expect(dpi >= 550 and dpi <= 600);
    const pw = (@as(u64, 1700) * dpi) / 200;
    const ph = (@as(u64, 2200) * dpi) / 200;
    try std.testing.expect(pw * ph * 4 <= max_hires_bytes);
}

test "decideTarget: PDF sale a 400/600 DPI, torna al base con isteresi; immagine > 4096 px" {
    // PDF 1700x2200 in finestra 1000x700: fit = 541x700.
    // A zoom 1.0 -> disp_h = 700, ratio = 700/2200 = 0.318 -> keep
    try std.testing.expectEqual(Decision.keep, decideTarget(.{
        .is_pdf = true,
        .base_w = 1700,
        .base_h = 2200,
        .orig_w = 0,
        .orig_h = 0,
        .cur_w = 1700,
        .cur_h = 2200,
        .win_w = 1000,
        .win_h = 700,
        .rotation = 0,
        .view_zoom = 1.0,
        .hires_active = false,
        .hires_level = 0,
    }));

    // A zoom 5.0 -> disp_h = 3500, ratio = 3500/2200 = 1.59 -> upgrade 400 DPI
    try std.testing.expectEqual(Decision{ .upgrade = 400 }, decideTarget(.{
        .is_pdf = true,
        .base_w = 1700,
        .base_h = 2200,
        .orig_w = 0,
        .orig_h = 0,
        .cur_w = 1700,
        .cur_h = 2200,
        .win_w = 1000,
        .win_h = 700,
        .rotation = 0,
        .view_zoom = 5.0,
        .hires_active = false,
        .hires_level = 0,
    }));

    // Tornando a zoom 2.0 (ratio = 0.63 < 1.15) con hires attivo -> release_to_base!
    try std.testing.expectEqual(Decision.release_to_base, decideTarget(.{
        .is_pdf = true,
        .base_w = 1700,
        .base_h = 2200,
        .orig_w = 0,
        .orig_h = 0,
        .cur_w = 3400,
        .cur_h = 4400,
        .win_w = 1000,
        .win_h = 700,
        .rotation = 0,
        .view_zoom = 2.0,
        .hires_active = true,
        .hires_level = 400,
    }));

    // Immagine 6000x4000 ridotta a 4096x2731, finestra 1000x700 (fit 1000x667), zoom 7.0 -> ratio 1.71 -> upgrade 6000
    try std.testing.expectEqual(Decision{ .upgrade = 6000 }, decideTarget(.{
        .is_pdf = false,
        .base_w = 4096,
        .base_h = 2731,
        .orig_w = 6000,
        .orig_h = 4000,
        .cur_w = 4096,
        .cur_h = 2731,
        .win_w = 1000,
        .win_h = 700,
        .rotation = 0,
        .view_zoom = 7.0,
        .hires_active = false,
        .hires_level = 0,
    }));
}
