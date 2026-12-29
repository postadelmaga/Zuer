//! Griglie di card degli overlay (YouTube, esplora file): dove stanno le righe e
//! come si aggancia lo scroll. Lo scroll è `zicro.scroll.Scroll`, lo stesso del
//! testo: passo e easing della rotella, scrollbar flottante, drag del thumb. Qui
//! c'è solo la geometria che gli serve e il tempo tra un disegno e l'altro.

const std = @import("std");
const zscroll = @import("zicro").scroll;

/// Numero minimo e massimo di colonne per le griglie di card responsive (#87).
pub const min_cols: i32 = 2;
pub const max_cols: i32 = 8;
/// Larghezza logica bersaglio per una card di griglia (in pixel logici).
/// Produce: 420 px → 2 col, 700 px → 3 col, 1000 px → 4 col, 1920/3840 px → 8 col;
/// con scala 2 le colonne restano determinate dalla larghezza logica (`W / scale`).
pub const target_card_w_logical: f32 = 210.0;

/// Margine laterale (in pixel fisici) proporzionato alla scala della finestra.
pub fn sideMarginPx(W_px: u32, scale: f32) i32 {
    const sc = if (std.math.isFinite(scale) and scale > 0.25) scale else 1.0;
    const wi: i32 = @intCast(W_px);
    const want: i32 = @intFromFloat(@round(24.0 * sc));
    return @max(12, @min(@divTrunc(wi, 20), want));
}

/// UN solo calcolo delle colonne (fra `min_cols = 2` e `max_cols = 8`) a partire
/// dalla larghezza logica disponibile (`(W_px - 2 * side_px) / scale`), condiviso
/// da disegno, clic/hover, frecce, PagSu/PagGiù, `revealRow` e priorità miniature.
pub fn colsForFrame(W_px: u32, scale: f32) i32 {
    const sc = if (std.math.isFinite(scale) and scale > 0.25) scale else 1.0;
    const side = sideMarginPx(W_px, sc);
    const avail_px: f32 = @floatFromInt(@max(@as(i32, @intCast(W_px)) - 2 * side, 0));
    const avail_logical = avail_px / sc;
    const raw: i32 = @intFromFloat(@floor(avail_logical / target_card_w_logical));
    return std.math.clamp(raw, min_cols, max_cols);
}

/// Geometria di una griglia: righe alte `card_h` separate da `gap`, mostrate in
/// una banda alta `vis_rows` righe che parte da `grid_y`. La scrollbar sta sul
/// bordo destro della banda, a `right`.
pub const Geom = struct {
    grid_x: i32,
    grid_y: i32,
    right: i32,
    card_h: i32,
    gap: i32,
    total_rows: i32,
    vis_rows: i32,

    /// Passo verticale tra due righe di card.
    pub fn pitch(g: Geom) i32 {
        return g.card_h + g.gap;
    }

    /// Altezza della banda visibile (le card fuori sono tagliate).
    pub fn bandH(g: Geom) i32 {
        return g.vis_rows * g.pitch() - g.gap;
    }

    /// Altezza di tutte le righe di card.
    pub fn contentH(g: Geom) i32 {
        return @max(0, g.total_rows * g.pitch() - g.gap);
    }

    /// Y della riga `row` spostata dallo scroll `pos`, o null se nemmeno un pixel
    /// della riga cade nella banda.
    pub fn rowY(g: Geom, pos: f32, row: i32) ?i32 {
        const y = g.grid_y + row * g.pitch() - @as(i32, @intFromFloat(@round(pos)));
        if (y + g.card_h <= g.grid_y or y >= g.grid_y + g.bandH()) return null;
        return y;
    }

    /// La coordinata `y` cade nella banda? (hit-test della parte visibile)
    pub fn inBand(g: Geom, y: f32) bool {
        return y >= @as(f32, @floatFromInt(g.grid_y)) and y < @as(f32, @floatFromInt(g.grid_y + g.bandH()));
    }
};

