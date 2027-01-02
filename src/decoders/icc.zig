//! Profili colore ICC incorporati nelle immagini: estrazione (JPEG, PNG, TIFF,
//! WebP, PSD, HEIF/AVIF) e conversione verso sRGB dei profili RGB a matrice e
//! curve (ProPhoto, Adobe RGB, Display P3…) e di quelli in scala di grigi, come
//! fanno i visualizzatori con la gestione del colore. Senza conversione
//! un'immagine ProPhoto mostrata come sRGB ha colori spenti e falsati. HEIF, AVIF
//! e PNG possono dichiarare il colore anche coi codici CICP di ITU-T H.273 (box
//! `nclx`, chunk `cICP`) invece che con un profilo, inclusi i segnali HDR (PQ e
//! HLG, mappati in sRGB secondo ITU-R BT.2390 / BT.2408 a 203 nit). Puro Zig,
//! senza lcms: i profili a tabelle (solo A2B0), quelli non RGB e i colori già
//! sRGB restano senza conversione, come prima.

const std = @import("std");

/// Voci della tabella lineare → byte sRGB: passo di 1/16384 in luce lineare,
/// cioè al più ~0,2 livelli sRGB vicino al nero, dove la curva è più ripida.
const enc_n = 16385;

/// Conversione pronta di un profilo verso sRGB.
pub const Transform = struct {
    /// Byte del canale → luce lineare (2^24 = 1), con la curva (TRC) del profilo.
    lin: [3][256]i64,
    /// Lineare del profilo → lineare sRGB (con lo stesso bianco), a 2^20.
    m: [3][3]i64,
    /// Luce lineare in [0, 1] (a passi di 1/(enc_n−1)) → byte sRGB.
    enc: [enc_n]u8,

    /// Converte sul posto pixel RGBA a 8 bit (lascia intatto il canale alpha).
    /// I colori fuori dalla gamma sRGB si tagliano, come il rendering colorimetrico
    /// relativo dei profili a matrice.
    pub fn apply(t: *const Transform, rgba: []u8) void {
        // Virgola fissa: luce lineare a 2^24, matrice a 2^20, somma a 64 bit (i
        // primari validati in `Profile.parse` la tengono lontana dal traboccare),
        // indice di `enc` clampato. Senza controlli di sicurezza: 22 ms per 3,7 MP
        // invece di 108 (stessi byte del float, entro 1 livello da lcms).
        @setRuntimeSafety(false);
        // Matrice in variabili locali: le scritture di byte in `rgba` potrebbero
        // toccare `t` (un u8 può fare alias di tutto), e il compilatore la
        // rileggerebbe a ogni pixel.
        const m = t.m;
        var i: usize = 0;
        while (i + 4 <= rgba.len) : (i += 4) {
            const r = t.lin[0][rgba[i]];
            const g = t.lin[1][rgba[i + 1]];
            const b = t.lin[2][rgba[i + 2]];
            var out: [3]u8 = undefined;
            inline for (0..3) |c| {
                const v = (m[c][0] * r + m[c][1] * g + m[c][2] * b + (1 << 29)) >> 30;
                out[c] = t.enc[@intCast(std.math.clamp(v, 0, enc_n - 1))];
            }
            rgba[i..][0..3].* = out;
        }
    }
};

/// Colori primari di sRGB adattati a D50 (Bradford), come nei profili sRGB comuni.
const srgb_colorants = [3][3]f64{
    .{ 0.436066, 0.222488, 0.013916 }, // rXYZ
    .{ 0.385147, 0.716873, 0.097076 }, // gXYZ
    .{ 0.143066, 0.060608, 0.714096 }, // bXYZ
};

fn srgbToLinear(x: f64) f64 {
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
}

fn linearToSrgb(x: f64) f64 {
    return if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
}

/// Prepara in `t` la conversione del profilo `profile` verso sRGB. false (e `t`
/// indefinito) se il profilo non si gestisce o è già sRGB: niente da convertire.
pub fn init(t: *Transform, profile: []const u8) bool {
    const p = Profile.parse(profile) orelse return false;
    if (p.isSrgb()) return false;
    var pm: [3][3]f64 = undefined; // righe X, Y, Z; colonne r, g, b
    var sm: [3][3]f64 = undefined;
    for (0..3) |row| for (0..3) |col| {
        pm[row][col] = p.colorants[col][row];
        sm[row][col] = srgb_colorants[col][row];
    };
    return build(t, pm, sm, p.curves);
}

/// m = S⁻¹ · P: lineare della sorgente → XYZ → lineare sRGB. `pm` e `sm` sono le
/// matrici RGB lineare → XYZ della sorgente e di sRGB, con lo stesso bianco.
fn build(t: *Transform, pm: [3][3]f64, sm: [3][3]f64, curves: [3]Curve) bool {
    const si = invert(sm) orelse return false;
    for (0..3) |row| for (0..3) |col| {
        var s: f64 = 0;
        for (0..3) |k| s += si[row][k] * pm[k][col];
        t.m[row][col] = @intFromFloat(@round(s * (1 << 20)));
    };
    for (0..3) |c| for (0..256) |v| {
        t.lin[c][v] = @intFromFloat(@round(curves[c].eval(@as(f64, @floatFromInt(v)) / 255.0) * (1 << 24)));
    };
    for (&t.enc, 0..) |*e, j| {
        const x = @as(f64, @floatFromInt(j)) / (enc_n - 1);
        e.* = @intFromFloat(@round(std.math.clamp(linearToSrgb(x), 0, 1) * 255));
    }
    return true;
}

fn invert(a: [3][3]f64) ?[3][3]f64 {
    const det = a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1]) -
        a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0]) +
        a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0]);
    if (@abs(det) < 1e-9) return null;
    const d = 1 / det;
    return .{
        .{ (a[1][1] * a[2][2] - a[1][2] * a[2][1]) * d, (a[0][2] * a[2][1] - a[0][1] * a[2][2]) * d, (a[0][1] * a[1][2] - a[0][2] * a[1][1]) * d },
        .{ (a[1][2] * a[2][0] - a[1][0] * a[2][2]) * d, (a[0][0] * a[2][2] - a[0][2] * a[2][0]) * d, (a[0][2] * a[1][0] - a[0][0] * a[1][2]) * d },
        .{ (a[1][0] * a[2][1] - a[1][1] * a[2][0]) * d, (a[0][1] * a[2][0] - a[0][0] * a[2][1]) * d, (a[0][0] * a[1][1] - a[0][1] * a[1][0]) * d },
    };
}

// ── CICP (ITU-T H.273) ──────────────────────────────────────────────────────

/// Colore dichiarato coi codici di ITU-T H.273 invece che con un profilo ICC
/// (box `colr` di tipo `nclx` di HEIF e AVIF): primari e curva di trasferimento.
pub const Cicp = struct { primaries: u16, transfer: u16 };

const d65 = [2]f64{ 0.3127, 0.3290 };
/// Cromaticità xy di R, G, B e del bianco.
const srgb_xy = [4][2]f64{ .{ 0.64, 0.33 }, .{ 0.30, 0.60 }, .{ 0.15, 0.06 }, d65 };

/// Primari col bianco D65. Gli altri (BT.470 M col bianco C, DCI-P3 col bianco
/// del proiettore, XYZ, pellicola) restano senza conversione.
fn cicpPrimaries(code: u16) ?[4][2]f64 {
    return switch (code) {
        1, 2 => srgb_xy, // BT.709 (= sRGB); 2 = non specificato, che tutti leggono come sRGB
        5 => .{ .{ 0.64, 0.33 }, .{ 0.29, 0.60 }, .{ 0.15, 0.06 }, d65 }, // BT.601 a 625 righe (PAL)
        6, 7 => .{ .{ 0.630, 0.340 }, .{ 0.310, 0.595 }, .{ 0.155, 0.070 }, d65 }, // BT.601 a 525 righe, SMPTE 240M
        9 => .{ .{ 0.708, 0.292 }, .{ 0.170, 0.797 }, .{ 0.131, 0.046 }, d65 }, // BT.2020
        12 => .{ .{ 0.680, 0.320 }, .{ 0.265, 0.690 }, .{ 0.150, 0.060 }, d65 }, // Display P3
        22 => .{ .{ 0.630, 0.340 }, .{ 0.295, 0.605 }, .{ 0.155, 0.077 }, d65 }, // EBU Tech 3213
        else => null,
    };
}

/// Curve che a schermo valgono sRGB: sRGB stessa, il non specificato e le curve
/// di ripresa BT.709/601/2020 (che i visualizzatori mostrano come sRGB).
fn cicpSrgbLike(code: u16) bool {
    return switch (code) {
        1, 2, 6, 13, 14, 15 => true,
        else => false,
    };
}

const srgb_curve: Curve = .{ .para = .{ .func = 3, .g = .{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045, 0, 0 } } };

fn cicpCurve(code: u16) ?Curve {
    if (cicpSrgbLike(code)) return srgb_curve;
    return switch (code) {
        4 => .{ .gamma = 2.2 }, // BT.470 M
        5 => .{ .gamma = 2.8 }, // BT.470 B/G
        8 => .{ .gamma = 1 }, // lineare
        else => null, // PQ e HLG (HDR: servirebbe una mappatura dei toni), logaritmiche…
    };
}

/// Matrice RGB lineare → XYZ (righe X, Y, Z; colonne r, g, b) dalle cromaticità:
/// ogni primario con Y = 1, poi scalato perché R + G + B dia il bianco.
fn rgbToXyz(xy: [4][2]f64) ?[3][3]f64 {
    var p: [3][3]f64 = undefined;
    for (0..3) |c| {
        const x = xy[c][0];
        const y = xy[c][1];
        p[0][c] = x / y;
        p[1][c] = 1;
        p[2][c] = (1 - x - y) / y;
    }
    const w = xy[3];
    const white = [3]f64{ w[0] / w[1], 1, (1 - w[0] - w[1]) / w[1] };
    const pi = invert(p) orelse return null;
    for (0..3) |c| {
        var k: f64 = 0;
        for (0..3) |j| k += pi[c][j] * white[j];
        for (0..3) |r| p[r][c] *= k;
    }
    return p;
}

/// Come `init`, per un colore CICP SDR. false (e `t` indefinito) se è già sRGB,
/// HDR (vedi `HdrTransform`) o non è gestito.
pub fn initCicp(t: *Transform, c: Cicp) bool {
    const prim = cicpPrimaries(c.primaries) orelse return false;
    const curve = cicpCurve(c.transfer) orelse return false;
    if ((c.primaries == 1 or c.primaries == 2) and cicpSrgbLike(c.transfer)) return false;
    // Bianco D65 da tutte e due le parti: niente adattamento cromatico.
    return build(t, rgbToXyz(prim) orelse return false, rgbToXyz(srgb_xy) orelse return false, @splat(curve));
}

// ── HDR CICP (PQ / HLG → sRGB, ITU-R BT.2390 + BT.2408) ─────────────────────

/// Voci delle tabelle HDR (12 bit + estremo superiore): copre con margine 4× i
/// campioni a 10 bit di HEIC/AVIF e interpola linearmente quelli a 16 bit.
const hdr_lut_n = 4097;
/// Luminanza di riferimento del bianco diffuso SDR (ITU-R BT.2408, nit;
/// `PL_COLOR_SDR_WHITE = 203.0f` in libplacebo 7.387.0, `colorspace.h:307`).
const hdr_sdr_white_nits: f64 = 203.0;
/// Picco di riferimento assunto senza metadati `mdcv`/`clli` (nit): per HLG è
/// lo schermo di riferimento nominale da 1000 nit (ITU-R BT.2100 / BT.2408;
/// `PL_COLOR_HLG_PEAK = 1000.0f` in libplacebo 7.387.0, `colorspace.h:336`);
/// per PQ senza metadati è una scelta di Zuer (comprime le alte luci fino a
/// 1000 nit verso i 203 nit SDR).
const hdr_peak_nits: f64 = 1000.0;