/// Lo scroll di una griglia: lo `Scroll` di zicro più l'istante dell'ultimo tick
/// (gli overlay si ridisegnano a frame rate variabile).
pub const GridScroll = struct {
    sc: zscroll.Scroll = .{},
    last_ms: i64 = 0,

    pub fn reset(s: *GridScroll) void {
        s.* = .{};
    }

    /// Scroll corrente in pixel.
    pub fn pos(s: *const GridScroll) f32 {
        return s.sc.scrollY();
    }

    /// Allinea viewport e contenuto dello `Scroll` alla geometria di adesso: va
    /// chiamata prima di passargli input o di disegnarlo.
    pub fn sync(s: *GridScroll, g: Geom) void {
        s.sc.setViewport(.{
            .x = @floatFromInt(g.grid_x),
            .y = @floatFromInt(g.grid_y),
            .w = @floatFromInt(g.right - g.grid_x),
            .h = @floatFromInt(g.bandH()),
        });
        s.sc.setContent(@floatFromInt(g.right - g.grid_x), @floatFromInt(g.contentH()));
    }

    /// Puntatore mosso: hover e drag della scrollbar. `consumed` = il moto è
    /// della scrollbar (niente hover sulle card); `redraw` = serve un frame.
    pub fn onMotion(s: *GridScroll, g: Geom, x: f32, y: f32) struct { consumed: bool, redraw: bool } {
        s.sync(g);
        const area = s.sc.in_area;
        const bar = s.sc.over_bar;
        const consumed = s.sc.onMotion(x, y);
        const changed = area != s.sc.in_area or bar[0] != s.sc.over_bar[0] or bar[1] != s.sc.over_bar[1];
        return .{ .consumed = consumed, .redraw = consumed or changed };
    }

    /// Tasto sinistro premuto: true se ha preso la scrollbar (inizio drag).
    pub fn onPress(s: *GridScroll, g: Geom, x: f32, y: f32) bool {
        s.sync(g);
        return s.sc.onButtonDown(x, y);
    }

    /// Tasto rilasciato (o overlay chiuso): fine dell'eventuale drag.
    pub fn onRelease(s: *GridScroll) bool {
        return s.sc.onButtonUp();
    }

    /// Porta la riga `row` tutta dentro la banda (selezione da tastiera).
    pub fn revealRow(s: *GridScroll, g: Geom, row: i32) void {
        s.sync(g);
        const top: f32 = @floatFromInt(row * g.pitch());
        s.sc.reveal(.vertical, top, top + @as(f32, @floatFromInt(g.card_h)));
    }

    /// Avanza easing e dissolvenze della scrollbar all'istante `now_ms`.
    /// Ritorna true se serve un altro frame.
    pub fn tick(s: *GridScroll, g: Geom, now_ms: i64) bool {
        s.sync(g);
        const dt: f32 = if (s.last_ms == 0) 1.0 / 60.0 else std.math.clamp(@as(f32, @floatFromInt(now_ms - s.last_ms)) / 1000.0, 0, 0.1);
        const more = s.sc.tick(dt);
        s.last_ms = if (!more) 0 else if (now_ms == 0) 1 else now_ms;
        return more;
    }

    /// Prima riga almeno in parte visibile.
    pub fn topRow(s: *const GridScroll, g: Geom) i32 {
        return @intFromFloat(@floor(s.pos() / @as(f32, @floatFromInt(@max(g.pitch(), 1)))));
    }
};

const test_geom: Geom = .{ .grid_x = 0, .grid_y = 100, .right = 400, .card_h = 90, .gap = 10, .total_rows = 10, .vis_rows = 3 };

test "geom: banda e contenuto" {
    try std.testing.expectEqual(@as(i32, 290), test_geom.bandH());
    try std.testing.expectEqual(@as(i32, 990), test_geom.contentH());
}

test "rowY: le righe a metà restano, quelle fuori banda no" {
    try std.testing.expectEqual(@as(?i32, 100), test_geom.rowY(0, 0));
    try std.testing.expectEqual(@as(?i32, 55), test_geom.rowY(45, 0)); // tagliata in alto
    try std.testing.expectEqual(@as(?i32, null), test_geom.rowY(100, 0)); // uscita del tutto
    try std.testing.expectEqual(@as(?i32, 355), test_geom.rowY(45, 3)); // spunta dal fondo
    try std.testing.expectEqual(@as(?i32, null), test_geom.rowY(0, 3));
}

test "GridScroll: la rotella e il reveal passano dallo Scroll di zicro" {
    var s: GridScroll = .{};
    s.sync(test_geom);
    s.sc.wheel(.vertical, 15);
    var now: i64 = 1000;
    while (s.tick(test_geom, now)) now += 16;
    try std.testing.expectApproxEqAbs(15 * zscroll.wheel_gain, s.pos(), 0.01);
    s.revealRow(test_geom, 9); // ultima riga: lo scroll arriva in fondo
    while (s.tick(test_geom, now)) now += 16;
    try std.testing.expectApproxEqAbs(@as(f32, 990 - 290), s.pos(), 0.01);
    try std.testing.expectEqual(@as(i32, 7), s.topRow(test_geom));
}