// Costanti SMPTE ST 2084 (PQ).
const pq_m1: f64 = 2610.0 / 16384.0;
const pq_m2: f64 = (2523.0 / 4096.0) * 128.0;
const pq_c1: f64 = 3424.0 / 4096.0;
const pq_c2: f64 = (2413.0 / 4096.0) * 32.0;
const pq_c3: f64 = (2392.0 / 4096.0) * 32.0;

// Costanti ARIB STD-B67 / ITU-R BT.2100 (HLG).
const hlg_a: f64 = 0.17883277;
const hlg_b: f64 = 1.0 - 4.0 * hlg_a;
const hlg_c: f64 = 0.5 - hlg_a * @log(4.0 * hlg_a);

/// PQ EOTF: segnale in [0, 1] → luminanza normalizzata [0, 1] (= 10000 nit).
fn pqEotf(e: f64) f64 {
    if (e <= 0) return 0;
    if (e >= 1) return 1;
    const p = std.math.pow(f64, e, 1.0 / pq_m2);
    const num = @max(p - pq_c1, 0.0);
    const den = pq_c2 - pq_c3 * p;
    if (den <= 0) return 1;
    return std.math.pow(f64, num / den, 1.0 / pq_m1);
}

/// PQ OETF inversa (luminanza normalizzata [0, 1] → segnale PQ [0, 1]).
fn pqOetf(y: f64) f64 {
    if (y <= 0) return 0;
    if (y >= 1) return 1;
    const ym1 = std.math.pow(f64, y, pq_m1);
    return std.math.pow(f64, (pq_c1 + pq_c2 * ym1) / (1.0 + pq_c3 * ym1), pq_m2);
}

/// HLG OETF inversa: segnale in [0, 1] → luce di scena lineare in [0, 1].
fn hlgInvOetf(e: f64) f64 {
    if (e <= 0) return 0;
    if (e <= 0.5) return (e * e) / 3.0;
    return (@exp((e - hlg_c) / hlg_a) + hlg_b) / 12.0;
}

/// Curva EETF di ITU-R BT.2390: luminanza in ingresso (nit) → luminanza
/// compressa verso il bersaglio SDR (`hdr_sdr_white_nits` = 203 nit) partendo
/// da un picco `hdr_peak_nits` (1000 nit). Sotto il ginocchio `ks` è identità.
fn bt2390OutNits(in_nits: f64) f64 {
    if (in_nits <= 0) return 0;
    const e_lw = pqOetf(hdr_peak_nits / 10000.0);
    const max_lum = pqOetf(hdr_sdr_white_nits / 10000.0) / e_lw;
    const ks = 1.5 * max_lum - 0.5;
    const e1 = @min(1.0, pqOetf(@min(in_nits, hdr_peak_nits) / 10000.0) / e_lw);
    const e2 = if (e1 < ks) e1 else blk: {
        const t = (e1 - ks) / (1.0 - ks);
        const t2 = t * t;
        const t3 = t2 * t;
        break :blk (2.0 * t3 - 3.0 * t2 + 1.0) * ks +
            (t3 - 2.0 * t2 + t) * (1.0 - ks) +
            (-2.0 * t3 + 3.0 * t2) * max_lum;
    };
    return pqEotf(e2 * e_lw) * 10000.0;
}

/// Vero se `c` dichiara un trasferimento HDR gestito (PQ = 16, HLG = 18) con
/// primari noti: il decoder può chiedere 16 bit al codec (es. ImageMagick) e
/// applicare `HdrTransform`.
pub fn isHdr(c: Cicp) bool {
    return (c.transfer == 16 or c.transfer == 18) and cicpPrimaries(c.primaries) != null;
}

/// Mappatura dei toni HDR (PQ o HLG) verso sRGB 8 bit. Grande (~49 KB): allocare
/// sullo heap come `Transform`.
pub const HdrTransform = struct {
    is_hlg: bool,
    /// Lineare nei primari sorgente → lineare sRGB (stesso bianco D65).
    m: [3][3]f32,
    /// Pesi di luminanza Y dei primari sorgente (per l'OOTF di HLG).
    luma_w: [3]f32,
    /// PQ: codice → nit in [0, 10000]. HLG: codice → luce di scena [0, 1].
    lin_lut: [hdr_lut_n]f32,
    /// PQ: codice di max(R,G,B) → fattore `out_sdr / in_nits`.
    /// HLG: `(m_nits - ks_nits) / (peak - ks_nits)` → fattore `out_sdr / m_nits`.
    gain_lut: [hdr_lut_n]f32,
    /// Inizio del ginocchio BT.2390 in nit (~75,5 nit).
    ks_nits: f32,
    enc: [enc_n]u8,

    pub fn init(t: *HdrTransform, c: Cicp) bool {
        if (c.transfer != 16 and c.transfer != 18) return false;
        const prim = cicpPrimaries(c.primaries) orelse return false;
        const pm = rgbToXyz(prim) orelse return false;
        const sm = rgbToXyz(srgb_xy) orelse return false;
        const si = invert(sm) orelse return false;

        t.is_hlg = (c.transfer == 18);
        for (0..3) |row| for (0..3) |col| {
            var s: f64 = 0;
            for (0..3) |k| s += si[row][k] * pm[k][col];
            t.m[row][col] = @floatCast(s);
        };
        t.luma_w = .{ @floatCast(pm[1][0]), @floatCast(pm[1][1]), @floatCast(pm[1][2]) };

        const e_lw = pqOetf(hdr_peak_nits / 10000.0);
        const max_lum = pqOetf(hdr_sdr_white_nits / 10000.0) / e_lw;
        const ks = 1.5 * max_lum - 0.5;
        const ks_n = pqEotf(ks * e_lw) * 10000.0;
        t.ks_nits = @floatCast(ks_n);

        for (0..hdr_lut_n) |i| {
            const x = @as(f64, @floatFromInt(i)) / @as(f64, hdr_lut_n - 1);
            if (!t.is_hlg) {
                const nits = pqEotf(x) * 10000.0;
                t.lin_lut[i] = @floatCast(nits);
                t.gain_lut[i] = if (nits > 0) @floatCast((bt2390OutNits(nits) / hdr_sdr_white_nits) / nits) else 0;
            } else {
                t.lin_lut[i] = @floatCast(hlgInvOetf(x));
                const nits = ks_n + x * (hdr_peak_nits - ks_n);
                t.gain_lut[i] = @floatCast((bt2390OutNits(nits) / hdr_sdr_white_nits) / nits);
            }
        }
        for (&t.enc, 0..) |*e, j| {
            const x = @as(f64, @floatFromInt(j)) / (enc_n - 1);
            e.* = @intFromFloat(@round(std.math.clamp(linearToSrgb(x), 0, 1) * 255));
        }
        return true;
    }

    inline fn lookupU16(lut: *const [hdr_lut_n]f32, v: u16) f32 {
        // 65535 → 4096 esattamente: `pos = v * 4096 / 65535`.
        const pos = @as(f32, @floatFromInt(v)) * (@as(f32, hdr_lut_n - 1) / 65535.0);
        const idx: usize = @min(@as(usize, @intFromFloat(pos)), hdr_lut_n - 2);
        const frac = pos - @as(f32, @floatFromInt(idx));
        return lut[idx] + (lut[idx + 1] - lut[idx]) * frac;
    }

    inline fn mapPixel(t: *const HdrTransform, r16: u16, g16: u16, b16: u16) [3]u8 {
        var r_sdr: f32 = undefined;
        var g_sdr: f32 = undefined;
        var b_sdr: f32 = undefined;
        if (!t.is_hlg) {
            // PQ: EOTF monotona → max(EOTF(c)) = EOTF(max(c)), zero pow nel loop.
            const rn = lookupU16(&t.lin_lut, r16);
            const gn = lookupU16(&t.lin_lut, g16);
            const bn = lookupU16(&t.lin_lut, b16);
            const m16 = @max(r16, @max(g16, b16));
            const gain = lookupU16(&t.gain_lut, m16);
            r_sdr = rn * gain;
            g_sdr = gn * gain;
            b_sdr = bn * gain;
        } else {
            // HLG: OETF inversa → OOTF BT.2100 (1000 nit, γ = 1,2) → EETF BT.2390.
            // Con γ = 1,2 a 1000 nit il segnale al 75% cade a ~203 nit (BT.2408).
            const rs = lookupU16(&t.lin_lut, r16);
            const gs = lookupU16(&t.lin_lut, g16);
            const bs = lookupU16(&t.lin_lut, b16);
            const ys = t.luma_w[0] * rs + t.luma_w[1] * gs + t.luma_w[2] * bs;
            if (ys <= 0) {
                return .{ 0, 0, 0 };
            }
            const ootf: f32 = @as(f32, @floatCast(hdr_peak_nits)) * std.math.pow(f32, ys, 0.2);
            return t.mapNits(rs * ootf, gs * ootf, bs * ootf);
        }
        return t.encode(r_sdr, g_sdr, b_sdr);
    }

    /// Nit nei primari sorgente → sRGB 8 bit. Solo con la tabella di HLG, che va per nit.
    inline fn mapNits(t: *const HdrTransform, rn: f32, gn: f32, bn: f32) [3]u8 {
        const m_nits = @max(rn, @max(gn, bn));
        const gain: f32 = if (m_nits <= t.ks_nits)
            @as(f32, @floatCast(1.0 / hdr_sdr_white_nits))
        else if (m_nits >= @as(f32, @floatCast(hdr_peak_nits)))
            1.0 / m_nits
        else blk: {
            const u = (m_nits - t.ks_nits) / (@as(f32, @floatCast(hdr_peak_nits)) - t.ks_nits);
            const pos = u * @as(f32, hdr_lut_n - 1);
            const idx: usize = @min(@as(usize, @intFromFloat(pos)), hdr_lut_n - 2);
            const frac = pos - @as(f32, @floatFromInt(idx));
            break :blk t.gain_lut[idx] + (t.gain_lut[idx + 1] - t.gain_lut[idx]) * frac;
        };
        return t.encode(rn * gain, gn * gain, bn * gain);
    }

    inline fn encode(t: *const HdrTransform, r_sdr: f32, g_sdr: f32, b_sdr: f32) [3]u8 {
        const m = t.m;
        var out: [3]u8 = undefined;
        inline for (0..3) |c| {
            const lin = m[c][0] * r_sdr + m[c][1] * g_sdr + m[c][2] * b_sdr;
            const clamped = std.math.clamp(lin, 0.0, 1.0);
            const idx: usize = @intFromFloat(@round(clamped * @as(f32, enc_n - 1)));
            out[c] = t.enc[idx];
        }
        return out;
    }

    /// Converte pixel RGB a 16 bit big-endian (come PPM P6 a 65535) in RGBA sRGB
    /// a 8 bit (`a = 255`). `out_rgba8.len` deve essere almeno `(rgb16_be.len / 6) * 4`.
    pub fn apply16BeTo8(t: *const HdrTransform, rgb16_be: []const u8, out_rgba8: []u8) void {
        @setRuntimeSafety(false);
        const n_px = @min(rgb16_be.len / 6, out_rgba8.len / 4);
        var p: usize = 0;
        while (p < n_px) : (p += 1) {
            const src = p * 6;
            const r16 = std.mem.readInt(u16, rgb16_be[src..][0..2], .big);
            const g16 = std.mem.readInt(u16, rgb16_be[src + 2 ..][0..2], .big);
            const b16 = std.mem.readInt(u16, rgb16_be[src + 4 ..][0..2], .big);
            out_rgba8[p * 4 ..][0..3].* = t.mapPixel(r16, g16, b16);
            out_rgba8[p * 4 + 3] = 255;
        }
    }

    /// Ripiego a 8 bit sul posto su RGBA (quando il codec non espone 16 bit, es.
    /// PNG `cICP` o WIC): il canale alpha non passa dal profilo colore.
    pub fn apply8(t: *const HdrTransform, rgba8: []u8) void {
        @setRuntimeSafety(false);
        var i: usize = 0;
        while (i + 4 <= rgba8.len) : (i += 4) {
            const r16: u16 = (@as(u16, rgba8[i]) << 8) | rgba8[i];
            const g16: u16 = (@as(u16, rgba8[i + 1]) << 8) | rgba8[i + 1];
            const b16: u16 = (@as(u16, rgba8[i + 2]) << 8) | rgba8[i + 2];
            rgba8[i..][0..3].* = t.mapPixel(r16, g16, b16);
        }
    }
};

/// HDR come lo consegna il codec HEIF/AVIF di Windows: scRGB lineare (primari sRGB,
/// 1,0 = 80 nit) a 16 bit in virgola mobile → sRGB 8 bit, con la stessa mappatura di
/// `HdrTransform`. Il PQ è in nit veri. L'HLG no: misurato sui runner (Windows Server
/// 2025 e Windows 11 ARM), il codec usa picco 10000 nit e gamma 1,1 al posto dei 1000 nit
/// e 1,2 di BT.2100, e a 8 bit l'immagine risultava quasi nera. Grande: sullo heap.
pub const ScRgbTransform = struct {
    hdr: HdrTransform,
    /// Lineare sRGB → lineare nei primari sorgente.
    inv: [3][3]f32,
    is_hlg: bool,

    pub fn init(t: *ScRgbTransform, c: Cicp) bool {
        if (!isHdr(c)) return false;
        // La tabella per nit serve a tutti e due i casi: è quella di HLG.
        if (!t.hdr.init(.{ .primaries = c.primaries, .transfer = 18 })) return false;
        var m: [3][3]f64 = undefined;
        for (0..3) |i| for (0..3) |j| {
            m[i][j] = t.hdr.m[i][j];
        };
        const inv = invert(m) orelse return false;
        for (0..3) |i| for (0..3) |j| {
            t.inv[i][j] = @floatCast(inv[i][j]);
        };
        t.is_hlg = c.transfer == 18;
        return true;
    }

    /// `n` pixel RGBA half → RGBA 8 bit.
    pub fn apply(t: *const ScRgbTransform, src: [*]const f16, dst: [*]u8, n: usize) void {
        for (0..n) |p| {
            var v: [3]f32 = undefined;
            // NaN, infiniti e negativi da file guasti o fuori gamma: mai dentro le tabelle.
            for (&v, 0..) |*o, c| o.* = std.math.clamp(finite(src[p * 4 + c]), -125, 125);
            var nits: [3]f32 = undefined;
            for (&nits, 0..) |*o, c| {
                const m = t.inv[c];
                o.* = @max(0, (m[0] * v[0] + m[1] * v[1] + m[2] * v[2]) * 80);
            }
            if (t.is_hlg) {
                // F = 10000·s·Y^0,1 → s = F/10000 · (Y di F/10000)^(−0,1/1,1);
                // BT.2100: nit = 1000·s·Y^0,2. In tutto: F/10 · (Y di F)^(0,1/1,1).
                const w = t.hdr.luma_w;
                const y = (w[0] * nits[0] + w[1] * nits[1] + w[2] * nits[2]) / 10000;
                const k: f32 = if (y > 0) 0.1 * std.math.pow(f32, y, 0.1 / 1.1) else 0;
                for (&nits) |*o| o.* *= k;
            }
            dst[p * 4 ..][0..3].* = t.hdr.mapNits(nits[0], nits[1], nits[2]);
            dst[p * 4 + 3] = @intFromFloat(@round(std.math.clamp(finite(src[p * 4 + 3]), 0, 1) * 255));
        }
    }

    inline fn finite(v: f16) f32 {
        return if (std.math.isNan(v)) 0 else v;
    }
};

// ── Lettura del profilo ──────────────────────────────────────────────────────

fn be16(d: []const u8, off: usize) ?u16 {
    if (off > d.len or d.len - off < 2) return null;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn be32(d: []const u8, off: usize) ?u32 {
    if (off > d.len or d.len - off < 4) return null;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

fn s15f16(d: []const u8, off: usize) ?f64 {
    const v = be32(d, off) orelse return null;
    return @as(f64, @floatFromInt(@as(i32, @bitCast(v)))) / 65536.0;
}

/// Curva di risposta (TRC) di un canale: valore del canale in [0, 1] → luce lineare.
const Curve = union(enum) {
    gamma: f64,
    /// Campioni u16 big-endian equispaziati su [0, 1].
    table: []const u8,
    /// parametricCurveType: funzione 0..4, parametri g a b c d e f.
    para: struct { func: u16, g: [7]f64 },

    fn parse(tag: []const u8) ?Curve {
        if (tag.len < 12) return null;
        if (std.mem.eql(u8, tag[0..4], "curv")) {
            const n = be32(tag, 8) orelse return null;
            if (n == 0) return .{ .gamma = 1 };
            if (n == 1) return .{ .gamma = @as(f64, @floatFromInt(be16(tag, 12) orelse return null)) / 256.0 };
            if (12 + @as(u64, n) * 2 > tag.len) return null;
            return .{ .table = tag[12 .. 12 + @as(usize, n) * 2] };
        }
        if (std.mem.eql(u8, tag[0..4], "para")) {
            const func = be16(tag, 8) orelse return null;
            const counts = [_]usize{ 1, 3, 4, 5, 7 };
            if (func >= counts.len) return null;
            var g: [7]f64 = @splat(0);
            for (0..counts[func]) |k| g[k] = s15f16(tag, 12 + 4 * k) orelse return null;
            if (func >= 1 and g[1] == 0) return null; // a = 0: soglia −b/a indefinita
            return .{ .para = .{ .func = func, .g = g } };
        }
        return null;
    }

    fn eval(c: Curve, x: f64) f64 {
        return switch (c) {
            .gamma => |g| std.math.pow(f64, x, g),
            .table => |t| blk: {
                const n = t.len / 2;
                const pos = x * @as(f64, @floatFromInt(n - 1));
                const i: usize = @min(@as(usize, @intFromFloat(@floor(pos))), n - 1);
                const j = @min(i + 1, n - 1);
                const f = pos - @as(f64, @floatFromInt(i));
                const a: f64 = @floatFromInt(std.mem.readInt(u16, t[i * 2 ..][0..2], .big));
                const b: f64 = @floatFromInt(std.mem.readInt(u16, t[j * 2 ..][0..2], .big));
                break :blk (a + (b - a) * f) / 65535.0;
            },
            .para => |p| blk: {
                const g = p.g;
                const y = switch (p.func) {
                    0 => std.math.pow(f64, x, g[0]),
                    1 => if (x >= -g[2] / g[1]) powPos(g[1] * x + g[2], g[0]) else 0,
                    2 => if (x >= -g[2] / g[1]) powPos(g[1] * x + g[2], g[0]) + g[3] else g[3],
                    3 => if (x >= g[4]) powPos(g[1] * x + g[2], g[0]) else g[3] * x,
                    else => if (x >= g[4]) powPos(g[1] * x + g[2], g[0]) + g[5] else g[3] * x + g[6],
                };
                break :blk std.math.clamp(y, 0, 1);
            },
        };
    }
};

fn powPos(base: f64, e: f64) f64 {
    return if (base <= 0) 0 else std.math.pow(f64, base, e);
}

/// Profilo RGB a matrice e curve: colori primari (colonne XYZ D50) e tre TRC. Un
/// profilo in scala di grigi diventa i primari sRGB con la sua curva sui tre
/// canali: il grigio va nella luminanza Y, e in sRGB R = G = B = Y è lo stesso grigio.
const Profile = struct {
    colorants: [3][3]f64,
    curves: [3]Curve,

    fn parse(d: []const u8) ?Profile {
        if (d.len < 132) return null;
        const size = be32(d, 0) orelse return null;
        if (size < 132 or size > d.len) return null;
        const p = d[0..size];
        const gray = std.mem.eql(u8, p[16..20], "GRAY");
        if (!(gray or std.mem.eql(u8, p[16..20], "RGB ")) or !std.mem.eql(u8, p[20..24], "XYZ ")) return null;
        const n = be32(p, 128) orelse return null;
        if (n > 1024 or 132 + @as(usize, n) * 12 > p.len) return null;
        if (gray) {
            const k = Curve.parse(tag(p, n, "kTRC") orelse return null) orelse return null;
            return .{ .colorants = srgb_colorants, .curves = .{ k, k, k } };
        }

        var out: Profile = undefined;
        const xyz_sigs = [_]*const [4]u8{ "rXYZ", "gXYZ", "bXYZ" };
        const trc_sigs = [_]*const [4]u8{ "rTRC", "gTRC", "bTRC" };
        for (0..3) |c| {
            const t = tag(p, n, xyz_sigs[c]) orelse return null;
            if (t.len < 20 or !std.mem.eql(u8, t[0..4], "XYZ ")) return null;
            for (0..3) |k| {
                const v = s15f16(t, 8 + 4 * k) orelse return null;
                // XYZ di un primario reale: fra 0 e ~1. Fuori da [−1, 2] il profilo
                // è rotto, e la matrice potrebbe far traboccare la somma di `apply`.
                if (!(v >= -1 and v <= 2)) return null;
                out.colorants[c][k] = v;
            }
            out.curves[c] = Curve.parse(tag(p, n, trc_sigs[c]) orelse return null) orelse return null;
        }
        return out;
    }

    fn tag(p: []const u8, n: u32, sig: *const [4]u8) ?[]const u8 {
        for (0..n) |i| {
            const e = 132 + i * 12;
            if (!std.mem.eql(u8, p[e..][0..4], sig)) continue;
            const off = be32(p, e + 4) orelse return null;
            const len = be32(p, e + 8) orelse return null;
            if (@as(u64, off) + len > p.len) return null;
            return p[off..][0..len];
        }
        return null;
    }

    /// Già sRGB (entro arrotondamenti dei profili sRGB comuni, che scartano meno
    /// di 2e-4 sui primari): convertire cambierebbe solo qualche byte per
    /// arrotondamento, e costerebbe tempo.
    fn isSrgb(p: Profile) bool {
        for (0..3) |c| for (0..3) |k| {
            if (@abs(p.colorants[c][k] - srgb_colorants[c][k]) > 0.001) return false;
        };
        for (p.curves) |curve| {
            for (0..256) |v| {
                const x = @as(f64, @floatFromInt(v)) / 255.0;
                // Nello spazio codificato: mezzo livello, cioè nessun byte diverso.
                if (@abs(linearToSrgb(curve.eval(x)) - x) > 0.5 / 255.0) return false;
            }
        }
        return true;
    }
};

// ── Estrazione dai contenitori ───────────────────────────────────────────────

/// Profilo incorporato: una fetta del file oppure (PNG compresso, JPEG in più
/// segmenti) memoria di `gpa` da liberare con `deinit`.
pub const Embedded = struct {
    data: []const u8,
    owned: bool,

    pub fn deinit(e: Embedded, gpa: std.mem.Allocator) void {
        if (e.owned) gpa.free(e.data);
    }
};

/// Tetto sulla dimensione di un profilo: quelli reali stanno sotto il mezzo MB.
const max_profile = 4 << 20;

/// Firma TIFF: la hanno anche molti RAW (DNG, NEF, CR2, ARW…), il cui profilo
/// nella IFD0 descrive l'anteprima, non i pixel che rende il decoder.
pub fn isTiff(bytes: []const u8) bool {
    return bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "II*\x00") or std.mem.eql(u8, bytes[0..4], "MM\x00*"));
}