test "colsForFrame: responsive 2..8 colonne in larghezza logica e invarianza a scala 2" {
    try std.testing.expectEqual(@as(i32, 2), colsForFrame(420, 1.0));
    try std.testing.expectEqual(@as(i32, 3), colsForFrame(700, 1.0));
    try std.testing.expectEqual(@as(i32, 4), colsForFrame(1000, 1.0));
    try std.testing.expectEqual(@as(i32, 8), colsForFrame(1920, 1.0));
    try std.testing.expectEqual(@as(i32, 8), colsForFrame(3840, 1.0));
    // Scala 2: 2000 px fisici = 1000 px logici -> 4 colonne (come 1000 px a scala 1).
    try std.testing.expectEqual(@as(i32, 4), colsForFrame(2000, 2.0));
    // 1400 px fisici a scala 2 = 700 px logici -> 3 colonne.
    try std.testing.expectEqual(@as(i32, 3), colsForFrame(1400, 2.0));
    // 840 px fisici a scala 2 = 420 px logici -> 2 colonne.
    try std.testing.expectEqual(@as(i32, 2), colsForFrame(840, 2.0));
    // 3840 px fisici a scala 2 = 1920 px logici -> 8 colonne.
    try std.testing.expectEqual(@as(i32, 8), colsForFrame(3840, 2.0));
}

/// Geometria pura dell'intestazione controlli YouTube (pulsante «Coda» +
/// controllo segmentato qualità) per una colonna larga `wp` con `n_qual`
/// segmenti: su una riga sola se c'è spazio, impilata su due righe senza alcuna
/// sovrapposizione su finestre strette (da 420 px in su e anche sotto).
pub const YtControlsGeom = struct {
    stacked: bool,
    band_h: i32,
    chip_w: i32,
    chip_h: i32,
    queue_w: i32,

    pub fn compute(wp: i32, n_qual: i32) YtControlsGeom {
        const base_chip_w: i32 = 54;
        const chip_h: i32 = 28;
        const queue_w: i32 = 96;
        const seg_w = n_qual * base_chip_w + 6;
        const need_one_row = (queue_w + 6) + 12 + seg_w;
        if (wp >= need_one_row) {
            return .{
                .stacked = false,
                .band_h = 48,
                .chip_w = base_chip_w,
                .chip_h = chip_h,
                .queue_w = queue_w,
            };
        }
        const eff_chip_w = @min(base_chip_w, @max(34, @divTrunc(@max(wp - 6, n_qual * 34), n_qual)));
        return .{
            .stacked = true,
            .band_h = chip_h * 2 + 24,
            .chip_w = eff_chip_w,
            .chip_h = chip_h,
            .queue_w = @min(queue_w, @max(64, wp - 6)),
        };
    }

    pub fn queueRect(self: YtControlsGeom, xp: i32, wp: i32, y_top: i32) [4]i32 {
        _ = wp;
        const y = if (self.stacked) y_top + 8 else y_top + @divTrunc(self.band_h - self.chip_h, 2);
        return .{ xp + 3, y, self.queue_w, self.chip_h };
    }

    pub fn qualRect(self: YtControlsGeom, xp: i32, wp: i32, y_top: i32, n_qual: i32, idx: i32) [4]i32 {
        const x0 = if (self.stacked)
            xp + 3
        else
            xp + wp - n_qual * self.chip_w - 3;
        const y = if (self.stacked)
            y_top + 8 + self.chip_h + 10
        else
            y_top + @divTrunc(self.band_h - self.chip_h, 2);
        return .{ x0 + idx * self.chip_w, y, self.chip_w, self.chip_h };
    }
};

test "YtControlsGeom: zero sovrapposizioni da 420 px a 3840 px e con scala 2" {
    const rectsOverlap = struct {
        fn f(a: [4]i32, b: [4]i32) bool {
            // Includi il bordo da 3 px dei binari esterni.
            return (a[0] - 3) < (b[0] + b[2] + 3) and (b[0] - 3) < (a[0] + a[2] + 3) and
                (a[1] - 3) < (b[1] + b[3] + 3) and (b[1] - 3) < (a[1] + a[3] + 3);
        }
    }.f;
    for ([_]u32{ 420, 480, 600, 700, 1000, 1920, 3840 }) |w| {
        for ([_]f32{ 1.0, 2.0 }) |sc| {
            const side = sideMarginPx(w, sc);
            const wp = @max(@as(i32, @intCast(w)) - 2 * side, 120);
            const g = YtControlsGeom.compute(wp, 5);
            const qr = g.queueRect(side, wp, 68);
            try std.testing.expect(qr[0] - 3 >= side);
            try std.testing.expect(qr[0] + qr[2] + 3 <= side + wp);
            var i: i32 = 0;
            while (i < 5) : (i += 1) {
                const cr = g.qualRect(side, wp, 68, 5, i);
                try std.testing.expect(!rectsOverlap(qr, cr));
                try std.testing.expect(cr[0] - 3 >= side);
                try std.testing.expect(cr[0] + cr[2] + 3 <= side + wp);
            }
        }
    }
}