/// Profilo ICC incorporato in un JPEG, PNG, TIFF, WebP, PSD, HEIF o AVIF, o null
/// (assente, contenitore diverso, struttura non valida, memoria esaurita).
pub fn extract(gpa: std.mem.Allocator, bytes: []const u8) ?Embedded {
    if (bytes.len >= 4 and bytes[0] == 0xFF and bytes[1] == 0xD8) return fromJpeg(gpa, bytes);
    if (isPng(bytes)) return fromPng(gpa, bytes);
    if (bytes.len >= 8 and isTiff(bytes)) return fromTiff(bytes);
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return fromWebp(bytes);
    if (bytes.len >= 26 and std.mem.eql(u8, bytes[0..4], "8BPS")) return fromPsd(bytes);
    if (isIsoBmff(bytes)) {
        const icc = (heifColor(bytes) orelse return null).icc orelse return null;
        return .{ .data = icc, .owned = false };
    }
    return null;
}

/// Colore CICP di un HEIF o AVIF senza profilo ICC (se c'è il profilo, vale
/// quello: il `nclx` accanto serve al decoder per la matrice YCbCr), o di un PNG
/// col chunk `cICP` (che lì vale più dell'`iCCP`), o null.
pub fn cicp(bytes: []const u8) ?Cicp {
    if (isPng(bytes)) return (pngChunks(bytes) orelse return null).cicp;
    if (!isIsoBmff(bytes)) return null;
    const c = heifColor(bytes) orelse return null;
    return if (c.icc == null) c.nclx else null;
}

fn isIsoBmff(b: []const u8) bool {
    return b.len >= 12 and std.mem.eql(u8, b[4..8], "ftyp");
}

/// Segmenti APP2 "ICC_PROFILE\0" + numero + totale: il profilo può essere
/// spezzato su più segmenti (64 KB ciascuno), da riunire in ordine.
fn fromJpeg(gpa: std.mem.Allocator, b: []const u8) ?Embedded {
    const sig = "ICC_PROFILE\x00";
    var parts: [256]?[]const u8 = @splat(null);
    var total: usize = 0;
    var pos: usize = 2;
    while (pos + 4 <= b.len) {
        if (b[pos] != 0xFF) return null;
        const marker = b[pos + 1];
        if (marker == 0xFF) { // riempimento
            pos += 1;
            continue;
        }
        if (marker == 0xD9 or marker == 0xDA) break; // fine immagine / inizio dei dati
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            pos += 2;
            continue;
        }
        const len = be16(b, pos + 2) orelse return null;
        if (len < 2 or pos + 2 + len > b.len) return null;
        const seg = b[pos + 4 .. pos + 2 + len];
        if (marker == 0xE2 and seg.len > sig.len + 2 and std.mem.eql(u8, seg[0..sig.len], sig)) {
            const seq = seg[sig.len];
            const count = seg[sig.len + 1];
            if (seq == 0 or seq > count) return null;
            if (total != 0 and total != count) return null;
            total = count;
            parts[seq] = seg[sig.len + 2 ..];
        }
        pos += 2 + len;
    }
    if (total == 0) return null;
    if (total == 1) return .{ .data = parts[1].?, .owned = false };
    var size: usize = 0;
    for (1..total + 1) |k| size += (parts[k] orelse return null).len;
    if (size > max_profile) return null;
    const out = gpa.alloc(u8, size) catch return null;
    var o: usize = 0;
    for (1..total + 1) |k| {
        @memcpy(out[o..][0..parts[k].?.len], parts[k].?);
        o += parts[k].?.len;
    }
    return .{ .data = out, .owned = true };
}

fn isPng(b: []const u8) bool {
    return b.len >= 8 and std.mem.eql(u8, b[0..8], "\x89PNG\r\n\x1a\n");
}

/// Chunk di colore di un PNG, prima dei dati (IDAT).
const PngColor = struct { iccp: ?[]const u8 = null, cicp: ?Cicp = null };

fn pngChunks(b: []const u8) ?PngColor {
    var out: PngColor = .{};
    var pos: usize = 8;
    while (pos + 12 <= b.len) {
        const len = be32(b, pos) orelse return null;
        const kind = b[pos + 4 .. pos + 8];
        if (@as(u64, pos) + 12 + len > b.len) return null;
        const data = b[pos + 8 .. pos + 8 + len];
        if (std.mem.eql(u8, kind, "IDAT") or std.mem.eql(u8, kind, "IEND")) break;
        if (std.mem.eql(u8, kind, "iCCP") and out.iccp == null) out.iccp = data;
        // Matrice 0: i PNG sono RGB. Le altre non sono ammesse, e il chunk si ignora.
        if (std.mem.eql(u8, kind, "cICP") and len == 4 and data[2] == 0 and out.cicp == null)
            out.cicp = .{ .primaries = data[0], .transfer = data[1] };
        pos += 12 + @as(usize, len);
    }
    return out;
}

/// Chunk iCCP (nome, metodo di compressione 0, profilo zlib). Se c'è anche un
/// `cICP` vale quello (PNG terza edizione), e il profilo si ignora.
fn fromPng(gpa: std.mem.Allocator, b: []const u8) ?Embedded {
    const c = pngChunks(b) orelse return null;
    if (c.cicp != null) return null;
    const data = c.iccp orelse return null;
    const nul = std.mem.indexOfScalar(u8, data[0..@min(data.len, 80)], 0) orelse return null;
    if (nul + 2 > data.len or data[nul + 1] != 0) return null;
    var in: std.Io.Reader = .fixed(data[nul + 2 ..]);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    const out = d.reader.allocRemaining(gpa, .limited(max_profile)) catch return null;
    return .{ .data = out, .owned = true };
}

/// Risorsa 1039 (profilo ICC) fra le image resources di un PSD: dopo l'header
/// (26 byte) e i dati del modo colore, blocchi firma, id, nome Pascal pari,
/// dimensione, dati pari.
fn fromPsd(b: []const u8) ?Embedded {
    const mode_len = be32(b, 26) orelse return null;
    const res_at = 30 + @as(u64, mode_len);
    if (res_at > b.len) return null;
    const res_len = be32(b, @intCast(res_at)) orelse return null;
    const end = res_at + 4 + res_len;
    if (end > b.len) return null;
    var pos = res_at + 4;
    while (pos + 12 <= end) {
        const p: usize = @intCast(pos);
        const id = be16(b, p + 4).?;
        const name = (@as(u64, b[p + 6]) + 2) & ~@as(u64, 1); // lunghezza, caratteri, pari
        if (pos + 6 + name + 4 > end) return null;
        const at: usize = @intCast(pos + 6 + name);
        const size = be32(b, at).?;
        if (at + 4 + @as(u64, size) > end) return null;
        if (id == 0x040F) return .{ .data = b[at + 4 ..][0..size], .owned = false };
        pos = at + 4 + @as(u64, size) + (size & 1);
    }
    return null;
}

/// Tag 34675 (InterColorProfile) della prima IFD.
fn fromTiff(b: []const u8) ?Embedded {
    const endian: std.builtin.Endian = if (b[0] == 'I') .little else .big;
    // Offset a 64 bit: un IFD a 0xFFFFFFFF non deve traboccare su un target a 32 bit.
    const rd16 = struct {
        fn f(d: []const u8, off: u64, e: std.builtin.Endian) ?u16 {
            if (off > d.len or d.len - off < 2) return null;
            return std.mem.readInt(u16, d[@intCast(off)..][0..2], e);
        }
    }.f;
    const rd32 = struct {
        fn f(d: []const u8, off: u64, e: std.builtin.Endian) ?u32 {
            if (off > d.len or d.len - off < 4) return null;
            return std.mem.readInt(u32, d[@intCast(off)..][0..4], e);
        }
    }.f;
    const ifd = rd32(b, 4, endian) orelse return null;
    const n = rd16(b, ifd, endian) orelse return null;
    for (0..n) |i| {
        const e = @as(u64, ifd) + 2 + @as(u64, i) * 12;
        const tag_id = rd16(b, e, endian) orelse return null;
        if (tag_id != 34675) continue;
        const kind = rd16(b, e + 2, endian) orelse return null;
        if (kind != 1 and kind != 7) return null; // BYTE o UNDEFINED
        const count = rd32(b, e + 4, endian) orelse return null;
        if (count <= 4) return null; // un profilo non sta nei 4 byte del valore
        const off = rd32(b, e + 8, endian) orelse return null;
        if (@as(u64, off) + count > b.len) return null;
        return .{ .data = b[off..][0..count], .owned = false };
    }
    return null;
}

/// Chunk RIFF "ICCP" del WebP esteso (VP8X).
fn fromWebp(b: []const u8) ?Embedded {
    var pos: usize = 12;
    while (pos + 8 <= b.len) {
        const len = std.mem.readInt(u32, b[pos + 4 ..][0..4], .little);
        if (@as(u64, pos) + 8 + len > b.len) return null;
        if (std.mem.eql(u8, b[pos .. pos + 4], "ICCP")) return .{ .data = b[pos + 8 ..][0..len], .owned = false };
        pos += 8 + @as(usize, len) + (len & 1);
    }
    return null;
}

// ── HEIF / AVIF ──────────────────────────────────────────────────────────────

/// Box ISO-BMFF: tipo e contenuto.
const Box = struct { typ: *const [4]u8, body: []const u8 };

/// Box uno dopo l'altro dentro `d`. Dimensione 1: a 64 bit; 0: fino alla fine.
const Boxes = struct {
    d: []const u8,
    pos: usize = 0,

    fn next(it: *Boxes) ?Box {
        const rest = it.d[it.pos..];
        if (rest.len < 8) return null;
        var size: u64 = be32(rest, 0).?;
        var hdr: usize = 8;
        if (size == 1) {
            if (rest.len < 16) return null;
            size = std.mem.readInt(u64, rest[8..16], .big);
            hdr = 16;
        } else if (size == 0) size = rest.len;
        if (size < hdr or size > rest.len) return null;
        it.pos += @intCast(size);
        return .{ .typ = rest[4..8], .body = rest[hdr..@intCast(size)] };
    }

    fn find(d: []const u8, typ: *const [4]u8) ?[]const u8 {
        var it: Boxes = .{ .d = d };
        while (it.next()) |b| if (std.mem.eql(u8, b.typ, typ)) return b.body;
        return null;
    }
};

const HeifColor = struct { icc: ?[]const u8 = null, nclx: ?Cicp = null };

/// Colore dell'immagine principale: le proprietà `colr` associate all'elemento
/// di `pitm` (`ipco` elenca le proprietà, `ipma` le assegna agli elementi).
/// null se non ne ha.
fn heifColor(b: []const u8) ?HeifColor {
    const meta = Boxes.find(b, "meta") orelse return null;
    if (meta.len < 4) return null;
    const m = meta[4..]; // FullBox: versione e flag
    const pitm = Boxes.find(m, "pitm") orelse return null;
    if (pitm.len < 4) return null;
    const primary: u32 = if (pitm[0] == 0) (be16(pitm, 4) orelse return null) else (be32(pitm, 4) orelse return null);
    const iprp = Boxes.find(m, "iprp") orelse return null;
    const ipco = Boxes.find(iprp, "ipco") orelse return null;
    var c = itemColor(iprp, ipco, primary);
    // Immagine derivata (griglia: le foto degli iPhone; `iden` sopra una
    // griglia): il colore può stare solo sugli elementi da cui deriva (`dimg`),
    // giù fino alle tessere. Come libheif, profilo e nclx mancanti si prendono
    // ciascuno per conto suo: una griglia col solo nclx e il profilo sulle
    // tessere vale come profilo.
    var item = primary;
    var depth: u8 = 0;
    while ((c.icc == null or c.nclx == null) and depth < 4) : (depth += 1) {
        item = firstDimg(Boxes.find(m, "iref") orelse break, item) orelse break;
        const from = itemColor(iprp, ipco, item);
        if (c.icc == null) c.icc = from.icc;
        if (c.nclx == null) c.nclx = from.nclx;
    }
    return if (c.icc != null or c.nclx != null) c else null;
}

fn itemColor(iprp: []const u8, ipco: []const u8, item: u32) HeifColor {
    // Prima gli indici delle proprietà dell'elemento, poi una sola passata su
    // `ipco`: cercando ogni indice da capo, 255 rimandi all'ultima di 32767
    // proprietà costerebbero 8 milioni di box a ogni chiamata.
    var want: std.StaticBitSet(1 << 15) = .empty;
    var boxes: Boxes = .{ .d = iprp };
    find: while (boxes.next()) |box| {
        if (!std.mem.eql(u8, box.typ, "ipma")) continue;
        const d = box.body;
        if (d.len < 8) continue;
        const wide_id = d[0] >= 1; // versione 1: id a 32 bit
        const wide_idx = d[3] & 1 != 0; // flag 1: indici a 15 bit
        const count = be32(d, 4).?;
        var pos: usize = 8;
        entries: for (0..count) |_| {
            const id: u32 = if (wide_id) (be32(d, pos) orelse break) else (be16(d, pos) orelse break);
            pos += if (wide_id) 4 else 2;
            if (pos >= d.len) break;
            const n = d[pos];
            pos += 1;
            if (id != item) {
                pos += @as(usize, n) * @as(usize, if (wide_idx) 2 else 1);
                continue;
            }
            for (0..n) |_| {
                // Il bit alto è "essenziale": non conta per l'indice.
                const idx: u16 = if (wide_idx)
                    (be16(d, pos) orelse break :entries) & 0x7fff
                else if (pos < d.len) d[pos] & 0x7f else break :entries;
                pos += if (wide_idx) 2 else 1;
                want.set(idx);
            }
            // Ogni elemento compare una volta sola fra tutti gli ipma: fermarsi
            // qui tiene lineare il costo anche con voci ripetute ad arte.
            break :find;
        }
    }
    want.unset(0); // 0 = nessuna proprietà
    var out: HeifColor = .{};
    if (want.count() == 0) return out;
    var it: Boxes = .{ .d = ipco };
    var i: usize = 1;
    while (i < 1 << 15) : (i += 1) {
        const prop = it.next() orelse break;
        if (want.isSet(i) and std.mem.eql(u8, prop.typ, "colr")) colr(prop.body, &out);
    }
    return out;
}

/// Proprietà `colr`: profilo ICC (`prof`, `rICC`) o codici CICP (`nclx`).
fn colr(body: []const u8, out: *HeifColor) void {
    if (body.len < 4) return;
    const typ = body[0..4];
    if (std.mem.eql(u8, typ, "prof") or std.mem.eql(u8, typ, "rICC")) {
        if (out.icc == null) out.icc = body[4..];
    } else if (std.mem.eql(u8, typ, "nclx") and body.len >= 8) {
        if (out.nclx == null) out.nclx = .{ .primaries = be16(body, 4).?, .transfer = be16(body, 6).? };
    }
}

/// Primo elemento da cui `from` è derivato (riferimento `dimg` in `iref`).
fn firstDimg(iref: []const u8, from: u32) ?u32 {
    if (iref.len < 4) return null;
    const wide = iref[0] >= 1; // versione 1: id a 32 bit
    const w: usize = if (wide) 4 else 2;
    var it: Boxes = .{ .d = iref[4..] };
    while (it.next()) |ref| {
        if (!std.mem.eql(u8, ref.typ, "dimg")) continue;
        const d = ref.body;
        const id: u32 = if (wide) (be32(d, 0) orelse continue) else (be16(d, 0) orelse continue);
        if (id != from or (be16(d, w) orelse 0) == 0) continue;
        if (wide) return be32(d, w + 2);
        return be16(d, w + 2) orelse null;
    }
    return null;
}

// ── Test ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Profilo RGB a matrice e curve minimale: colori primari `col` e gamma `gamma`
/// (curv con un solo valore), oppure la curva sRGB parametrica se `gamma` è 0.
fn makeProfile(gpa: std.mem.Allocator, col: [3][3]f64, gamma: f64) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendNTimes(gpa, 0, 128);
    const tags = 6;
    try buf.appendNTimes(gpa, 0, 4 + tags * 12);
    std.mem.writeInt(u32, buf.items[128..][0..4], tags, .big);
    @memcpy(buf.items[12..16], "mntr");
    @memcpy(buf.items[16..20], "RGB ");
    @memcpy(buf.items[20..24], "XYZ ");
    @memcpy(buf.items[36..40], "acsp");
    const sigs = [_]*const [4]u8{ "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC" };
    for (sigs, 0..) |sig, i| {
        const off = buf.items.len;
        if (i < 3) {
            try buf.appendSlice(gpa, "XYZ \x00\x00\x00\x00");
            for (0..3) |k| {
                var v: [4]u8 = undefined;
                std.mem.writeInt(i32, &v, @intFromFloat(@round(col[i][k] * 65536)), .big);
                try buf.appendSlice(gpa, &v);
            }
        } else if (gamma > 0) {
            try buf.appendSlice(gpa, "curv\x00\x00\x00\x00\x00\x00\x00\x01");
            var v: [2]u8 = undefined;
            std.mem.writeInt(u16, &v, @intFromFloat(@round(gamma * 256)), .big);
            try buf.appendSlice(gpa, &v);
            try buf.appendSlice(gpa, "\x00\x00");
        } else {
            try buf.appendSlice(gpa, "para\x00\x00\x00\x00\x00\x03\x00\x00");
            for ([_]f64{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045 }) |g| {
                var v: [4]u8 = undefined;
                std.mem.writeInt(i32, &v, @intFromFloat(@round(g * 65536)), .big);
                try buf.appendSlice(gpa, &v);
            }
        }
        const e = 132 + i * 12;
        @memcpy(buf.items[e..][0..4], sig);
        std.mem.writeInt(u32, buf.items[e + 4 ..][0..4], @intCast(off), .big);
        std.mem.writeInt(u32, buf.items[e + 8 ..][0..4], @intCast(buf.items.len - off), .big);
    }
    std.mem.writeInt(u32, buf.items[0..4], @intCast(buf.items.len), .big);
    return buf.toOwnedSlice(gpa);
}

const prophoto = [3][3]f64{ .{ 0.79767, 0.28804, 0.0 }, .{ 0.13519, 0.71188, 0.0 }, .{ 0.03134, 0.00009, 0.82491 } };

test "profilo sRGB: niente da convertire" {
    const p = try makeProfile(testing.allocator, srgb_colorants, 0);
    defer testing.allocator.free(p);
    var t: Transform = undefined;
    try testing.expect(!init(&t, p));
}

test "ProPhoto (gamma 1,8): grigi sulla curva sRGB, bianco e nero fermi" {
    const p = try makeProfile(testing.allocator, prophoto, 1.8);
    defer testing.allocator.free(p);
    const t = try testing.allocator.create(Transform);
    defer testing.allocator.destroy(t);
    try testing.expect(init(t, p));
    var px = [_]u8{ 0, 0, 0, 17, 255, 255, 255, 200, 128, 128, 128, 99, 30, 30, 30, 0 };
    t.apply(&px);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 17, 255, 255, 255, 200 }, px[0..8]);
    // Un grigio resta grigio e cade dove dice la curva: (v/255)^1,8 → sRGB; alpha intatta.
    for ([_]u8{ 128, 30 }, [_]u8{ 99, 0 }, 0..) |v, a, k| {
        const lin = std.math.pow(f64, @as(f64, @floatFromInt(v)) / 255.0, 1.8008); // gamma u8Fixed8
        const want: i32 = @intFromFloat(@round(linearToSrgb(lin) * 255));
        for (0..3) |c| try testing.expect(@abs(@as(i32, px[8 + k * 4 + c]) - want) <= 1);
        try testing.expectEqual(a, px[8 + k * 4 + 3]);
    }
    // Il rosso ProPhoto puro è fuori gamma sRGB: si taglia a un rosso saturo, alpha intatta.
    var red = [_]u8{ 255, 0, 0, 123 };
    t.apply(&red);
    try testing.expectEqual(@as(u8, 255), red[0]);
    try testing.expect(red[1] == 0 and red[2] == 0);
    try testing.expectEqual(@as(u8, 123), red[3]);
}

test "profili non gestiti: niente conversione, niente panic" {
    var t: Transform = undefined;
    try testing.expect(!init(&t, ""));
    try testing.expect(!init(&t, &@as([200]u8, @splat(0xff))));
    const p = try makeProfile(testing.allocator, prophoto, 1.8);
    defer testing.allocator.free(p);
    // Tronchi a ogni lunghezza (la dimensione dichiarata supera i dati).
    for (0..p.len) |n| try testing.expect(!init(&t, p[0..n]));
    // Primari assurdi (s15Fixed16 al massimo): rifiutati prima della matrice.
    const huge = try testing.allocator.dupe(u8, p);
    defer testing.allocator.free(huge);
    const rxyz = Profile.tag(huge, 6, "rXYZ").?;
    const off = @intFromPtr(rxyz.ptr) - @intFromPtr(huge.ptr);
    std.mem.writeInt(u32, huge[off + 8 ..][0..4], 0x7fffffff, .big);
    try testing.expect(!init(&t, huge));
    // CMYK invece di RGB.
    const cmyk = try testing.allocator.dupe(u8, p);
    defer testing.allocator.free(cmyk);
    @memcpy(cmyk[16..20], "CMYK");
    try testing.expect(!init(&t, cmyk));
}

test "curve: tabella e parametriche" {
    // Tabella di 3 campioni: 0, metà, pieno → lineare.
    const tbl = "curv\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x7f\xff\xff\xff";
    const c = Curve.parse(tbl).?;
    try testing.expectApproxEqAbs(@as(f64, 0.25), c.eval(0.25), 1e-4);
    // para tipo 3 = curva sRGB.
    const p = try makeProfile(testing.allocator, srgb_colorants, 0);
    defer testing.allocator.free(p);
    const prof = Profile.parse(p).?;
    for ([_]f64{ 0, 0.02, 0.04045, 0.2, 0.5, 1 }) |x| try testing.expectApproxEqAbs(srgbToLinear(x), prof.curves[0].eval(x), 1e-4);
}

test "estrazione: TIFF, JPEG a più segmenti, PNG compresso, WebP" {
    const gpa = testing.allocator;
    const prof = "profilo-di-prova-0123456789";
    // TIFF little-endian: IFD a 8 con una voce 34675 che punta al profilo.
    {
        var t: [8 + 2 + 12 + 4 + prof.len]u8 = undefined;
        @memcpy(t[0..4], "II*\x00");
        std.mem.writeInt(u32, t[4..8], 8, .little);
        std.mem.writeInt(u16, t[8..10], 1, .little);
        std.mem.writeInt(u16, t[10..12], 34675, .little);
        std.mem.writeInt(u16, t[12..14], 7, .little);
        std.mem.writeInt(u32, t[14..18], prof.len, .little);
        std.mem.writeInt(u32, t[18..22], 26, .little);
        @memset(t[22..26], 0);
        @memcpy(t[26..], prof);
        const e = extract(gpa, &t).?;
        defer e.deinit(gpa);
        try testing.expectEqualStrings(prof, e.data);
    }
    // JPEG: due segmenti APP2 in ordine inverso, poi SOS.
    {
        var j: std.ArrayList(u8) = .empty;
        defer j.deinit(gpa);
        try j.appendSlice(gpa, "\xff\xd8");
        const halves = [_][]const u8{ prof[13..], prof[0..13] };
        for (halves, [_]u8{ 2, 1 }) |h, seq| {
            try j.appendSlice(gpa, "\xff\xe2");
            var l: [2]u8 = undefined;
            std.mem.writeInt(u16, &l, @intCast(2 + 12 + 2 + h.len), .big);
            try j.appendSlice(gpa, &l);
            try j.appendSlice(gpa, "ICC_PROFILE\x00");
            try j.appendSlice(gpa, &.{ seq, 2 });
            try j.appendSlice(gpa, h);
        }
        try j.appendSlice(gpa, "\xff\xda\x00\x02");
        const e = extract(gpa, j.items).?;
        defer e.deinit(gpa);
        try testing.expectEqualStrings(prof, e.data);
    }
    // PNG: IHDR finto, iCCP con il profilo compresso zlib, IDAT.
    {
        var z = try std.Io.Writer.Allocating.initCapacity(gpa, 64);
        defer z.deinit();
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        var comp = try std.compress.flate.Compress.init(&z.writer, window, .zlib, .level_1);
        try comp.writer.writeAll(prof);
        try comp.finish();
        var png: std.ArrayList(u8) = .empty;
        defer png.deinit(gpa);
        try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
        const chunks = [_]struct { k: []const u8, d: []const u8 }{
            .{ .k = "IHDR", .d = &@as([13]u8, @splat(0)) },
            .{ .k = "iCCP", .d = "" },
            .{ .k = "IDAT", .d = "x" },
        };
        for (chunks) |ch| {
            var data: std.ArrayList(u8) = .empty;
            defer data.deinit(gpa);
            if (std.mem.eql(u8, ch.k, "iCCP")) {
                try data.appendSlice(gpa, "ICC\x00\x00");
                try data.appendSlice(gpa, z.written());
            } else try data.appendSlice(gpa, ch.d);
            var l: [4]u8 = undefined;
            std.mem.writeInt(u32, &l, @intCast(data.items.len), .big);
            try png.appendSlice(gpa, &l);
            try png.appendSlice(gpa, ch.k);
            try png.appendSlice(gpa, data.items);
            try png.appendSlice(gpa, "\x00\x00\x00\x00"); // CRC non controllato
        }
        const e = extract(gpa, png.items).?;
        defer e.deinit(gpa);
        try testing.expectEqualStrings(prof, e.data);
    }
    // WebP esteso: VP8X poi ICCP (lunghezza dispari: c'è il byte di riempimento).
    {
        var w: std.ArrayList(u8) = .empty;
        defer w.deinit(gpa);
        try w.appendSlice(gpa, "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00");
        try w.appendNTimes(gpa, 0, 10);
        try w.appendSlice(gpa, "ICCP");
        var l: [4]u8 = undefined;
        std.mem.writeInt(u32, &l, prof.len, .little);
        try w.appendSlice(gpa, &l);
        try w.appendSlice(gpa, prof);
        const e = extract(gpa, w.items).?;
        defer e.deinit(gpa);
        try testing.expectEqualStrings(prof, e.data);
    }
    // Contenitori senza profilo o rotti: null, mai un panic.
    try testing.expect(extract(gpa, "\xff\xd8\xff\xda") == null);
    try testing.expect(extract(gpa, "GIF89a") == null);
    try testing.expect(extract(gpa, "II*\x00\xff\xff\xff\xff") == null);
    try testing.expect(extract(gpa, "\xff\xd8\xff\xe2\xff\xff") == null);
}

test "CICP: Display P3, BT.2020, BT.601, EBU come lcms, sRGB e HDR senza conversione" {
    const gpa = testing.allocator;
    const t = try gpa.create(Transform);
    defer gpa.destroy(t);
    // Riferimento: lcms (magick -set profile … -profile sRGB.icc) con profili ICC
    // equivalenti (primari adattati a D50 con Bradford, curva sRGB); per la curva
    // lineare, la formula sRGB di ImageMagick.
    const p3: Cicp = .{ .primaries = 12, .transfer = 13 };
    const bt2020: Cicp = .{ .primaries = 9, .transfer = 14 };
    const cases = [_]struct { c: Cicp, in: [3]u8, out: [3]u8 }{
        .{ .c = p3, .in = .{ 90, 200, 60 }, .out = .{ 0, 203, 7 } },
        .{ .c = p3, .in = .{ 60, 160, 230 }, .out = .{ 0, 163, 236 } },
        .{ .c = p3, .in = .{ 200, 40, 40 }, .out = .{ 218, 0, 26 } },
        .{ .c = p3, .in = .{ 10, 20, 30 }, .out = .{ 7, 20, 31 } },
        .{ .c = bt2020, .in = .{ 90, 200, 60 }, .out = .{ 0, 210, 0 } },
        .{ .c = bt2020, .in = .{ 60, 160, 230 }, .out = .{ 0, 167, 237 } },
        .{ .c = bt2020, .in = .{ 200, 40, 40 }, .out = .{ 249, 0, 27 } },
        .{ .c = bt2020, .in = .{ 10, 20, 30 }, .out = .{ 0, 21, 31 } },
        .{ .c = .{ .primaries = 5, .transfer = 6 }, .in = .{ 90, 200, 60 }, .out = .{ 80, 200, 64 } },
        .{ .c = .{ .primaries = 5, .transfer = 6 }, .in = .{ 60, 160, 230 }, .out = .{ 50, 160, 229 } },
        .{ .c = .{ .primaries = 6, .transfer = 1 }, .in = .{ 90, 200, 60 }, .out = .{ 99, 197, 58 } },
        .{ .c = .{ .primaries = 7, .transfer = 1 }, .in = .{ 200, 40, 40 }, .out = .{ 195, 49, 39 } },
        .{ .c = .{ .primaries = 22, .transfer = 13 }, .in = .{ 90, 200, 60 }, .out = .{ 84, 196, 59 } },
        .{ .c = .{ .primaries = 22, .transfer = 13 }, .in = .{ 200, 40, 40 }, .out = .{ 202, 50, 39 } },
        .{ .c = .{ .primaries = 1, .transfer = 8 }, .in = .{ 128, 128, 128 }, .out = .{ 188, 188, 188 } },
        .{ .c = .{ .primaries = 1, .transfer = 8 }, .in = .{ 10, 20, 30 }, .out = .{ 56, 79, 96 } },
    };
    for (cases) |k| {
        try testing.expect(initCicp(t, k.c));
        var px = [4]u8{ k.in[0], k.in[1], k.in[2], 77 };
        t.apply(&px);
        for (0..3) |i| testing.expect(@abs(@as(i16, px[i]) - k.out[i]) <= 1) catch |e| {
            std.debug.print("{any} {any}: {any}, atteso {any}\n", .{ k.c, k.in, px, k.out });
            return e;
        };
        try testing.expectEqual(@as(u8, 77), px[3]);
    }
    // Stesso bianco D65 e curva sRGB: i grigi non cambiano.
    for ([_]Cicp{ p3, bt2020 }) |c| {
        try testing.expect(initCicp(t, c));
        for (0..256) |v| {
            var px = [4]u8{ @intCast(v), @intCast(v), @intCast(v), 255 };
            t.apply(&px);
            try testing.expectEqual([4]u8{ @intCast(v), @intCast(v), @intCast(v), 255 }, px);
        }
    }
    // Già sRGB, HDR (PQ, HLG), bianco DCI, codici riservati: niente conversione.
    for ([_][2]u16{ .{ 1, 13 }, .{ 2, 2 }, .{ 1, 1 }, .{ 1, 6 }, .{ 2, 13 }, .{ 9, 16 }, .{ 9, 18 }, .{ 11, 13 }, .{ 0, 13 }, .{ 12, 17 }, .{ 0xffff, 0xffff } }) |c| {
        try testing.expect(!initCicp(t, .{ .primaries = c[0], .transfer = c[1] }));
    }
    // Display P3 da CICP o dal profilo ICC equivalente (quello degli iPhone, a
    // meno di arrotondamenti): stessi byte, entro 1.
    const p3_d50 = [3][3]f64{ .{ 0.515119, 0.241189, -0.00105 }, .{ 0.291978, 0.692244, 0.041879 }, .{ 0.157103, 0.066567, 0.784071 } };
    const prof = try makeProfile(gpa, p3_d50, 0);
    defer gpa.free(prof);
    const t2 = try gpa.create(Transform);
    defer gpa.destroy(t2);
    try testing.expect(init(t2, prof));
    try testing.expect(initCicp(t, p3));
    var prng = std.Random.DefaultPrng.init(0x93);
    for (0..4096) |_| {
        var a: [4]u8 = undefined;
        prng.random().bytes(&a);
        var b = a;
        t.apply(&a);
        t2.apply(&b);
        for (0..3) |i| try testing.expect(@abs(@as(i16, a[i]) - b[i]) <= 1);
        try testing.expectEqual(a[3], b[3]);
    }
}

/// Box ISO-BMFF di prova: dimensione a 32 bit, tipo, poi le parti in fila.
fn testBox(a: std.mem.Allocator, typ: *const [4]u8, parts: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 8;
    for (parts) |part| n += part.len;
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(n), .big);
    try out.appendSlice(a, &size);
    try out.appendSlice(a, typ);
    for (parts) |part| try out.appendSlice(a, part);
    return out.items;
}

/// HEIF minimo: `ftyp`, `meta` (con `pitm`, `iref` se non vuoto, `iprp`), `mdat`.
fn testHeif(a: std.mem.Allocator, pitm: []const u8, iref: []const u8, props: []const []const u8, ipma: []const u8) ![]u8 {
    const iprp = try testBox(a, "iprp", &.{ try testBox(a, "ipco", props), try testBox(a, "ipma", &.{ipma}) });
    const meta = try testBox(a, "meta", &.{ "\x00\x00\x00\x00", try testBox(a, "pitm", &.{pitm}), iref, iprp });
    return std.mem.concat(a, u8, &.{ try testBox(a, "ftyp", &.{"heic\x00\x00\x00\x00mif1heic"}), meta, try testBox(a, "mdat", &.{"\x00\x01\x02\x03"}) });
}

/// Proprietà di prova: 1 ispe, 2 profilo ProPhoto, 3 nclx Display P3, 4 nclx
/// BT.2020 PQ, 5 lo stesso profilo come `rICC`.
fn testProps(a: std.mem.Allocator, prof: []const u8) ![]const []const u8 {
    return a.dupe([]const u8, &.{
        try testBox(a, "ispe", &.{"\x00\x00\x00\x00\x00\x00\x00\x10\x00\x00\x00\x08"}),
        try testBox(a, "colr", &.{ "prof", prof }),
        try testBox(a, "colr", &.{"nclx\x00\x0c\x00\x0d\x00\x00\x80"}),
        try testBox(a, "colr", &.{"nclx\x00\x09\x00\x10\x00\x09\x00"}),
        try testBox(a, "colr", &.{ "rICC", prof }),
    });
}

/// Elemento 1 con profilo e nclx (come scrive libheif); solo nclx (AVIF tipico),
/// con un elemento 2 (alfa, mappa HDR…) di colore diverso; griglia (le foto
/// degli iPhone) con pitm e ipma versione 1 e il colore solo sulla tessera;
/// `iden` sopra una griglia, con iref versione 1, ipma versione 0 a indici larghi
/// e il profilo `rICC` solo sulla tessera.
fn testHeifs(a: std.mem.Allocator, prof: []const u8) ![4][]u8 {
    const props = try testProps(a, prof);
    const pitm1 = "\x00\x00\x00\x00\x00\x01";
    return .{
        // ipma v0, flag 0: 1 voce, elemento 1, proprietà 1, 2 (essenziale), 3.
        try testHeif(a, pitm1, "", props, "\x00\x00\x00\x00" ++ "\x00\x00\x00\x01" ++ "\x00\x01\x03\x01\x82\x03"),
        try testHeif(a, pitm1, "", props, "\x00\x00\x00\x00" ++ "\x00\x00\x00\x02" ++ "\x00\x02\x01\x04" ++ "\x00\x01\x02\x01\x03"),
        // pitm v1 = 10, derivato (dimg) dalle tessere 1 e 2; ipma v1 con indici a 15 bit.
        try testHeif(
            a,
            "\x01\x00\x00\x00\x00\x00\x00\x0a",
            try testBox(a, "iref", &.{ "\x00\x00\x00\x00", try testBox(a, "dimg", &.{"\x00\x0a\x00\x02\x00\x01\x00\x02"}) }),
            props,
            "\x01\x00\x00\x01" ++ "\x00\x00\x00\x02" ++ "\x00\x00\x00\x0a\x01\x00\x01" ++ "\x00\x00\x00\x01\x02\x00\x01\x80\x03",
        ),
        // pitm 20 = iden di 10 = griglia di 1 e 2.
        try testHeif(
            a,
            "\x00\x00\x00\x00\x00\x14",
            try testBox(a, "iref", &.{
                "\x01\x00\x00\x00",
                try testBox(a, "dimg", &.{"\x00\x00\x00\x14\x00\x01\x00\x00\x00\x0a"}),
                try testBox(a, "dimg", &.{"\x00\x00\x00\x0a\x00\x02\x00\x00\x00\x01\x00\x00\x00\x02"}),
            }),
            props,
            "\x00\x00\x00\x01" ++ "\x00\x00\x00\x03" ++ "\x00\x14\x01\x00\x01" ++ "\x00\x0a\x01\x00\x01" ++ "\x00\x01\x01\x80\x05",
        ),
    };
}

test "HEIF/AVIF: colore dell'immagine principale" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const prof = try makeProfile(a, prophoto, 1.8);
    const files = try testHeifs(a, prof);
    const p3: Cicp = .{ .primaries = 12, .transfer = 13 };

    // Profilo e nclx sulla stessa immagine: vale il profilo.
    try testing.expectEqualSlices(u8, prof, extract(a, files[0]).?.data);
    try testing.expect(cicp(files[0]) == null);
    // Solo nclx: quello dell'immagine principale, non dell'elemento 2.
    try testing.expect(extract(a, files[1]) == null);
    try testing.expectEqual(p3, cicp(files[1]).?);
    // Griglia: il colore della prima tessera, anche due livelli sotto.
    try testing.expectEqual(p3, cicp(files[2]).?);
    try testing.expectEqualSlices(u8, prof, extract(a, files[3]).?.data);

    const props = try testProps(a, prof);
    const pitm1 = "\x00\x00\x00\x00\x00\x01";
    // Griglia col solo nclx e il profilo sulla tessera: vale il profilo.
    const mixed = try testHeif(
        a,
        "\x00\x00\x00\x00\x00\x0a",
        try testBox(a, "iref", &.{ "\x00\x00\x00\x00", try testBox(a, "dimg", &.{"\x00\x0a\x00\x01\x00\x01"}) }),
        props,
        "\x00\x00\x00\x00" ++ "\x00\x00\x00\x02" ++ "\x00\x0a\x01\x03" ++ "\x00\x01\x01\x02",
    );
    try testing.expectEqualSlices(u8, prof, extract(a, mixed).?.data);
    try testing.expect(cicp(mixed) == null);

    // Colore solo su un altro elemento e nessun riferimento: niente.
    const other = try testHeif(a, pitm1, "", props, "\x00\x00\x00\x00\x00\x00\x00\x02\x00\x02\x01\x03\x00\x01\x01\x01");
    try testing.expect(extract(a, other) == null and cicp(other) == null);
    // HDR (BT.2020 PQ): letto, rifiutato da `initCicp` SDR ma gestito da `HdrTransform`.
    const pq = try testHeif(a, pitm1, "", props, "\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x01\x04");
    const t = try a.create(Transform);
    try testing.expectEqual(Cicp{ .primaries = 9, .transfer = 16 }, cicp(pq).?);
    try testing.expect(!initCicp(t, cicp(pq).?));
    try testing.expect(isHdr(cicp(pq).?));

    // `meta` con dimensione a 64 bit, `mdat` fino alla fine del file (dimensione 0).
    const meta_body = try std.mem.concat(a, u8, &.{
        "\x00\x00\x00\x00",
        try testBox(a, "pitm", &.{pitm1}),
        try testBox(a, "iprp", &.{ try testBox(a, "ipco", props), try testBox(a, "ipma", &.{"\x00\x00\x00\x00\x00\x00\x00\x01\x00\x01\x01\x03"}) }),
    });
    var size64: [8]u8 = undefined;
    std.mem.writeInt(u64, &size64, 16 + meta_body.len, .big);
    const large = try std.mem.concat(a, u8, &.{ try testBox(a, "ftyp", &.{"avif\x00\x00\x00\x00mif1avif"}), "\x00\x00\x00\x01meta", &size64, meta_body, "\x00\x00\x00\x00mdat\x01\x02" });
    try testing.expectEqual(p3, cicp(large).?);

    // ipma ostile: 2000 voci ripetute dell'elemento 1, ognuna con 255 rimandi
    // all'ultima di 32767 proprietà. Si ferma alla prima voce e scorre ipco una
    // volta sola; leggendo tutte le voci il test non finirebbe.
    var many: std.ArrayList(u8) = .empty;
    for (0..32766) |_| try many.appendSlice(a, "\x00\x00\x00\x08free");
    try many.appendSlice(a, try testBox(a, "colr", &.{"nclx\x00\x0c\x00\x0d\x00\x00\x80"}));
    var hostile: std.ArrayList(u8) = .empty;
    try hostile.appendSlice(a, "\x00\x00\x00\x01\x00\x00\x07\xd0");
    for (0..2000) |_| {
        try hostile.appendSlice(a, "\x00\x01\xff");
        for (0..255) |_| try hostile.appendSlice(a, "\xff\xff");
    }
    try testing.expectEqual(p3, cicp(try testHeif(a, pitm1, "", &.{many.items}, hostile.items)).?);

    // Un MP4 (ftyp senza meta) e scatole che sforano: niente.
    try testing.expect(cicp(try testBox(a, "ftyp", &.{"isom\x00\x00\x02\x00isomiso2"})) == null);
    try testing.expect(cicp("\x00\x00\x00\x10ftypheic\x00\x00\x00\x00\xff\xff\xff\xffmeta") == null);
}

/// Profilo in scala di grigi con la sola curva `kTRC` (`trc`: tag curv o para).
fn makeGrayProfile(a: std.mem.Allocator, trc: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendNTimes(a, 0, 128);
    try buf.appendSlice(a, "\x00\x00\x00\x01kTRC\x00\x00\x00\x90");
    var l: [4]u8 = undefined;
    std.mem.writeInt(u32, &l, @intCast(trc.len), .big);
    try buf.appendSlice(a, &l);
    try buf.appendSlice(a, trc);
    std.mem.writeInt(u32, buf.items[0..4], @intCast(buf.items.len), .big);
    @memcpy(buf.items[16..20], "GRAY");
    @memcpy(buf.items[20..24], "XYZ ");
    @memcpy(buf.items[36..40], "acsp");
    return buf.items;
}

/// PSD minimo: header RGB, niente dati del modo colore, una risorsa qualsiasi
/// col nome dispari e la risorsa 1039 col profilo.
fn testPsd(a: std.mem.Allocator, prof: []const u8) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "8BPS\x00\x01\x00\x00\x00\x00\x00\x00\x00\x03\x00\x00\x00\x08\x00\x00\x00\x10\x00\x08\x00\x03");
    try b.appendSlice(a, "\x00\x00\x00\x00");
    var res: std.ArrayList(u8) = .empty;
    try res.appendSlice(a, "8BIM\x03\xed\x03abc\x00\x00\x00\x05hello\x00");
    try res.appendSlice(a, "8BIM\x04\x0f\x00\x00");
    var l: [4]u8 = undefined;
    std.mem.writeInt(u32, &l, @intCast(prof.len), .big);
    try res.appendSlice(a, &l);
    try res.appendSlice(a, prof);
    if (prof.len % 2 == 1) try res.append(a, 0);
    std.mem.writeInt(u32, &l, @intCast(res.items.len), .big);
    try b.appendSlice(a, &l);
    try b.appendSlice(a, res.items);
    try b.appendSlice(a, "\x00\x00\x00\x00\x00\x00");
    return b.items;
}

/// Lo stesso PNG con un chunk `cICP` (P3, curva sRGB, matrice `matrix`) prima degli altri.
fn withCicp(a: std.mem.Allocator, png: []const u8, matrix: u8) ![]u8 {
    return std.mem.concat(a, u8, &.{ png[0..8], "\x00\x00\x00\x04cICP\x0c\x0d", &.{ matrix, 1 }, "\x00\x00\x00\x00", png[8..] });
}

test "scala di grigi, PSD, PNG con cICP" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const t = try a.create(Transform);

    // Scala di grigi, contro lcms: curva lineare, e una tabella più scura della
    // gamma 2,2 nei mezzitoni (come il "Dot Gain 20%" di Photoshop).
    try testing.expect(init(t, try makeGrayProfile(a, "curv\x00\x00\x00\x00\x00\x00\x00\x00")));
    for ([_][2]u8{ .{ 32, 99 }, .{ 128, 188 }, .{ 200, 229 } }) |k| {
        var px = [4]u8{ k[0], k[0], k[0], 255 };
        t.apply(&px);
        try testing.expectEqual([4]u8{ k[1], k[1], k[1], 255 }, px);
    }
    var table: std.ArrayList(u8) = .empty;
    try table.appendSlice(a, "curv\x00\x00\x00\x00\x00\x00\x01\x00");
    for (0..256) |i| {
        const x = @as(f64, @floatFromInt(i)) / 255;
        const y = std.math.pow(f64, 0.8 * std.math.pow(f64, x, 2.2) + 0.2 * std.math.pow(f64, x, 1.6), 1.15);
        var v: [2]u8 = undefined;
        std.mem.writeInt(u16, &v, @intFromFloat(@min(65535, @round(65535 * y))), .big);
        try table.appendSlice(a, &v);
    }
    try testing.expect(init(t, try makeGrayProfile(a, table.items)));
    for ([_][2]u8{ .{ 32, 23 }, .{ 128, 122 }, .{ 200, 197 } }) |k| {
        var px = [4]u8{ k[0], k[0], k[0], 42 };
        t.apply(&px);
        for (px[0..3]) |c| try testing.expect(@abs(@as(i16, c) - k[1]) <= 1);
        try testing.expectEqual(@as(u8, 42), px[3]);
    }
    // Grigio con la curva sRGB: niente da convertire.
    const srgb_rgb = try makeProfile(a, srgb_colorants, 0);
    const para = srgb_rgb[srgb_rgb.len - 32 ..];
    try testing.expect(std.mem.eql(u8, para[0..4], "para"));
    try testing.expect(!init(t, try makeGrayProfile(a, para)));

    // PSD: la risorsa 1039 dopo una col nome dispari.
    const prof = try makeProfile(a, prophoto, 1.8);
    const psd = try testPsd(a, prof);
    try testing.expectEqualSlices(u8, prof, extract(a, psd).?.data);
    try testing.expect(extract(a, psd[0 .. psd.len - prof.len]) == null);

    // PNG: col cICP vale quello, anche se c'è il profilo; un cICP con matrice
    // non zero non è valido e si ignora.
    const png = try std.mem.concat(a, u8, &.{"\x89PNG\r\n\x1a\n\x00\x00\x00\x00IDAT\x00\x00\x00\x00"});
    try testing.expectEqual(Cicp{ .primaries = 12, .transfer = 13 }, cicp(try withCicp(a, png, 0)).?);
    try testing.expect(cicp(try withCicp(a, png, 1)) == null);
    try testing.expect(cicp(png) == null);
}

test "file troncati o corrotti: niente panic" {
    const gpa = testing.allocator;
    const prof = try makeProfile(gpa, prophoto, 1.8);
    defer gpa.free(prof);
    // Contenitori veri con dentro un profilo vero: JPEG (un segmento), TIFF, PNG, WebP.
    var jpg: std.ArrayList(u8) = .empty;
    defer jpg.deinit(gpa);
    try jpg.appendSlice(gpa, "\xff\xd8\xff\xe2");
    var l: [2]u8 = undefined;
    std.mem.writeInt(u16, &l, @intCast(2 + 14 + prof.len), .big);
    try jpg.appendSlice(gpa, &l);
    try jpg.appendSlice(gpa, "ICC_PROFILE\x00\x01\x01");
    try jpg.appendSlice(gpa, prof);
    try jpg.appendSlice(gpa, "\xff\xda\x00\x02");
    var tif: std.ArrayList(u8) = .empty;
    defer tif.deinit(gpa);
    try tif.appendSlice(gpa, "MM\x00*\x00\x00\x00\x08\x00\x01\x87\x73\x00\x07");
    var c4: [4]u8 = undefined;
    std.mem.writeInt(u32, &c4, @intCast(prof.len), .big);
    try tif.appendSlice(gpa, &c4);
    try tif.appendSlice(gpa, "\x00\x00\x00\x1a\x00\x00\x00\x00");
    try tif.appendSlice(gpa, prof);

    // PNG: iCCP col profilo compresso zlib (passa dall'inflate di std).
    var z = try std.Io.Writer.Allocating.initCapacity(gpa, 256);
    defer z.deinit();
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var comp = try std.compress.flate.Compress.init(&z.writer, window, .zlib, .level_1);
    try comp.writer.writeAll(prof);
    try comp.finish();
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(gpa);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, &c4, @intCast(5 + z.written().len), .big);
    try png.appendSlice(gpa, &c4);
    try png.appendSlice(gpa, "iCCPICC\x00\x00");
    try png.appendSlice(gpa, z.written());
    try png.appendSlice(gpa, "\x00\x00\x00\x00\x00\x00\x00\x00IDAT\x00\x00\x00\x00");
    // WebP esteso: VP8X poi ICCP.
    var webp: std.ArrayList(u8) = .empty;
    defer webp.deinit(gpa);
    try webp.appendSlice(gpa, "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00");
    try webp.appendNTimes(gpa, 0, 10);
    try webp.appendSlice(gpa, "ICCP");
    std.mem.writeInt(u32, &c4, @intCast(prof.len), .little);
    try webp.appendSlice(gpa, &c4);
    try webp.appendSlice(gpa, prof);

    // HEIF: profilo, solo nclx, griglia, iden sopra una griglia.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const heifs = try testHeifs(arena_state.allocator(), prof);

    const t = try gpa.create(Transform);
    defer gpa.destroy(t);
    var px = [_]u8{ 10, 200, 30, 255 };
    const psd = try testPsd(arena_state.allocator(), prof);
    const png_cicp = try withCicp(arena_state.allocator(), png.items, 0);
    const gray_prof = try makeGrayProfile(arena_state.allocator(), "curv\x00\x00\x00\x00\x00\x00\x00\x01\x01\xcd\x00\x00");
    const gray_jpg = try std.mem.concat(arena_state.allocator(), u8, &.{ jpg.items[0..4], &.{ 0, @intCast(2 + 14 + gray_prof.len) }, "ICC_PROFILE\x00\x01\x01", gray_prof, "\xff\xda\x00\x02" });
    for ([_][]const u8{ jpg.items, tif.items, png.items, webp.items, heifs[0], heifs[1], heifs[2], heifs[3], psd, png_cicp, gray_jpg }) |file| {
        // Integro: il colore si estrae e si converte.
        if (extract(gpa, file)) |e| {
            try testing.expect(init(t, e.data));
            e.deinit(gpa);
        } else try testing.expect(initCicp(t, cicp(file).?));
        // Ogni troncamento.
        for (0..file.len) |n| {
            if (extract(gpa, file[0..n])) |x| {
                if (init(t, x.data)) t.apply(&px);
                x.deinit(gpa);
            }
            if (cicp(file[0..n])) |c| if (initCicp(t, c)) t.apply(&px);
        }
        // Byte a caso in posizioni a caso.
        const buf = try gpa.dupe(u8, file);
        defer gpa.free(buf);
        var prng = std.Random.DefaultPrng.init(0x1cc);
        const rnd = prng.random();
        for (0..150) |_| {
            @memcpy(buf, file);
            for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| buf[rnd.uintLessThan(usize, buf.len)] = rnd.int(u8);
            if (extract(gpa, buf)) |x| {
                if (init(t, x.data)) t.apply(&px);
                x.deinit(gpa);
            }
            if (cicp(buf)) |c| if (initCicp(t, c)) t.apply(&px);
        }
    }
}

test "HDR CICP (PQ e HLG): mappatura BT.2390 / BT.2408 verso sRGB" {
    const gpa = testing.allocator;
    const hdr = try gpa.create(HdrTransform);
    defer gpa.destroy(hdr);

    // Solo PQ (16) e HLG (18) con primari noti sono HDR gestiti.
    try testing.expect(isHdr(.{ .primaries = 9, .transfer = 16 }));
    try testing.expect(isHdr(.{ .primaries = 9, .transfer = 18 }));
    try testing.expect(isHdr(.{ .primaries = 12, .transfer = 16 }));
    try testing.expect(!isHdr(.{ .primaries = 9, .transfer = 13 }));
    try testing.expect(!isHdr(.{ .primaries = 99, .transfer = 16 }));

    // PQ (BT.2020): nero = 0, grigio 18% (36,5 nit → 118), 100 nit (186),
    // bianco diffuso 203 nit (229), picco 1000 nit (255), oltre 1000 nit (255).
    try testing.expect(hdr.init(.{ .primaries = 9, .transfer = 16 }));
    const pq_cases = [_]struct { nits: f64, want: u8 }{
        .{ .nits = 0.0, .want = 0 },
        .{ .nits = 10.0, .want = 63 },
        .{ .nits = 36.5, .want = 118 },
        .{ .nits = 100.0, .want = 186 },
        .{ .nits = 203.0, .want = 229 },
        .{ .nits = 400.0, .want = 250 },
        .{ .nits = 1000.0, .want = 255 },
        .{ .nits = 4000.0, .want = 255 },
    };
    var prev: u8 = 0;
    for (pq_cases) |k| {
        const v16: u16 = @intFromFloat(@round(pqOetf(k.nits / 10000.0) * 65535.0));
        var in16: [6]u8 = undefined;
        std.mem.writeInt(u16, in16[0..2], v16, .big);
        std.mem.writeInt(u16, in16[2..4], v16, .big);
        std.mem.writeInt(u16, in16[4..6], v16, .big);
        var out8: [4]u8 = undefined;
        hdr.apply16BeTo8(&in16, &out8);
        for (out8[0..3]) |c| try testing.expect(@abs(@as(i16, c) - k.want) <= 1);
        try testing.expectEqual(@as(u8, 255), out8[3]);
        try testing.expect(out8[0] >= prev);
        prev = out8[0];

        // Ripiego a 8 bit: coerente entro 2 livelli (quantizzazione a 8 bit), alpha intatta.
        var p8 = [4]u8{ @intCast(v16 >> 8), @intCast(v16 >> 8), @intCast(v16 >> 8), 88 };
        hdr.apply8(&p8);
        try testing.expect(@abs(@as(i16, p8[0]) - k.want) <= 2);
        try testing.expectEqual(@as(u8, 88), p8[3]);
    }

    // HLG (BT.2020): segnale 0 = 0, 50% ≈ 137, 75% (= 203 nit BT.2408) = 229, 100% = 255.
    try testing.expect(hdr.init(.{ .primaries = 9, .transfer = 18 }));
    const hlg_cases = [_]struct { sig: f64, want: u8 }{
        .{ .sig = 0.0, .want = 0 },
        .{ .sig = 0.25, .want = 61 },
        .{ .sig = 0.50, .want = 137 },
        .{ .sig = 0.75, .want = 229 },
        .{ .sig = 1.0, .want = 255 },
    };
    prev = 0;
    for (hlg_cases) |k| {
        const v16: u16 = @intFromFloat(@round(k.sig * 65535.0));
        var in16: [6]u8 = undefined;
        std.mem.writeInt(u16, in16[0..2], v16, .big);
        std.mem.writeInt(u16, in16[2..4], v16, .big);
        std.mem.writeInt(u16, in16[4..6], v16, .big);
        var out8: [4]u8 = undefined;
        hdr.apply16BeTo8(&in16, &out8);
        for (out8[0..3]) |c| try testing.expect(@abs(@as(i16, c) - k.want) <= 1);
        try testing.expectEqual(@as(u8, 255), out8[3]);
        try testing.expect(out8[0] >= prev);
        prev = out8[0];
    }

    // Rosso puro BT.2020 in HLG: canale rosso saturato, verde/blu a 0 (nessun NaN/clipping invertito).
    var red16 = [6]u8{ 0xFF, 0xFF, 0, 0, 0, 0 };
    var red8: [4]u8 = undefined;
    hdr.apply16BeTo8(&red16, &red8);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, red8);
}

test "HDR scRGB di Windows: i campioni misurati danno gli stessi colori del PQ e dell'HLG" {
    const t = try testing.allocator.create(ScRgbTransform);
    defer testing.allocator.destroy(t);
    const ref = try testing.allocator.create(HdrTransform);
    defer testing.allocator.destroy(ref);
    // Campioni half letti dai runner, e i codici a 8 bit del file da cui vengono.
    const cases = [_]struct { c: Cicp, half: [3]u16, code: [3]u8 }{
        .{ .c = .{ .primaries = 9, .transfer = 18 }, .half = .{ 0x40cf, 0x4367, 0x4ea4 }, .code = .{ 90, 90, 190 } },
        .{ .c = .{ .primaries = 12, .transfer = 18 }, .half = .{ 0x43b9, 0x43c2, 0x4e8a }, .code = .{ 90, 90, 190 } },
        .{ .c = .{ .primaries = 9, .transfer = 16 }, .half = .{ 0xb8ce, 0x3084, 0x4a92 }, .code = .{ 90, 90, 190 } },
        .{ .c = .{ .primaries = 9, .transfer = 18 }, .half = .{ 0x48b8, 0x48b8, 0x48b8 }, .code = .{ 136, 136, 136 } },
        .{ .c = .{ .primaries = 9, .transfer = 18 }, .half = .{ 0x57c4, 0x57c4, 0x57c4 }, .code = .{ 255, 255, 255 } },
    };
    for (cases) |k| {
        try testing.expect(t.init(k.c));
        try testing.expect(ref.init(k.c));
        const src = [4]f16{ @bitCast(k.half[0]), @bitCast(k.half[1]), @bitCast(k.half[2]), 1 };
        var out: [4]u8 = undefined;
        t.apply(&src, &out, 1);
        var want = [4]u8{ k.code[0], k.code[1], k.code[2], 255 };
        ref.apply8(&want);
        for (out, want) |a, b| try testing.expect(@abs(@as(i16, a) - b) <= 3);
    }
    // Valori impossibili da un file guasto.
    const inf = std.math.inf(f16);
    const bad = [8]f16{ std.math.nan(f16), inf, -inf, std.math.nan(f16), -1, -1, -1, 0 };
    var out: [8]u8 = undefined;
    t.apply(&bad, &out, 2);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, out[4..]);
}
