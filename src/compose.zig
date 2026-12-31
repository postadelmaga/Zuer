//! Compositing CPU dei frame di zuer-gui: dalla sorgente rasterizzata (immagine,
//! frame mesh/video) al buffer RGBA della finestra in aspect-fit con zoom/pan
//! (`composeFrame`), più la selezione testo, la barra linguette e la geometria
//! del blit condivisa (`textBlitGeom`) che tiene allineati pittura per viewport,
//! selezione e hit-test. Tutte funzioni pure su buffer + parametri: nessuno stato
//! del viewer, così la matematica del compositing sta in un modulo solo.

const std = @import("std");
const builtin = @import("builtin");
const aspect_fit = @import("aspect_fit.zig");
const scheduler = @import("scheduler.zig");
const text_render = @import("text_render.zig");
const table_render = @import("table_render.zig");
const ui_theme = @import("ui_theme.zig");

/// Soglia minima di pixel di destinazione oltre cui `composeFrame` (e i livelli
/// grandi di `MipChain`) distribuiscono le fasce di righe sullo scheduler.
/// 1 MP: 1000×700 (0,7 MP) resta interamente in linea; 1920×1080 e 3840×2160
/// usano il pool.
const default_parallel_px_threshold: usize = 1_000_000;
const parallel_band_rows: u32 = 32;
var test_parallel_px_threshold: usize = default_parallel_px_threshold;

inline fn parallelPxThreshold() usize {
    return if (builtin.is_test) test_parallel_px_threshold else default_parallel_px_threshold;
}

/// Numero massimo di linguette di cui teniamo i confini per l'hit-test. Fogli
/// oltre questo limite si disegnano ma non sono cliccabili (workbook enormi).
pub const max_tabs: usize = 64;

/// Barra delle linguette dei fogli (solo workbook): immagine RGBA pronta al blit
/// in fondo alla finestra + confini X di ogni linguetta per l'hit-test dei click.
/// Rigenerata da `rasterizeTabBar` a ogni cambio foglio/larghezza.
pub const TabBarState = struct {
    rgba: []align(4) u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    bounds: [max_tabs]u32 = @splat(0),
    count: usize = 0,
};

/// Alpha-blend src-over di un colore sul pixel RGBA in `buf[idx..]` (alpha
/// straight; il canale alpha resta il massimo tra esistente e copertura).
/// Condiviso da selezione/evidenziazione, etichette (render_worker.zig) e controlli video.
pub fn blendPixel(buf: []u8, idx: usize, r: u8, g: u8, b: u8, a: u8) void {
    if (a == 0) return;
    if (buf[idx + 3] == 0) {
        // Pixel trasparente (vetro): scrivi il colore puro con la sua alpha,
        // senza sporcarlo col RGB invisibile di fondo (key #080810).
        buf[idx + 0] = r;
        buf[idx + 1] = g;
        buf[idx + 2] = b;
        buf[idx + 3] = a;
        return;
    }
    const af: u32 = a;
    const inv: u32 = 255 - af;
    buf[idx + 0] = @intCast((@as(u32, r) * af + @as(u32, buf[idx + 0]) * inv) / 255);
    buf[idx + 1] = @intCast((@as(u32, g) * af + @as(u32, buf[idx + 1]) * inv) / 255);
    buf[idx + 2] = @intCast((@as(u32, b) * af + @as(u32, buf[idx + 2]) * inv) / 255);
    buf[idx + 3] = @max(buf[idx + 3], a);
}

/// Blitta la barra delle linguette (RGBA opaca) in fondo alla finestra, sopra il
/// contenuto, per i workbook multi-foglio. Ritagliata a W×tb.h.
pub fn blitTabBar(buf: []u8, W: u32, H: u32, tb: *const TabBarState) void {
    if (tb.count == 0 or tb.h == 0 or tb.h > H or tb.w == 0) return;
    const y0 = H - tb.h;
    const copy_w = @min(tb.w, W);
    var ty: u32 = 0;
    while (ty < tb.h) : (ty += 1) {
        const dst_row = (y0 + ty) * W * 4;
        const src_row = ty * tb.w * 4;
        @memcpy(buf[dst_row .. dst_row + copy_w * 4], tb.rgba[src_row .. src_row + copy_w * 4]);
        // Larghezza finestra > barra (transitorio in resize): riempi a nero il resto.
        if (copy_w < W) @memset(buf[dst_row + copy_w * 4 .. dst_row + W * 4], 0);
    }
}

/// Vero durante il debounce di un ridimensionamento (`layout_w != W`) per un
/// documento che non eccedeva la vecchia larghezza (`src_w <= layout_w`), cioè
/// testo, markdown o tabella stretta in attesa di re-layout. In questo transitorio
/// il testo resta fermo a sinistra (`x_dst = 0, x_src = 0`) e la scrollbar
/// orizzontale non compare. Le tabelle/contenuti davvero più larghi della finestra
/// (`src_w > layout_w`) restano fuori da questo caso e conservano lo scroll.
pub fn isResizePending(W: u32, src_w: u32, layout_w: u32) bool {
    return layout_w > 0 and layout_w != W and src_w <= layout_w;
}

/// Larghezza contenuto da passare alla scrollbar (`sc.setContent`): durante
/// l'attesa del re-layout per un documento che stava nella finestra segue `W`,
/// così stringendo di pochi pixel non compare la scrollbar orizzontale.
pub fn textScrollContentW(W: u32, src_w: u32, layout_w: u32) u32 {
    return if (isResizePending(W, src_w, layout_w)) W else src_w;
}

/// Geometria del blit del testo nella finestra: offset di scroll (clampato) e
/// centratura orizzontale. Condivisa da compose, selezione e hit-test per non
/// divergere. `layout_w` è la larghezza finestra per cui `src_w` è stato
/// impaginato (0 fuori dal percorso debounce); `center_min_w` è la soglia oltre
/// cui la colonna del documento è centrata (markdown: `max_text_width + 2*pad_x`,
/// 0 per testo/codice/tabelle). Durante il debounce (`layout_w != W`) una colonna
/// centrata segue il centro della finestra (incluso il passaggio da centrata a
/// non centrata), mentre testo/codice/tabelle restano a sinistra e senza
/// scrollbar orizzontale spuria.
pub const BlitGeom = struct { off_y: u32, x_dst: u32, x_src: u32, copy_w: u32 };
pub fn textBlitGeom(W: u32, H: u32, src_w: u32, src_h: u32, scroll_y: f32, scroll_x: f32, layout_w: u32, center_min_w: u32) BlitGeom {
    const max_scroll: u32 = if (src_h > H) src_h - H else 0;
    const pending = isResizePending(W, src_w, layout_w);
    const resizing = layout_w > 0 and layout_w != W;
    if (pending and center_min_w > 0) {
        const old_off: u32 = if (layout_w > center_min_w) (layout_w - center_min_w) / 2 else 0;
        const new_off: u32 = if (W > center_min_w) (W - center_min_w) / 2 else 0;
        const x_dst: u32 = if (new_off >= old_off) new_off - old_off else 0;
        const x_src: u32 = if (old_off > new_off) old_off - new_off else 0;
        return .{
            .off_y = @min(@as(u32, @intFromFloat(@max(scroll_y, 0))), max_scroll),
            .x_dst = x_dst,
            .x_src = x_src,
            .copy_w = @min(src_w -| x_src, W -| x_dst),
        };
    }
    const max_scroll_x: u32 = if (!pending and src_w > W) src_w - W else 0;
    return .{
        .off_y = @min(@as(u32, @intFromFloat(@max(scroll_y, 0))), max_scroll),
        // Più stretta della finestra → centrata (salvo resize in corso: resta a sinistra).
        // Più larga → si scorre in orizzontale (x_src = offset di scroll, partendo da sinistra).
        .x_dst = if (!resizing and src_w < W) (W - src_w) / 2 else 0,
        .x_src = if (max_scroll_x > 0) @min(@as(u32, @intFromFloat(@max(scroll_x, 0))), max_scroll_x) else 0,
        .copy_w = @min(src_w, W),
    };
}

/// Numero di codepoint (= colonne monospazio) in una riga UTF-8.
pub fn cpLen(s: []const u8) i32 {
    var n: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(@as(usize, seq), s.len - i);
        n += 1;
    }
    return n;
}

/// Evidenzia la selezione (stream: dalla colonna d'ancora, righe intere in
/// mezzo, fino all'estremo) con rettangoli translucidi sulla griglia monospazio.
pub fn drawTextSelection(buf: []u8, W: u32, H: u32, src_w: u32, src_h: u32, scroll_y: f32, scroll_x: f32, layout_w: u32, center_min_w: u32, m: text_render.Metrics, lines: []const []const u8, a_in: [2]i32, b_in: [2]i32, th: *const ui_theme.Theme) void {
    if (lines.len == 0 or m.advance <= 0 or m.line_h <= 0) return;
    const geom = textBlitGeom(W, H, src_w, src_h, scroll_y, scroll_x, layout_w, center_min_w);
    var a = a_in;
    var b = b_in;
    if (a[0] > b[0] or (a[0] == b[0] and a[1] > b[1])) {
        const t = a;
        a = b;
        b = t;
    }
    const nrows: i32 = @intCast(lines.len);
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const dx: i32 = @as(i32, @intCast(geom.x_dst)) - @as(i32, @intCast(geom.x_src));
    // Solo le righe che intersecano DAVVERO il viewport: fuori da qui i
    // rettangoli sarebbero clampati a zero, ma `cpLen` scandirebbe comunque la
    // riga — su un "seleziona tutto" di 12k righe è il costo dominante.
    const off_i: i32 = @intCast(geom.off_y);
    const first_vis: i32 = @divFloor(off_i - m.pad_y, m.line_h);
    const last_vis: i32 = @divFloor(off_i + Hi - m.pad_y, m.line_h);
    var row: i32 = @max(a[0], @max(first_vis, 0));
    const row_last: i32 = @min(b[0], @min(last_vis, nrows - 1));
    while (row <= row_last) : (row += 1) {
        const llen = cpLen(lines[@intCast(row)]);
        var c0: i32 = if (row == a[0]) a[1] else 0;
        var c1: i32 = if (row == b[0]) b[1] else llen;
        c0 = std.math.clamp(c0, 0, llen);
        c1 = std.math.clamp(c1, 0, llen);
        if (c1 <= c0) continue;
        const content_pad_x = m.pad_x + m.gutter_cols * m.advance;
        const x0 = content_pad_x + c0 * m.advance + dx;
        const x1 = content_pad_x + c1 * m.advance + dx;
        const y0 = m.pad_y + row * m.line_h - @as(i32, @intCast(geom.off_y));
        const xa: u32 = @intCast(std.math.clamp(x0, 0, Wi));
        const xb: u32 = @intCast(std.math.clamp(x1, 0, Wi));
        const ya: u32 = @intCast(std.math.clamp(y0, 0, Hi));
        const yb: u32 = @intCast(std.math.clamp(y0 + m.line_h, 0, Hi));
        var py = ya;
        while (py < yb) : (py += 1) {
            var px = xa;
            while (px < xb) : (px += 1) {
                blendPixel(buf, (py * W + px) * 4, th.sel_color[0], th.sel_color[1], th.sel_color[2], th.sel_alpha);
            }
        }
    }
}

/// Come `drawTextSelection`, ma per le tabelle ritenute (`TableLayout`): calcola
/// la lunghezza in codepoint solo sulle righe effettivamente visibili, senza
/// tenere in RAM la copia TAB-separata dell'intera tabella.
pub fn drawTableSelection(buf: []u8, W: u32, H: u32, src_w: u32, src_h: u32, scroll_y: f32, scroll_x: f32, layout_w: u32, m: text_render.Metrics, tl: *const table_render.TableLayout, a_in: [2]i32, b_in: [2]i32, th: *const ui_theme.Theme) void {
    const n_u = tl.rowCount();
    if (n_u == 0 or m.advance <= 0 or m.line_h <= 0) return;
    const geom = textBlitGeom(W, H, src_w, src_h, scroll_y, scroll_x, layout_w, 0);
    var a = a_in;
    var b = b_in;
    if (a[0] > b[0] or (a[0] == b[0] and a[1] > b[1])) {
        const t = a;
        a = b;
        b = t;
    }
    const nrows: i32 = @intCast(n_u);
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const dx: i32 = @as(i32, @intCast(geom.x_dst)) - @as(i32, @intCast(geom.x_src));
    const off_i: i32 = @intCast(geom.off_y);
    const first_vis: i32 = @divFloor(off_i - m.pad_y, m.line_h);
    const last_vis: i32 = @divFloor(off_i + Hi - m.pad_y, m.line_h);
    var row: i32 = @max(a[0], @max(first_vis, 0));
    const row_last: i32 = @min(b[0], @min(last_vis, nrows - 1));
    while (row <= row_last) : (row += 1) {
        const llen = tl.rowCpLen(@intCast(row));
        var c0: i32 = if (row == a[0]) a[1] else 0;
        var c1: i32 = if (row == b[0]) b[1] else llen;
        c0 = std.math.clamp(c0, 0, llen);
        c1 = std.math.clamp(c1, 0, llen);
        if (c1 <= c0) continue;
        const content_pad_x = m.pad_x + m.gutter_cols * m.advance;
        const x0 = content_pad_x + c0 * m.advance + dx;
        const x1 = content_pad_x + c1 * m.advance + dx;
        const y0 = m.pad_y + row * m.line_h - @as(i32, @intCast(geom.off_y));
        const xa: u32 = @intCast(std.math.clamp(x0, 0, Wi));
        const xb: u32 = @intCast(std.math.clamp(x1, 0, Wi));
        const ya: u32 = @intCast(std.math.clamp(y0, 0, Hi));
        const yb: u32 = @intCast(std.math.clamp(y0 + m.line_h, 0, Hi));
        var py = ya;
        while (py < yb) : (py += 1) {
            var px = xa;
            while (px < xb) : (px += 1) {
                blendPixel(buf, (py * W + px) * 4, th.sel_color[0], th.sel_color[1], th.sel_color[2], th.sel_alpha);
            }
        }
    }
}

/// Evidenzia a tutta larghezza la riga selezionata di una tabella-archivio.
/// Stessa geometria di `drawTextSelection`: la riga dati `sel_row` è la linea
/// `1 + sel_row` (la linea 0 è l'header). Non dipinge sotto la banda header
/// pinnata (`header_band`). Overlay economico: nessuna ri-rasterizzazione.
pub fn drawTableRowHighlight(buf: []u8, W: u32, H: u32, src_w: u32, src_h: u32, scroll_y: f32, scroll_x: f32, layout_w: u32, m: text_render.Metrics, sel_row: i32, header_band: u32, th: *const ui_theme.Theme) void {
    if (m.line_h <= 0 or sel_row < 0) return;
    const geom = textBlitGeom(W, H, src_w, src_h, scroll_y, scroll_x, layout_w, 0);
    const Hi: i32 = @intCast(H);
    const line_idx: i32 = 1 + sel_row; // riga 0 = header
    const y0 = m.pad_y + line_idx * m.line_h - @as(i32, @intCast(geom.off_y));
    const top: i32 = @max(y0, @as(i32, @intCast(header_band)));
    const ya: u32 = @intCast(std.math.clamp(top, 0, Hi));
    const yb: u32 = @intCast(std.math.clamp(y0 + m.line_h, 0, Hi));
    var py = ya;
    while (py < yb) : (py += 1) {
        var px: u32 = 0;
        while (px < W) : (px += 1) {
            blendPixel(buf, (py * W + px) * 4, th.row_hl_color[0], th.row_hl_color[1], th.row_hl_color[2], th.row_hl_alpha);
        }
    }
}

/// Dimensioni logiche di un'immagine `w × h` ruotata di `rotation` quarti di
/// giro orari: scambia larghezza e altezza per rotazioni dispari (90° e 270°).
pub fn rotatedDims(w: u32, h: u32, rotation: u2) [2]u32 {
    return if ((rotation & 1) == 1) .{ h, w } else .{ w, h };
}

/// Ruota un buffer RGBA di `quarter_turns` quarti di giro in senso orario e
/// ritorna un NUOVO buffer (dimensioni scambiate per 1 e 3 quarti). Lossless:
/// ogni pixel di destinazione legge esattamente un pixel sorgente. Conservata
/// come riferimento per i test d'identità della rotazione O(1) in `composeFrame`.
pub fn rotateRgba(gpa: std.mem.Allocator, src: []const u8, w: u32, h: u32, quarter_turns: u2) ![]align(4) u8 {
    const dst = try gpa.alignedAlloc(u8, .@"4", @as(usize, w) * h * 4);
    errdefer gpa.free(dst);
    if (quarter_turns == 0) {
        @memcpy(dst, src[0..dst.len]);
        return dst;
    }
    const dw: u32 = if (quarter_turns == 2) w else h;
    const dh: u32 = if (quarter_turns == 2) h else w;
    const src_px: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, src[0 .. @as(usize, w) * h * 4]));
    const dst_px: []u32 = @alignCast(std.mem.bytesAsSlice(u32, dst));
    var dy: u32 = 0;
    while (dy < dh) : (dy += 1) {
        const drow = dst_px[@as(usize, dy) * dw ..][0..dw];
        var dx: u32 = 0;
        while (dx < dw) : (dx += 1) {
            // Mappa (dx,dy) della destinazione ruotata sul pixel sorgente.
            const sx: u32, const sy: u32 = switch (quarter_turns) {
                1 => .{ dy, h - 1 - dx }, // 90° orario
                2 => .{ w - 1 - dx, h - 1 - dy }, // 180°
                3 => .{ w - 1 - dy, dx }, // 270° orario (= 90° antiorario)
                0 => unreachable,
            };
            drow[dx] = src_px[@as(usize, sy) * w + sx];
        }
    }
    return dst;
}

/// Sfondo di presentazione delle immagini con trasparenza (`has_alpha`), ciclato
/// col tasto `v` e mantenuto fra un'immagine e l'altra nella sessione.
/// - `checker`: scacchiera neutra (predefinita), fissa rispetto alla finestra
///   con quadretti costanti durante zoom, pan e rotazione;
/// - `glass`: vetro della finestra (alpha non premoltiplicata come il testo su vetro);
/// - `light`: bianco pieno;
/// - `dark`: scuro neutro.
pub const AlphaBg = enum {
    checker,
    glass,
    light,
    dark,

    pub fn next(self: AlphaBg) AlphaBg {
        return switch (self) {
            .checker => .glass,
            .glass => .light,
            .light => .dark,
            .dark => .checker,
        };
    }
};

/// Catena mip dell'immagine statica: livello 0 = il buffer sorgente (NON
/// posseduto), i successivi sono riduzioni box-filter 2× possedute. `composeFrame`
/// campiona bilineare dal livello più vicino alla scala di presentazione, così le
/// foto ridotte nella finestra non mostrano aliasing/shimmer (nearest solo oltre
/// 4× di ingrandimento, dove i pixel sono l'informazione). Ricostruita pigramente
/// quando il buffer sorgente cambia (`ensure`); ~1/3 della memoria dell'immagine.
/// Quando `has_alpha` è vero i livelli sono ridotti pesando i colori per l'alpha
/// (`downsample2xAlpha`) così ai bordi opaco/trasparente non compaiono aloni.
pub const MipChain = struct {
    pub const max_levels = 8;
    levels: [max_levels][]const u8 = @splat(&[_]u8{}),
    ws: [max_levels]u32 = @splat(0),
    hs: [max_levels]u32 = @splat(0),
    n: u8 = 0,
    src_ptr: ?[*]const u8 = null,
    src_serial: u32 = 0,
    src_has_alpha: bool = false,

    /// (Ri)costruisce la catena se `src` è cambiato. `serial` identifica il
    /// contenuto (cresce a ogni immagine nuova): puntatore e dimensioni da soli
    /// non distinguono due foto della stessa fotocamera allocate, una dopo
    /// l'altra, allo stesso indirizzo — si vedrebbero i mip della precedente.
    pub fn ensure(self: *MipChain, gpa: std.mem.Allocator, src: []const u8, w: u32, h: u32, serial: u32, has_alpha: bool) void {
        if (self.src_ptr) |p| {
            if (p == src.ptr and self.ws[0] == w and self.hs[0] == h and self.src_serial == serial and self.src_has_alpha == has_alpha) return;
        }
        self.release(gpa);
        self.src_serial = serial;
        self.src_has_alpha = has_alpha;
        if (w == 0 or h == 0 or src.len < @as(usize, w) * h * 4) return;
        self.levels[0] = src;
        self.ws[0] = w;
        self.hs[0] = h;
        self.n = 1;
        self.src_ptr = src.ptr;
        while (self.n < max_levels) {
            const pw = self.ws[self.n - 1];
            const ph = self.hs[self.n - 1];
            // Sotto i 512 px un ulteriore livello non serve a nessuna finestra reale.
            if (pw < 512 and ph < 512) break;
            const nw = pw / 2;
            const nh = ph / 2;
            if (nw == 0 or nh == 0) break;
            const buf = gpa.alloc(u8, @as(usize, nw) * nh * 4) catch break;
            if (has_alpha)
                downsample2xAlpha(self.levels[self.n - 1], pw, buf, nw, nh)
            else
                downsample2x(self.levels[self.n - 1], pw, buf, nw, nh);
            self.levels[self.n] = buf;
            self.ws[self.n] = nw;
            self.hs[self.n] = nh;
            self.n += 1;
        }
    }

    /// Libera i livelli posseduti (≥ 1); il livello 0 appartiene al chiamante.
    pub fn release(self: *MipChain, gpa: std.mem.Allocator) void {
        var i: usize = 1;
        while (i < self.n) : (i += 1) gpa.free(self.levels[i]);
        self.n = 0;
        self.src_ptr = null;
    }

    pub fn deinit(self: *MipChain, gpa: std.mem.Allocator) void {
        self.release(gpa);
    }
};

/// Riduzione 2× a media di blocchi 2×2 (box filter), RGBA8 con SIMD a 4 canali
/// per immagini opache. Sopra `parallelPxThreshold()` divide per fasce di righe
/// sullo scheduler (ereditando la priorità del thread chiamante).
fn downsample2x(src: []const u8, sw: u32, dst: []u8, dw: u32, dh: u32) void {
    const out_px = @as(usize, dw) * dh;
    if (out_px >= parallelPxThreshold() and dh > parallel_band_rows and scheduler.get() != null) {
        const Ctx = struct {
            src: []const u8,
            sw: u32,
            dst: []u8,
            dw: u32,
            dh: u32,

            fn run(raw: ?*anyopaque, band: usize) callconv(.c) void {
                const c: *const @This() = @ptrCast(@alignCast(raw.?));
                const y0 = @as(u32, @intCast(band)) * parallel_band_rows;
                const y1 = @min(y0 + parallel_band_rows, c.dh);
                downsample2xRows(c.src, c.sw, c.dst, c.dw, y0, y1);
            }
        };
        var ctx = Ctx{ .src = src, .sw = sw, .dst = dst, .dw = dw, .dh = dh };
        const n_bands = (dh + parallel_band_rows - 1) / parallel_band_rows;
        scheduler.parallelForGlobal(n_bands, &ctx, Ctx.run);
        return;
    }
    downsample2xRows(src, sw, dst, dw, 0, dh);
}

fn downsample2xRows(src: []const u8, sw: u32, dst: []u8, dw: u32, y_begin: u32, y_end: u32) void {
    @setRuntimeSafety(false);
    const V4 = @Vector(4, u16);
    const two: V4 = @splat(2);
    const stride: usize = @as(usize, sw) * 4;
    var y = y_begin;
    while (y < y_end) : (y += 1) {
        const r0 = @as(usize, y) * 2 * stride;
        const r1 = r0 + stride;
        const doff = @as(usize, y) * dw * 4;
        var x: u32 = 0;
        while (x < dw) : (x += 1) {
            const c0 = r0 + @as(usize, x) * 8;
            const c1 = r1 + @as(usize, x) * 8;
            const p00: V4 = src[c0..][0..4].*;
            const p01: V4 = src[c0 + 4 ..][0..4].*;
            const p10: V4 = src[c1..][0..4].*;
            const p11: V4 = src[c1 + 4 ..][0..4].*;
            const avg: @Vector(4, u8) = @intCast((p00 + p01 + p10 + p11 + two) >> @as(V4, @splat(2)));
            dst[doff + @as(usize, x) * 4 ..][0..4].* = avg;
        }
    }
}

/// Riduzione 2× a blocchi 2×2 pesata per l'alpha: evita aloni scuri o chiari
/// sui bordi tra pixel opachi e pixel trasparenti. Scorciatoie bit-identiche
/// quando i 4 pixel del blocco sono tutti opachi (shift) o tutti trasparenti.
fn downsample2xAlpha(src: []const u8, sw: u32, dst: []u8, dw: u32, dh: u32) void {
    const out_px = @as(usize, dw) * dh;
    if (out_px >= parallelPxThreshold() and dh > parallel_band_rows and scheduler.get() != null) {
        const Ctx = struct {
            src: []const u8,
            sw: u32,
            dst: []u8,
            dw: u32,
            dh: u32,

            fn run(raw: ?*anyopaque, band: usize) callconv(.c) void {
                const c: *const @This() = @ptrCast(@alignCast(raw.?));
                const y0 = @as(u32, @intCast(band)) * parallel_band_rows;
                const y1 = @min(y0 + parallel_band_rows, c.dh);
                downsample2xAlphaRows(c.src, c.sw, c.dst, c.dw, y0, y1);
            }
        };
        var ctx = Ctx{ .src = src, .sw = sw, .dst = dst, .dw = dw, .dh = dh };
        const n_bands = (dh + parallel_band_rows - 1) / parallel_band_rows;
        scheduler.parallelForGlobal(n_bands, &ctx, Ctx.run);
        return;
    }
    downsample2xAlphaRows(src, sw, dst, dw, 0, dh);
}

fn downsample2xAlphaRows(src: []const u8, sw: u32, dst: []u8, dw: u32, y_begin: u32, y_end: u32) void {
    @setRuntimeSafety(false);
    const V4 = @Vector(4, u16);
    const two: V4 = @splat(2);
    const stride: usize = @as(usize, sw) * 4;
    var y = y_begin;
    while (y < y_end) : (y += 1) {
        const r0 = @as(usize, y) * 2 * stride;
        const r1 = r0 + stride;
        const doff = @as(usize, y) * dw * 4;
        var x: u32 = 0;
        while (x < dw) : (x += 1) {
            const c0 = r0 + @as(usize, x) * 8;
            const c1 = r1 + @as(usize, x) * 8;
            const p00 = src[c0..][0..4];
            const p01 = src[c0 + 4 ..][0..4];
            const p10 = src[c1..][0..4];
            const p11 = src[c1 + 4 ..][0..4];
            const d = dst[doff + @as(usize, x) * 4 ..][0..4];
            if ((p00[3] & p01[3] & p10[3] & p11[3]) == 255) {
                const v00: V4 = p00.*;
                const v01: V4 = p01.*;
                const v10: V4 = p10.*;
                const v11: V4 = p11.*;
                const avg: @Vector(4, u8) = @intCast((v00 + v01 + v10 + v11 + two) >> @as(V4, @splat(2)));
                d.* = avg;
                continue;
            }
            if ((p00[3] | p01[3] | p10[3] | p11[3]) == 0) {
                d.* = .{ 0, 0, 0, 0 };
                continue;
            }
            const a00: u32 = p00[3];
            const a01: u32 = p01[3];
            const a10: u32 = p10[3];
            const a11: u32 = p11[3];
            const a_sum = a00 + a01 + a10 + a11;
            const half = a_sum / 2;
            inline for (0..3) |k| {
                const num = @as(u32, p00[k]) * a00 + @as(u32, p01[k]) * a01 + @as(u32, p10[k]) * a10 + @as(u32, p11[k]) * a11;
                d[k] = @intCast((num + half) / a_sum);
            }
            d[3] = @intCast((a_sum + 2) >> 2);
        }
    }
}

/// Dimensione del quadretto della scacchiera neutra in pixel di finestra (costante
/// con zoom, pan e rotazione).
pub const checker_tile_px: u32 = 12;
const checker_light: u32 = 204;
const checker_dark: u32 = 153;
// Sfondi espliciti per immagini con trasparenza (tasto `v`: scacchiera, vetro,
// bianco, scuro): dipendono dalla scelta sulla foto, non dal tema UI (#86).
const bg_dark_rgb = [3]u32{ 24, 24, 28 };

/// Compone un pixel straight RGBA `(r, g, b, a)` sullo sfondo `alpha_bg` alle
/// coordinate finestra `(dx, dy)`. In modalità `.glass` conserva lo straight
/// alpha (convenzione di `paintDocViewport` / `chrome.stageFrame`).
inline fn compositeAlphaPixel(comptime alpha_bg: AlphaBg, dst: *[4]u8, r: u8, g: u8, b: u8, a: u8, dx: u32, dy: u32) void {
    if (alpha_bg == .glass) {
        if (a == 0) {
            dst.* = .{ 0, 0, 0, 0 };
        } else {
            dst.* = .{ r, g, b, a };
        }
        return;
    }
    if (a == 255) {
        dst.* = .{ r, g, b, 255 };
        return;
    }
    const bg: [3]u32 = switch (alpha_bg) {
        .checker => blk: {
            const tile = ((dx / checker_tile_px) ^ (dy / checker_tile_px)) & 1;
            const c = if (tile == 0) checker_light else checker_dark;
            break :blk .{ c, c, c };
        },
        .light => .{ 255, 255, 255 },
        .dark => bg_dark_rgb,
        .glass => unreachable,
    };
    if (a == 0) {
        dst.* = .{ @intCast(bg[0]), @intCast(bg[1]), @intCast(bg[2]), 255 };
        return;
    }
    const af: u32 = a;
    const inv: u32 = 255 - af;
    dst[0] = @intCast((@as(u32, r) * af + bg[0] * inv + 127) / 255);
    dst[1] = @intCast((@as(u32, g) * af + bg[1] * inv + 127) / 255);
    dst[2] = @intCast((@as(u32, b) * af + bg[2] * inv + 127) / 255);
    dst[3] = 255;
}

/// Bilineare pesato per l'alpha sui 4 texel `(a, b, c, d)` con pesi frazionari
/// `(wu, wv)` in `0..255`: evita aloni sui bordi tra colore opaco e trasparente.
/// Scorciatoie bit-identiche per i due casi dominanti nelle immagini reali:
/// - tutti e 4 i texel opachi (`& == 255`) → bilineare normale con arrotondamento
///   `(+ 32768) >> 16`, senza pesi né divisioni;
/// - tutti e 4 trasparenti (`| == 0`) → `{0, 0, 0, 0}` immediato;
/// - caso misto → aritmetica in `u32` (max `255.5 × 65536 × 255 < 2^32`,
///   bit-identica a `u64` con divisioni a 32 bit).
inline fn sampleBilinearAlpha(a: *const [4]u8, b: *const [4]u8, c: *const [4]u8, d: *const [4]u8, wu: u32, wv: u32) [4]u8 {
    if ((a[3] & b[3] & c[3] & d[3]) == 255) {
        const iw = 256 - wu;
        const ih = 256 - wv;
        var out: [4]u8 = undefined;
        inline for (0..3) |k| {
            const top = @as(u32, a[k]) * iw + @as(u32, b[k]) * wu;
            const bot = @as(u32, c[k]) * iw + @as(u32, d[k]) * wu;
            out[k] = @intCast((top * ih + bot * wv + 32768) >> 16);
        }
        out[3] = 255;
        return out;
    }
    if ((a[3] | b[3] | c[3] | d[3]) == 0) return .{ 0, 0, 0, 0 };

    const iw = 256 - wu;
    const ih = 256 - wv;
    const wa0: u32 = (iw * ih) * a[3];
    const wa1: u32 = (wu * ih) * b[3];
    const wa2: u32 = (iw * wv) * c[3];
    const wa3: u32 = (wu * wv) * d[3];
    const sum_wa: u32 = wa0 + wa1 + wa2 + wa3;
    if (sum_wa == 0) return .{ 0, 0, 0, 0 };
    const half: u32 = sum_wa >> 1;
    const out_a: u8 = @intCast((sum_wa + 32768) >> 16);
    var out: [4]u8 = undefined;
    inline for (0..3) |k| {
        const num: u32 = @as(u32, a[k]) * wa0 + @as(u32, b[k]) * wa1 + @as(u32, c[k]) * wa2 + @as(u32, d[k]) * wa3;
        out[k] = @intCast((num + half) / sum_wa);
    }
    out[3] = out_a;
    return out;
}

/// Percorso di composizione per immagini con trasparenza (`has_alpha = true`):
/// bilineare pesato per alpha o nearest, poi composizione sullo sfondo scelto
/// (`alpha_bg`) con scacchiera fissa in coordinate finestra. Separato dal loop
/// opaco così quest'ultimo non paga alcun costo aggiuntivo.
fn composeAlphaFrame(
    composited_rgba: []align(4) u8,
    W: u32,
    start_x: u32,
    end_x: u32,
    start_y: u32,
    end_y: u32,
    fit_x: i32,
    fit_y: i32,
    src: []const u8,
    sw: u32,
    sh: u32,
    rw: u32,
    rh: u32,
    rotation: u2,
    inv_w: u64,
    inv_h: u64,
    bilinear: bool,
    alpha_bg: AlphaBg,
) void {
    const draw_px = @as(usize, end_x - start_x) * (end_y - start_y);
    const total_rows = end_y - start_y;
    if (draw_px >= parallelPxThreshold() and total_rows > parallel_band_rows and scheduler.get() != null) {
        const Ctx = struct {
            composited_rgba: []align(4) u8,
            W: u32,
            start_x: u32,
            end_x: u32,
            start_y: u32,
            end_y: u32,
            fit_x: i32,
            fit_y: i32,
            src: []const u8,
            sw: u32,
            sh: u32,
            rw: u32,
            rh: u32,
            rotation: u2,
            inv_w: u64,
            inv_h: u64,
            bilinear: bool,
            alpha_bg: AlphaBg,

            fn run(raw: ?*anyopaque, band: usize) callconv(.c) void {
                const c: *const @This() = @ptrCast(@alignCast(raw.?));
                const y0 = c.start_y + @as(u32, @intCast(band)) * parallel_band_rows;
                const y1 = @min(y0 + parallel_band_rows, c.end_y);
                switch (c.alpha_bg) {
                    inline else => |bg| composeAlphaFrameBg(bg, c.composited_rgba, c.W, c.start_x, c.end_x, y0, y1, c.fit_x, c.fit_y, c.src, c.sw, c.sh, c.rw, c.rh, c.rotation, c.inv_w, c.inv_h, c.bilinear),
                }
            }
        };
        var ctx = Ctx{
            .composited_rgba = composited_rgba,
            .W = W,
            .start_x = start_x,
            .end_x = end_x,
            .start_y = start_y,
            .end_y = end_y,
            .fit_x = fit_x,
            .fit_y = fit_y,
            .src = src,
            .sw = sw,
            .sh = sh,
            .rw = rw,
            .rh = rh,
            .rotation = rotation,
            .inv_w = inv_w,
            .inv_h = inv_h,
            .bilinear = bilinear,
            .alpha_bg = alpha_bg,
        };
        const n_bands = (total_rows + parallel_band_rows - 1) / parallel_band_rows;
        scheduler.parallelForGlobal(n_bands, &ctx, Ctx.run);
        return;
    }
    switch (alpha_bg) {
        inline else => |bg| composeAlphaFrameBg(bg, composited_rgba, W, start_x, end_x, start_y, end_y, fit_x, fit_y, src, sw, sh, rw, rh, rotation, inv_w, inv_h, bilinear),
    }
}

fn composeAlphaFrameBg(
    comptime alpha_bg: AlphaBg,
    composited_rgba: []align(4) u8,
    W: u32,
    start_x: u32,
    end_x: u32,
    start_y: u32,
    end_y: u32,
    fit_x: i32,
    fit_y: i32,
    src: []const u8,
    sw: u32,
    sh: u32,
    rw: u32,
    rh: u32,
    rotation: u2,
    inv_w: u64,
    inv_h: u64,
    bilinear: bool,
) void {
    @setRuntimeSafety(false);
    const row_px = end_x - start_x;
    const start_rx = @as(u64, @intCast(@as(i32, @intCast(start_x)) - fit_x));
    const sw_us: usize = sw;

    if (bilinear) {
        const half: i64 = 1 << 31;
        const step: i64 = @intCast(inv_w);
        const start_u_fp: i64 = @as(i64, @intCast((start_rx * 2 + 1) * inv_w / 2)) - half;
        var py = start_y;
        while (py < end_y) : (py += 1) {
            const idx_row = py * W * 4;
            if (start_x > 0) @memset(composited_rgba[idx_row .. idx_row + start_x * 4], 0);
            if (end_x < W) @memset(composited_rgba[idx_row + end_x * 4 .. idx_row + W * 4], 0);

            const ry = @as(u64, @intCast(@as(i32, @intCast(py)) - fit_y));
            var v_fp: i64 = @as(i64, @intCast((ry * 2 + 1) * inv_h / 2)) - half;
            if (v_fp < 0) v_fp = 0;
            const lv0: u32 = @min(@as(u32, @intCast(v_fp >> 32)), rh - 1);
            const lv1: u32 = @min(lv0 + 1, rh - 1);
            const wv: u32 = @intCast((v_fp >> 24) & 0xFF);
            const dst_bytes = composited_rgba[idx_row + start_x * 4 ..][0 .. row_px * 4];
            var u_fp: i64 = start_u_fp;

            switch (rotation) {
                0 => {
                    const row0 = src[@as(usize, lv0) * sw_us * 4 ..];
                    const row1 = src[@as(usize, lv1) * sw_us * 4 ..];
                    var i: usize = 0;
                    while (i < row_px) : (i += 1) {
                        const uc: i64 = if (u_fp < 0) 0 else u_fp;
                        const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                        const lu1: u32 = @min(lu0 + 1, rw - 1);
                        const wu: u32 = @intCast((uc >> 24) & 0xFF);
                        const px = sampleBilinearAlpha(
                            row0[@as(usize, lu0) * 4 ..][0..4],
                            row0[@as(usize, lu1) * 4 ..][0..4],
                            row1[@as(usize, lu0) * 4 ..][0..4],
                            row1[@as(usize, lu1) * 4 ..][0..4],
                            wu,
                            wv,
                        );
                        compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], px[0], px[1], px[2], px[3], start_x + @as(u32, @intCast(i)), py);
                        u_fp += step;
                    }
                },
                1 => {
                    const sx0: usize = lv0;
                    const sx1: usize = lv1;
                    var i: usize = 0;
                    while (i < row_px) : (i += 1) {
                        const uc: i64 = if (u_fp < 0) 0 else u_fp;
                        const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                        const lu1: u32 = @min(lu0 + 1, rw - 1);
                        const wu: u32 = @intCast((uc >> 24) & 0xFF);
                        const sy0: usize = sh - 1 - lu0;
                        const sy1: usize = sh - 1 - lu1;
                        const px = sampleBilinearAlpha(
                            src[(sy0 * sw_us + sx0) * 4 ..][0..4],
                            src[(sy1 * sw_us + sx0) * 4 ..][0..4],
                            src[(sy0 * sw_us + sx1) * 4 ..][0..4],
                            src[(sy1 * sw_us + sx1) * 4 ..][0..4],
                            wu,
                            wv,
                        );
                        compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], px[0], px[1], px[2], px[3], start_x + @as(u32, @intCast(i)), py);
                        u_fp += step;
                    }
                },
                2 => {
                    const row0 = src[@as(usize, sh - 1 - lv0) * sw_us * 4 ..];
                    const row1 = src[@as(usize, sh - 1 - lv1) * sw_us * 4 ..];
                    var i: usize = 0;
                    while (i < row_px) : (i += 1) {
                        const uc: i64 = if (u_fp < 0) 0 else u_fp;
                        const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                        const lu1: u32 = @min(lu0 + 1, rw - 1);
                        const wu: u32 = @intCast((uc >> 24) & 0xFF);
                        const sx0: usize = sw - 1 - lu0;
                        const sx1: usize = sw - 1 - lu1;
                        const px = sampleBilinearAlpha(
                            row0[sx0 * 4 ..][0..4],
                            row0[sx1 * 4 ..][0..4],
                            row1[sx0 * 4 ..][0..4],
                            row1[sx1 * 4 ..][0..4],
                            wu,
                            wv,
                        );
                        compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], px[0], px[1], px[2], px[3], start_x + @as(u32, @intCast(i)), py);
                        u_fp += step;
                    }
                },
                3 => {
                    const sx0: usize = sw - 1 - lv0;
                    const sx1: usize = sw - 1 - lv1;
                    var i: usize = 0;
                    while (i < row_px) : (i += 1) {
                        const uc: i64 = if (u_fp < 0) 0 else u_fp;
                        const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                        const lu1: u32 = @min(lu0 + 1, rw - 1);
                        const wu: u32 = @intCast((uc >> 24) & 0xFF);
                        const sy0: usize = lu0;
                        const sy1: usize = lu1;
                        const px = sampleBilinearAlpha(
                            src[(sy0 * sw_us + sx0) * 4 ..][0..4],
                            src[(sy1 * sw_us + sx0) * 4 ..][0..4],
                            src[(sy0 * sw_us + sx1) * 4 ..][0..4],
                            src[(sy1 * sw_us + sx1) * 4 ..][0..4],
                            wu,
                            wv,
                        );
                        compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], px[0], px[1], px[2], px[3], start_x + @as(u32, @intCast(i)), py);
                        u_fp += step;
                    }
                },
            }
        }
        return;
    }

    // Nearest: con `.checker` non si copia la riga precedente perché la scacchiera
    // cambia in base a `py` della finestra.
    var py = start_y;
    while (py < end_y) : (py += 1) {
        const idx_row = py * W * 4;
        if (start_x > 0) @memset(composited_rgba[idx_row .. idx_row + start_x * 4], 0);
        if (end_x < W) @memset(composited_rgba[idx_row + end_x * 4 .. idx_row + W * 4], 0);

        const ry = @as(u64, @intCast(@as(i32, @intCast(py)) - fit_y));
        const v = @min(@as(u32, @intCast((ry * inv_h) >> 32)), rh - 1);
        const dst_bytes = composited_rgba[idx_row + start_x * 4 ..][0 .. row_px * 4];
        var rx_fp = start_rx * inv_w;

        switch (rotation) {
            0 => {
                const s_row_offset: usize = @as(usize, v) * sw_us;
                if (inv_w == (@as(u64, 1) << 32)) {
                    const sx0 = @min(@as(u32, @intCast(rx_fp >> 32)), sw - 1);
                    if (sx0 + row_px <= sw) {
                        const s_row = src[(s_row_offset + sx0) * 4 ..];
                        var i: usize = 0;
                        while (i < row_px) : (i += 1) {
                            const p = s_row[i * 4 ..][0..4];
                            compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], p[0], p[1], p[2], p[3], start_x + @as(u32, @intCast(i)), py);
                        }
                        continue;
                    }
                }
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const sx = @min(@as(u32, @intCast(rx_fp >> 32)), sw - 1);
                    rx_fp += inv_w;
                    const p = src[(s_row_offset + sx) * 4 ..][0..4];
                    compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], p[0], p[1], p[2], p[3], start_x + @as(u32, @intCast(i)), py);
                }
            },
            1 => {
                const sx: usize = v;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sy: usize = sh - 1 - u;
                    const p = src[(sy * sw_us + sx) * 4 ..][0..4];
                    compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], p[0], p[1], p[2], p[3], start_x + @as(u32, @intCast(i)), py);
                }
            },
            2 => {
                const s_row_offset: usize = @as(usize, sh - 1 - v) * sw_us;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sx: usize = sw - 1 - u;
                    const p = src[(s_row_offset + sx) * 4 ..][0..4];
                    compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], p[0], p[1], p[2], p[3], start_x + @as(u32, @intCast(i)), py);
                }
            },
            3 => {
                const sx: usize = sw - 1 - v;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sy: usize = u;
                    const p = src[(sy * sw_us + sx) * 4 ..][0..4];
                    compositeAlphaPixel(alpha_bg, dst_bytes[i * 4 ..][0..4], p[0], p[1], p[2], p[3], start_x + @as(u32, @intCast(i)), py);
                }
            },
        }
    }
}

/// Selezione del livello mip e del filtro (`bilinear` vs `nearest`) condivisa tra
/// il compositore CPU (`composeFrame`) e il percorso GPU 2D (`image_gpu.zig`).
/// Sceglie il livello più piccolo la cui taglia ruotata sia ancora ≥ della taglia
/// di presentazione (bilineare tra 0,5× e 1×); `nearest` a 1:1 esatto e da 4× in su.
pub const MipChoice = struct {
    level: usize,
    w: u32,
    h: u32,
    rw: u32,
    rh: u32,
    inv_w: u64,
    inv_h: u64,
    bilinear: bool,
};

pub fn chooseMipAndFilter(ws: []const u32, hs: []const u32, rotation: u2, fit_w_zoomed: u32, fit_h_zoomed: u32) MipChoice {
    std.debug.assert(ws.len > 0 and ws.len == hs.len and fit_w_zoomed > 0 and fit_h_zoomed > 0);
    var li: usize = 0;
    while (li + 1 < ws.len) : (li += 1) {
        const nl = rotatedDims(ws[li + 1], hs[li + 1], rotation);
        if (nl[0] < fit_w_zoomed or nl[1] < fit_h_zoomed) break;
    }
    const sw = ws[li];
    const sh = hs[li];
    const rdims = rotatedDims(sw, sh, rotation);
    const rw = rdims[0];
    const rh = rdims[1];
    const inv_w = (@as(u64, rw) << 32) / fit_w_zoomed;
    const inv_h = (@as(u64, rh) << 32) / fit_h_zoomed;
    const exact = inv_w == (@as(u64, 1) << 32) and inv_h == (@as(u64, 1) << 32);
    const scale = @as(f32, @floatFromInt(fit_w_zoomed)) / @as(f32, @floatFromInt(rw));
    return .{
        .level = li,
        .w = sw,
        .h = sh,
        .rw = rw,
        .rh = rh,
        .inv_w = inv_w,
        .inv_h = inv_h,
        .bilinear = !exact and scale < 4.0,
    };
}

/// Compositing di un'immagine (o frame mesh/video) in aspect-fit a tutto schermo con
/// rotazione O(1) (`rotation`: quarti di giro orari), zoom e pan. Copre SEMPRE
/// l'intero buffer W×H (margini azzerati riga per riga): il chiamante non deve
/// pulirlo prima. `src_rgba` e `mips` restano nell'orientamento nativo (`src_w × src_h`):
/// con `mips` campiona bilineare dal livello mip più vicino alla scala (con dimensioni
/// ruotate); senza, bilineare sul sorgente; nearest a scala 1:1 esatta e oltre 4×.
/// Se `has_alpha` è falso usa il percorso opaco senza alcun costo aggiuntivo;
/// altrimenti applica campionamento pesato per alpha e composizione su `alpha_bg`.
pub fn composeFrame(
    composited_rgba: []align(4) u8,
    W: u32,
    H: u32,
    src_rgba: []const u8,
    src_w: u32,
    src_h: u32,
    rotation: u2,
    zoom: f32,
    pan_x: f32,
    pan_y: f32,
    mips: ?*const MipChain,
    has_alpha: bool,
    alpha_bg: AlphaBg,
) void {
    // Sorgente vuota (es. video non apribile → dims 0): riempi lo sfondo e
    // basta — l'aspect 0/0 darebbe NaN e il panic di @intFromFloat qui sotto.
    if (src_w == 0 or src_h == 0) {
        @memset(composited_rgba[0 .. @as(usize, H) * W * 4], 0);
        return;
    }

    const log = rotatedDims(src_w, src_h, rotation);
    // Adattata a tutto il viewport (aspect-fit), poi zoomata: lo stesso calcolo di
    // pan, zoom al 100% e video (aspect_fit), così al 100% è esattamente 1:1.
    const zs = aspect_fit.pixels(aspect_fit.sizePx(log[0], log[1], W, H) orelse return, zoom);
    const fit_w_zoomed = zs[0];
    const fit_h_zoomed = zs[1];

    const fit_x = @divFloor(@as(i32, @intCast(W)) - @as(i32, @intCast(fit_w_zoomed)), 2) + @as(i32, @intFromFloat(pan_x));
    const fit_y = @divFloor(@as(i32, @intCast(H)) - @as(i32, @intCast(fit_h_zoomed)), 2) + @as(i32, @intFromFloat(pan_y));

    // Inizio e fine clampati a [0, W/H]: con un pan che porta l'immagine del
    // tutto fuori dal viewport (il pan è normalmente clampato a monte, ma qui
    // non ci si fida) il frame resta un rettangolo vuoto, mai un OOB.
    const start_x: u32 = @intCast(std.math.clamp(fit_x, 0, @as(i32, @intCast(W))));
    const end_x: u32 = @intCast(std.math.clamp(fit_x + @as(i32, @intCast(fit_w_zoomed)), 0, @as(i32, @intCast(W))));
    const start_y: u32 = @intCast(std.math.clamp(fit_y, 0, @as(i32, @intCast(H))));
    const end_y: u32 = @intCast(std.math.clamp(fit_y + @as(i32, @intCast(fit_h_zoomed)), 0, @as(i32, @intCast(H))));

    // Clear top rows
    if (start_y > 0) {
        @memset(composited_rgba[0 .. start_y * W * 4], 0);
    }

    // Clear bottom rows
    if (end_y < H) {
        @memset(composited_rgba[end_y * W * 4 .. H * W * 4], 0);
    }

    if (start_x >= end_x or start_y >= end_y) {
        var py = start_y;
        while (py < end_y) : (py += 1) {
            @memset(composited_rgba[py * W * 4 .. (py + 1) * W * 4], 0);
        }
        return;
    }

    // Livello mip e filtro condivisi con il percorso GPU 2D (`chooseMipAndFilter`).
    const has_mips = if (mips) |mc| mc.n > 0 and mc.src_ptr == src_rgba.ptr else false;
    const choice = if (has_mips)
        chooseMipAndFilter(mips.?.ws[0..mips.?.n], mips.?.hs[0..mips.?.n], rotation, fit_w_zoomed, fit_h_zoomed)
    else
        chooseMipAndFilter(&.{src_w}, &.{src_h}, rotation, fit_w_zoomed, fit_h_zoomed);
    const src = if (has_mips) mips.?.levels[choice.level] else src_rgba;
    const sw = choice.w;
    const sh = choice.h;
    const rw = choice.rw;
    const rh = choice.rh;
    const inv_w = choice.inv_w;
    const inv_h = choice.inv_h;
    const bilinear = choice.bilinear;

    if (has_alpha) {
        composeAlphaFrame(composited_rgba, W, start_x, end_x, start_y, end_y, fit_x, fit_y, src, sw, sh, rw, rh, rotation, inv_w, inv_h, bilinear, alpha_bg);
        return;
    }

    // Loop caldo per-pixel (ricampionamento del frame ogni present): gli indici sono
    // già clampati (`@min` con rw-1/rh-1), quindi disattiviamo i controlli di
    // sicurezza runtime così anche la build ReleaseSafe scala alla velocità di
    // ReleaseFast — determinante per reggere i 30/60 fps del video senza scatti.
    @setRuntimeSafety(false);

    const row_px = end_x - start_x;
    const start_rx = @as(u64, @intCast(@as(i32, @intCast(start_x)) - fit_x));

    if (bilinear) {
        const draw_px = @as(usize, row_px) * (end_y - start_y);
        const total_rows = end_y - start_y;
        if (draw_px >= parallelPxThreshold() and total_rows > parallel_band_rows and scheduler.get() != null) {
            const Ctx = struct {
                composited_rgba: []align(4) u8,
                W: u32,
                start_x: u32,
                end_x: u32,
                start_y: u32,
                end_y: u32,
                fit_x: i32,
                fit_y: i32,
                src: []const u8,
                sw: u32,
                sh: u32,
                rw: u32,
                rh: u32,
                rotation: u2,
                inv_w: u64,
                inv_h: u64,

                fn run(raw: ?*anyopaque, band: usize) callconv(.c) void {
                    const c: *const @This() = @ptrCast(@alignCast(raw.?));
                    const y0 = c.start_y + @as(u32, @intCast(band)) * parallel_band_rows;
                    const y1 = @min(y0 + parallel_band_rows, c.end_y);
                    composeBilinearOpaqueRows(c.composited_rgba, c.W, c.start_x, c.end_x, y0, y1, c.fit_x, c.fit_y, c.src, c.sw, c.sh, c.rw, c.rh, c.rotation, c.inv_w, c.inv_h);
                }
            };
            var ctx = Ctx{
                .composited_rgba = composited_rgba,
                .W = W,
                .start_x = start_x,
                .end_x = end_x,
                .start_y = start_y,
                .end_y = end_y,
                .fit_x = fit_x,
                .fit_y = fit_y,
                .src = src,
                .sw = sw,
                .sh = sh,
                .rw = rw,
                .rh = rh,
                .rotation = rotation,
                .inv_w = inv_w,
                .inv_h = inv_h,
            };
            const n_bands = (total_rows + parallel_band_rows - 1) / parallel_band_rows;
            scheduler.parallelForGlobal(n_bands, &ctx, Ctx.run);
            return;
        }
        composeBilinearOpaqueRows(composited_rgba, W, start_x, end_x, start_y, end_y, fit_x, fit_y, src, sw, sh, rw, rh, rotation, inv_w, inv_h);
        return;
    }

    // Nearest: 1:1 esatto (memcpy di riga per rotation=0) o ingrandimento ≥ 4× (pixel-art).
    // Righe di destinazione consecutive che mappano sulla stessa riga logica `v`
    // producono byte identici: si copia la riga precedente invece di ricampionarla.
    var prev_v: u32 = std.math.maxInt(u32);
    var prev_row_off: usize = 0;
    const sw_us: usize = sw;

    var py = start_y;
    while (py < end_y) : (py += 1) {
        const idx_row = py * W * 4;

        // Clear left margin of the row
        if (start_x > 0) {
            @memset(composited_rgba[idx_row .. idx_row + start_x * 4], 0);
        }

        // Clear right margin of the row
        if (end_x < W) {
            @memset(composited_rgba[idx_row + end_x * 4 .. idx_row + W * 4], 0);
        }

        const ry = @as(u64, @intCast(@as(i32, @intCast(py)) - fit_y));
        const v = @min(@as(u32, @intCast((ry * inv_h) >> 32)), rh - 1);

        const dst_off = idx_row + start_x * 4;
        const dst_bytes = composited_rgba[dst_off..][0 .. row_px * 4];
        if (v == prev_v) {
            @memcpy(dst_bytes, composited_rgba[prev_row_off..][0 .. row_px * 4]);
            continue;
        }
        prev_v = v;
        prev_row_off = dst_off;

        var rx_fp = start_rx * inv_w;

        switch (rotation) {
            0 => {
                const s_row_offset: usize = @as(usize, v) * sw_us;
                // Scala orizzontale 1:1 → la riga sorgente è contigua e diventa un solo
                // memcpy (è il caso mesh/video: il frame ha già le dimensioni del fit-rect).
                if (inv_w == (@as(u64, 1) << 32)) {
                    const sx0 = @min(@as(u32, @intCast(rx_fp >> 32)), sw - 1);
                    if (sx0 + row_px <= sw) {
                        const s_off = (s_row_offset + sx0) * 4;
                        @memcpy(dst_bytes, src[s_off..][0 .. row_px * 4]);
                        continue;
                    }
                }
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const sx = @min(@as(u32, @intCast(rx_fp >> 32)), sw - 1);
                    rx_fp += inv_w;
                    const w32 = std.mem.readInt(u32, src[(s_row_offset + sx) * 4 ..][0..4], .little);
                    std.mem.writeInt(u32, dst_bytes[i * 4 ..][0..4], w32, .little);
                }
            },
            1 => {
                const sx: usize = v;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sy: usize = sh - 1 - u;
                    const w32 = std.mem.readInt(u32, src[(sy * sw_us + sx) * 4 ..][0..4], .little);
                    std.mem.writeInt(u32, dst_bytes[i * 4 ..][0..4], w32, .little);
                }
            },
            2 => {
                const s_row_offset: usize = @as(usize, sh - 1 - v) * sw_us;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sx: usize = sw - 1 - u;
                    const w32 = std.mem.readInt(u32, src[(s_row_offset + sx) * 4 ..][0..4], .little);
                    std.mem.writeInt(u32, dst_bytes[i * 4 ..][0..4], w32, .little);
                }
            },
            3 => {
                const sx: usize = sw - 1 - v;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const u = @min(@as(u32, @intCast(rx_fp >> 32)), rw - 1);
                    rx_fp += inv_w;
                    const sy: usize = u;
                    const w32 = std.mem.readInt(u32, src[(sy * sw_us + sx) * 4 ..][0..4], .little);
                    std.mem.writeInt(u32, dst_bytes[i * 4 ..][0..4], w32, .little);
                }
            },
        }
    }
}

/// Fascia di righe `[y_begin, y_end)` del bilineare opaco a virgola fissa 32.32:
/// ogni riga tocca solo il proprio tratto di `composited_rgba` e legge da `src`
/// (nessuno stato condiviso → parallelizzabile per fasce senza lock).
fn composeBilinearOpaqueRows(
    composited_rgba: []align(4) u8,
    W: u32,
    start_x: u32,
    end_x: u32,
    y_begin: u32,
    y_end: u32,
    fit_x: i32,
    fit_y: i32,
    src: []const u8,
    sw: u32,
    sh: u32,
    rw: u32,
    rh: u32,
    rotation: u2,
    inv_w: u64,
    inv_h: u64,
) void {
    @setRuntimeSafety(false);
    const row_px = end_x - start_x;
    const start_rx = @as(u64, @intCast(@as(i32, @intCast(start_x)) - fit_x));
    const half: i64 = 1 << 31;
    const step: i64 = @intCast(inv_w);
    const start_u_fp: i64 = @as(i64, @intCast((start_rx * 2 + 1) * inv_w / 2)) - half;
    const sw_us: usize = sw;
    var py = y_begin;
    while (py < y_end) : (py += 1) {
        const idx_row = py * W * 4;
        if (start_x > 0) @memset(composited_rgba[idx_row .. idx_row + start_x * 4], 0);
        if (end_x < W) @memset(composited_rgba[idx_row + end_x * 4 .. idx_row + W * 4], 0);

        const ry = @as(u64, @intCast(@as(i32, @intCast(py)) - fit_y));
        var v_fp: i64 = @as(i64, @intCast((ry * 2 + 1) * inv_h / 2)) - half;
        if (v_fp < 0) v_fp = 0;
        const lv0: u32 = @min(@as(u32, @intCast(v_fp >> 32)), rh - 1);
        const lv1: u32 = @min(lv0 + 1, rh - 1);
        const wv: u32 = @intCast((v_fp >> 24) & 0xFF);
        const dst_bytes = composited_rgba[idx_row + start_x * 4 ..][0 .. row_px * 4];
        var u_fp: i64 = start_u_fp;

        switch (rotation) {
            0 => {
                const row0 = src[@as(usize, lv0) * sw_us * 4 ..];
                const row1 = src[@as(usize, lv1) * sw_us * 4 ..];
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const uc: i64 = if (u_fp < 0) 0 else u_fp;
                    const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                    const lu1: u32 = @min(lu0 + 1, rw - 1);
                    const wu: u32 = @intCast((uc >> 24) & 0xFF);
                    const a = row0[@as(usize, lu0) * 4 ..][0..4];
                    const b = row0[@as(usize, lu1) * 4 ..][0..4];
                    const c = row1[@as(usize, lu0) * 4 ..][0..4];
                    const d = row1[@as(usize, lu1) * 4 ..][0..4];
                    inline for (0..4) |k| {
                        const top = @as(u32, a[k]) * (256 - wu) + @as(u32, b[k]) * wu;
                        const bot = @as(u32, c[k]) * (256 - wu) + @as(u32, d[k]) * wu;
                        dst_bytes[i * 4 + k] = @intCast((top * (256 - wv) + bot * wv) >> 16);
                    }
                    u_fp += step;
                }
            },
            1 => {
                // 90° orario: R(u, v) = src(v, sh - 1 - u).
                const sx0: usize = lv0;
                const sx1: usize = lv1;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const uc: i64 = if (u_fp < 0) 0 else u_fp;
                    const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                    const lu1: u32 = @min(lu0 + 1, rw - 1);
                    const wu: u32 = @intCast((uc >> 24) & 0xFF);
                    const sy0: usize = sh - 1 - lu0;
                    const sy1: usize = sh - 1 - lu1;
                    const a = src[(sy0 * sw_us + sx0) * 4 ..][0..4];
                    const b = src[(sy1 * sw_us + sx0) * 4 ..][0..4];
                    const c = src[(sy0 * sw_us + sx1) * 4 ..][0..4];
                    const d = src[(sy1 * sw_us + sx1) * 4 ..][0..4];
                    inline for (0..4) |k| {
                        const top = @as(u32, a[k]) * (256 - wu) + @as(u32, b[k]) * wu;
                        const bot = @as(u32, c[k]) * (256 - wu) + @as(u32, d[k]) * wu;
                        dst_bytes[i * 4 + k] = @intCast((top * (256 - wv) + bot * wv) >> 16);
                    }
                    u_fp += step;
                }
            },
            2 => {
                // 180°: R(u, v) = src(sw - 1 - u, sh - 1 - v).
                const row0 = src[@as(usize, sh - 1 - lv0) * sw_us * 4 ..];
                const row1 = src[@as(usize, sh - 1 - lv1) * sw_us * 4 ..];
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const uc: i64 = if (u_fp < 0) 0 else u_fp;
                    const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                    const lu1: u32 = @min(lu0 + 1, rw - 1);
                    const wu: u32 = @intCast((uc >> 24) & 0xFF);
                    const sx0: usize = sw - 1 - lu0;
                    const sx1: usize = sw - 1 - lu1;
                    const a = row0[sx0 * 4 ..][0..4];
                    const b = row0[sx1 * 4 ..][0..4];
                    const c = row1[sx0 * 4 ..][0..4];
                    const d = row1[sx1 * 4 ..][0..4];
                    inline for (0..4) |k| {
                        const top = @as(u32, a[k]) * (256 - wu) + @as(u32, b[k]) * wu;
                        const bot = @as(u32, c[k]) * (256 - wu) + @as(u32, d[k]) * wu;
                        dst_bytes[i * 4 + k] = @intCast((top * (256 - wv) + bot * wv) >> 16);
                    }
                    u_fp += step;
                }
            },
            3 => {
                // 270° orario: R(u, v) = src(sw - 1 - v, u).
                const sx0: usize = sw - 1 - lv0;
                const sx1: usize = sw - 1 - lv1;
                var i: usize = 0;
                while (i < row_px) : (i += 1) {
                    const uc: i64 = if (u_fp < 0) 0 else u_fp;
                    const lu0: u32 = @min(@as(u32, @intCast(uc >> 32)), rw - 1);
                    const lu1: u32 = @min(lu0 + 1, rw - 1);
                    const wu: u32 = @intCast((uc >> 24) & 0xFF);
                    const sy0: usize = lu0;
                    const sy1: usize = lu1;
                    const a = src[(sy0 * sw_us + sx0) * 4 ..][0..4];
                    const b = src[(sy1 * sw_us + sx0) * 4 ..][0..4];
                    const c = src[(sy0 * sw_us + sx1) * 4 ..][0..4];
                    const d = src[(sy1 * sw_us + sx1) * 4 ..][0..4];
                    inline for (0..4) |k| {
                        const top = @as(u32, a[k]) * (256 - wu) + @as(u32, b[k]) * wu;
                        const bot = @as(u32, c[k]) * (256 - wu) + @as(u32, d[k]) * wu;
                        dst_bytes[i * 4 + k] = @intCast((top * (256 - wv) + bot * wv) >> 16);
                    }
                    u_fp += step;
                }
            },
        }
    }
}

test "chooseMipAndFilter: 1:1, >=4x, downscale e rotazioni" {
    const ws = [_]u32{ 4000, 2000, 1000, 500 };
    const hs = [_]u32{ 3000, 1500, 750, 375 };

    // 1:1 esatto -> livello 0, nearest.
    const c1 = chooseMipAndFilter(&ws, &hs, 0, 4000, 3000);
    try std.testing.expectEqual(@as(usize, 0), c1.level);
    try std.testing.expect(!c1.bilinear);

    // 4x esatto -> livello 0, nearest (pixel-art).
    const c4 = chooseMipAndFilter(&ws, &hs, 0, 16000, 12000);
    try std.testing.expectEqual(@as(usize, 0), c4.level);
    try std.testing.expect(!c4.bilinear);

    // 3.9x -> livello 0, bilineare.
    const c39 = chooseMipAndFilter(&ws, &hs, 0, 15600, 11700);
    try std.testing.expectEqual(@as(usize, 0), c39.level);
    try std.testing.expect(c39.bilinear);

    // Riduzione a 1200x900 -> livello 1 (2000x1500 >= 1200x900, ma 1000x750 < 1200x900), bilineare.
    const cd = chooseMipAndFilter(&ws, &hs, 0, 1200, 900);
    try std.testing.expectEqual(@as(usize, 1), cd.level);
    try std.testing.expect(cd.bilinear);

    // Riduzione a 500x375 -> livello 3 esatto (1:1 sul mip 3 -> nearest).
    const cm3 = chooseMipAndFilter(&ws, &hs, 0, 500, 375);
    try std.testing.expectEqual(@as(usize, 3), cm3.level);
    try std.testing.expect(!cm3.bilinear);

    // Rotazione 90°: dimensioni logiche scambiate (3000x4000 -> 1500x2000 -> 750x1000 -> 375x500).
    const cr = chooseMipAndFilter(&ws, &hs, 1, 900, 1200);
    try std.testing.expectEqual(@as(usize, 1), cr.level);
    try std.testing.expectEqual(@as(u32, 1500), cr.rw);
    try std.testing.expectEqual(@as(u32, 2000), cr.rh);
    try std.testing.expect(cr.bilinear);

    // Rotazione 270° a 1:1 -> nearest.
    const cr1 = chooseMipAndFilter(&ws, &hs, 3, 3000, 4000);
    try std.testing.expectEqual(@as(usize, 0), cr1.level);
    try std.testing.expect(!cr1.bilinear);
}

test "zoom al 100%: copia esatta della sorgente, senza ricampionare" {
    const gpa = std.testing.allocator;
    // Proporzioni che col calcolo di prima uscivano un pixel più piccole
    // (2151×2743 in 372×250 diventava 2150×2743, ricampionato): più grandi e più
    // piccole della finestra.
    const cases = [_][4]u32{ .{ 2151, 2743, 372, 250 }, .{ 1001, 800, 800, 600 }, .{ 101, 77, 300, 200 }, .{ 640, 480, 640, 480 } };
    var prng = std.Random.DefaultPrng.init(7);
    for (cases) |c| {
        const sw = c[0];
        const sh = c[1];
        const W = c[2];
        const H = c[3];
        const src = try gpa.alloc(u8, @as(usize, sw) * sh * 4);
        defer gpa.free(src);
        prng.random().bytes(src);
        const out = try gpa.alignedAlloc(u8, .@"4", @as(usize, W) * H * 4);
        defer gpa.free(out);
        // Il fattore del doppio click (input.toggleFitActual).
        const z100 = @as(f32, @floatFromInt(sw)) / aspect_fit.sizePx(sw, sh, W, H).?[0];
        composeFrame(out, W, H, src, sw, sh, 0, z100, 0, 0, null, false, .checker);
        const fit_x = @divFloor(@as(i64, W) - sw, 2);
        const fit_y = @divFloor(@as(i64, H) - sh, 2);
        for (0..H) |y| for (0..W) |x| {
            const sx = @as(i64, @intCast(x)) - fit_x;
            const sy = @as(i64, @intCast(y)) - fit_y;
            const got = out[(y * W + x) * 4 ..][0..4];
            if (sx < 0 or sy < 0 or sx >= sw or sy >= sh) {
                try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, got);
            } else {
                const want = src[(@as(usize, @intCast(sy)) * sw + @as(usize, @intCast(sx))) * 4 ..][0..4];
                std.testing.expectEqualSlices(u8, want, got) catch |e| {
                    std.debug.print("{d}x{d} in {d}x{d}: pixel ({d},{d})\n", .{ sw, sh, W, H, x, y });
                    return e;
                };
            }
        };
    }
}

test "textBlitGeom e scrollbar durante il debounce del resize" {
    // 1) Testo/codice impaginato a 800 px (center_min_w = 0), finestra allargata a 830 px:
    //    resta ancorato a sinistra (x_dst = 0), niente scrollbar orizzontale.
    const wide = textBlitGeom(830, 600, 800, 1200, 40, 0, 800, 0);
    try std.testing.expectEqual(@as(u32, 0), wide.x_dst);
    try std.testing.expectEqual(@as(u32, 0), wide.x_src);
    try std.testing.expectEqual(@as(u32, 800), wide.copy_w);
    try std.testing.expectEqual(@as(u32, 830), textScrollContentW(830, 800, 800));

    // 2) Testo/codice impaginato a 800 px, finestra stretta a 770 px:
    //    resta fermo a sinistra (x_src = 0) e la scrollbar orizzontale non compare.
    const narrow = textBlitGeom(770, 600, 800, 1200, 40, 15, 800, 0);
    try std.testing.expectEqual(@as(u32, 0), narrow.x_dst);
    try std.testing.expectEqual(@as(u32, 0), narrow.x_src);
    try std.testing.expectEqual(@as(u32, 770), narrow.copy_w);
    try std.testing.expectEqual(@as(u32, 770), textScrollContentW(770, 800, 800));

    // 3) Tabella più larga della finestra (src_w = 1400 > layout_w = 800):
    //    allargando o stringendo conserva scroll_x e la larghezza reale (1400).
    const tbl_w = textBlitGeom(830, 600, 1400, 1200, 0, 200, 800, 0);
    try std.testing.expectEqual(@as(u32, 0), tbl_w.x_dst);
    try std.testing.expectEqual(@as(u32, 200), tbl_w.x_src);
    try std.testing.expectEqual(@as(u32, 1400), textScrollContentW(830, 1400, 800));

    const tbl_n = textBlitGeom(770, 600, 1400, 1200, 0, 200, 800, 0);
    try std.testing.expectEqual(@as(u32, 0), tbl_n.x_dst);
    try std.testing.expectEqual(@as(u32, 200), tbl_n.x_src);
    try std.testing.expectEqual(@as(u32, 1400), textScrollContentW(770, 1400, 800));

    // 4) Tabella appena più larga (820 > 800), finestra allargata oltre (830):
    //    nessun salto al centro durante il debounce.
    const tbl_edge = textBlitGeom(830, 600, 820, 1200, 0, 0, 800, 0);
    try std.testing.expectEqual(@as(u32, 0), tbl_edge.x_dst);
    try std.testing.expectEqual(@as(u32, 0), tbl_edge.x_src);

    // 5) Markdown con colonna centrata (center_min_w = 779):
    //    - sotto soglia (680 ↔ 712): resta a sinistra (x_dst = 0, x_src = 0).
    const md_low_w = textBlitGeom(712, 600, 680, 1200, 0, 0, 680, 779);
    try std.testing.expectEqual(@as(u32, 0), md_low_w.x_dst);
    try std.testing.expectEqual(@as(u32, 0), md_low_w.x_src);
    const md_low_n = textBlitGeom(680, 600, 712, 1200, 0, 0, 712, 779);
    try std.testing.expectEqual(@as(u32, 0), md_low_n.x_dst);
    try std.testing.expectEqual(@as(u32, 0), md_low_n.x_src);

    //    - sopra soglia (800 → 832 e ritorno): segue il centro (+16 / -16) senza
    //      scrollbar orizzontale spuria.
    const md_hi_w = textBlitGeom(832, 600, 800, 1200, 0, 0, 800, 779);
    try std.testing.expectEqual(@as(u32, 16), md_hi_w.x_dst);
    try std.testing.expectEqual(@as(u32, 0), md_hi_w.x_src);
    try std.testing.expectEqual(@as(u32, 832), textScrollContentW(832, 800, 800));
    const md_hi_n = textBlitGeom(800, 600, 832, 1200, 0, 0, 832, 779);
    try std.testing.expectEqual(@as(u32, 0), md_hi_n.x_dst);
    try std.testing.expectEqual(@as(u32, 16), md_hi_n.x_src);
    try std.testing.expectEqual(@as(u32, 800), textScrollContentW(800, 832, 832));

    //    - attraversamento della soglia (760 → 795 e 795 → 760): sposta solo
    //      della metà oltre 779 (8 px), coincidendo col post-layout.
    const md_cross_w = textBlitGeom(795, 600, 760, 1200, 0, 0, 760, 779);
    try std.testing.expectEqual(@as(u32, 8), md_cross_w.x_dst);
    try std.testing.expectEqual(@as(u32, 0), md_cross_w.x_src);
    const md_cross_n = textBlitGeom(760, 600, 795, 1200, 0, 0, 795, 779);
    try std.testing.expectEqual(@as(u32, 0), md_cross_n.x_dst);
    try std.testing.expectEqual(@as(u32, 8), md_cross_n.x_src);

    // 6) Fuori dal debounce (layout_w == W o 0): comportamento storico preservato.
    const steady = textBlitGeom(800, 600, 600, 1200, 0, 0, 0, 0);
    try std.testing.expectEqual(@as(u32, 100), steady.x_dst);
}

test "composeFrame rotazione O(1): identita pixel per pixel con rotateRgba sui 4 angoli" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(2026);
    const Case = struct { sw: u32, sh: u32, W: u32, H: u32, zoom: f32, px: f32, py: f32 };
    // Copre dimensioni pari e dispari, bilineare (<1× e 1..4×), nearest 1:1 e >=4×,
    // zoom e pan non nulli (anche parzialmente fuori dal viewport).
    const cases = [_]Case{
        .{ .sw = 120, .sh = 80, .W = 200, .H = 150, .zoom = 1.0, .px = 0, .py = 0 },
        .{ .sw = 120, .sh = 80, .W = 90, .H = 70, .zoom = 1.7, .px = 23, .py = -19 },
        .{ .sw = 101, .sh = 77, .W = 160, .H = 113, .zoom = 1.0, .px = 0, .py = 0 },
        .{ .sw = 101, .sh = 77, .W = 85, .H = 61, .zoom = 2.3, .px = -31, .py = 17 },
        .{ .sw = 63, .sh = 41, .W = 180, .H = 140, .zoom = 5.5, .px = 40, .py = -25 }, // nearest >= 4x
        .{ .sw = 111, .sh = 73, .W = 200, .H = 160, .zoom = 0.0, .px = 11, .py = -7 }, // 0 = z100 esatto 1:1
    };

    for (cases) |c| {
        const src = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.sw) * c.sh * 4);
        defer gpa.free(src);
        prng.random().bytes(src);

        const out_direct = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.W) * c.H * 4);
        defer gpa.free(out_direct);
        const out_ref = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.W) * c.H * 4);
        defer gpa.free(out_ref);

        for ([_]u2{ 0, 1, 2, 3 }) |rot| {
            const rdims = rotatedDims(c.sw, c.sh, rot);
            const z = if (c.zoom == 0.0)
                @as(f32, @floatFromInt(rdims[0])) / aspect_fit.sizePx(rdims[0], rdims[1], c.W, c.H).?[0]
            else
                c.zoom;

            const phys = try rotateRgba(gpa, src, c.sw, c.sh, rot);
            defer gpa.free(phys);

            composeFrame(out_direct, c.W, c.H, src, c.sw, c.sh, rot, z, c.px, c.py, null, false, .checker);
            composeFrame(out_ref, c.W, c.H, phys, rdims[0], rdims[1], 0, z, c.px, c.py, null, false, .checker);
            try std.testing.expectEqualSlices(u8, out_ref, out_direct);
        }
    }
}

test "composeFrame rotazione O(1) con MipChain: identita esatta per dimensioni divisibili" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(8080);

    // 1) Dimensioni divisibili per 4 (1024×768 → mip 512×384 e 256×192):
    //    downsample2x combina gli stessi blocchi 2×2 in ogni orientamento,
    //    quindi MipChain nativa + rotazione O(1) è identica pixel per pixel a
    //    rotateRgba + MipChain ricostruita.
    {
        const sw: u32 = 1024;
        const sh: u32 = 768;
        const W: u32 = 300;
        const H: u32 = 220;
        const src = try gpa.alignedAlloc(u8, .@"4", @as(usize, sw) * sh * 4);
        defer gpa.free(src);
        prng.random().bytes(src);

        var mc_native: MipChain = .{};
        defer mc_native.deinit(gpa);
        mc_native.ensure(gpa, src, sw, sh, 1, false);
        try std.testing.expect(mc_native.n >= 3);

        const out_direct = try gpa.alignedAlloc(u8, .@"4", @as(usize, W) * H * 4);
        defer gpa.free(out_direct);
        const out_ref = try gpa.alignedAlloc(u8, .@"4", @as(usize, W) * H * 4);
        defer gpa.free(out_ref);

        for ([_]u2{ 0, 1, 2, 3 }) |rot| {
            const rdims = rotatedDims(sw, sh, rot);
            const phys = try rotateRgba(gpa, src, sw, sh, rot);
            defer gpa.free(phys);
            var mc_ref: MipChain = .{};
            defer mc_ref.deinit(gpa);
            mc_ref.ensure(gpa, phys, rdims[0], rdims[1], 1, false);

            for ([_]struct { z: f32, px: f32, py: f32 }{
                .{ .z = 1.0, .px = 0, .py = 0 }, // usa livello mip 2 (256×192 / 192×256)
                .{ .z = 2.0, .px = 35, .py = -20 }, // usa livello mip 1 (512×384 / 384×512)
                .{ .z = 3.5, .px = -40, .py = 50 }, // usa livello 0
            }) |v| {
                composeFrame(out_direct, W, H, src, sw, sh, rot, v.z, v.px, v.py, &mc_native, false, .checker);
                composeFrame(out_ref, W, H, phys, rdims[0], rdims[1], 0, v.z, v.px, v.py, &mc_ref, false, .checker);
                try std.testing.expectEqualSlices(u8, out_ref, out_direct);
            }
        }
    }

    // 2) Dimensioni dispari con MipChain (1025×769 → livello 1 = 512×384):
    //    downsample2x tronca il bordo dispari prima della rotazione, quindi
    //    mc_native.levels[1] differisce di 1 px di fase da MipChain(rotateRgba(src)).
    //    Verifichiamo che composeFrame sul livello mip scelto sia comunque identico
    //    pixel per pixel a rotateRgba(mc_native.levels[li]).
    {
        const sw: u32 = 1025;
        const sh: u32 = 769;
        const W: u32 = 400;
        const H: u32 = 300;
        const src = try gpa.alignedAlloc(u8, .@"4", @as(usize, sw) * sh * 4);
        defer gpa.free(src);
        prng.random().bytes(src);

        var mc_native: MipChain = .{};
        defer mc_native.deinit(gpa);
        mc_native.ensure(gpa, src, sw, sh, 1, false);

        const out_direct = try gpa.alignedAlloc(u8, .@"4", @as(usize, W) * H * 4);
        defer gpa.free(out_direct);
        const out_ref = try gpa.alignedAlloc(u8, .@"4", @as(usize, W) * H * 4);
        defer gpa.free(out_ref);

        for ([_]u2{ 0, 1, 2, 3 }) |rot| {
            // A zoom 1.2 in 400×300 viene selezionato il livello mip 1 (512×384).
            composeFrame(out_direct, W, H, src, sw, sh, rot, 1.2, 15, -10, &mc_native, false, .checker);
            const mip1_rot = try rotateRgba(gpa, mc_native.levels[1], mc_native.ws[1], mc_native.hs[1], rot);
            defer gpa.free(mip1_rot);
            const m1d = rotatedDims(mc_native.ws[1], mc_native.hs[1], rot);
            // Passando mip1_rot come sorgente senza mip, `aspect_fit` userebbe 512:384
            // (quasi uguale a 1025:769): usiamo un MipChain sintetico con livello 0 di
            // dimensioni ruotate 1025×769 (non letto) e livello 1 = mip1_rot per
            // verificare identità esatta del campionamento sul livello mip 1.
            var mc_syn: MipChain = .{};
            const l0d = rotatedDims(sw, sh, rot);
            const dummy = try gpa.alloc(u8, @as(usize, l0d[0]) * l0d[1] * 4);
            defer gpa.free(dummy);
            mc_syn.levels[0] = dummy;
            mc_syn.ws[0] = l0d[0];
            mc_syn.hs[0] = l0d[1];
            mc_syn.levels[1] = mip1_rot;
            mc_syn.ws[1] = m1d[0];
            mc_syn.hs[1] = m1d[1];
            mc_syn.n = 2;
            mc_syn.src_ptr = dummy.ptr;
            composeFrame(out_ref, W, H, dummy, l0d[0], l0d[1], 0, 1.2, 15, -10, &mc_syn, false, .checker);
            try std.testing.expectEqualSlices(u8, out_ref, out_direct);
        }
    }
}

test "trasparenza: bordo netto opaco/trasparente senza aloni in bilineare e MipChain" {
    const gpa = std.testing.allocator;

    // 1) Bilineare livello 0: metà sinistra rosso puro opaco (255,0,0,255),
    //    metà destra nero trasparente (0,0,0,0) o bianco trasparente (255,255,255,0).
    //    In modalità `.glass` ogni pixel del bordo con alpha > 0 deve restare
    //    rosso puro (R=255, G=0, B=0), mai scurito verso il nero né schiarito verso il bianco.
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 0 } }) |tpx| {
        const sw: u32 = 8;
        const sh: u32 = 4;
        const src = try gpa.alignedAlloc(u8, .@"4", sw * sh * 4);
        defer gpa.free(src);
        for (0..sh) |y| for (0..sw) |x| {
            const o = (y * sw + x) * 4;
            src[o..][0..4].* = if (x < sw / 2) .{ 255, 0, 0, 255 } else tpx;
        };
        const W: u32 = 24;
        const H: u32 = 12;
        const out = try gpa.alignedAlloc(u8, .@"4", W * H * 4);
        defer gpa.free(out);
        composeFrame(out, W, H, src, sw, sh, 0, 1.0, 0, 0, null, true, .glass);

        var saw_semi = false;
        for (0..H) |y| for (0..W) |x| {
            const p = out[(y * W + x) * 4 ..][0..4];
            if (p[3] > 0) {
                if (p[3] < 255) saw_semi = true;
                try std.testing.expectEqual(@as(u8, 255), p[0]);
                try std.testing.expectEqual(@as(u8, 0), p[1]);
                try std.testing.expectEqual(@as(u8, 0), p[2]);
            }
        };
        try std.testing.expect(saw_semi);
    }

    // 2) MipChain con has_alpha = true (1024×512): metà sinistra verde puro (0,220,0,255),
    //    metà destra nero trasparente (0,0,0,0), spostata di 1 px (x=511 opaco, x=512 trasparente)
    //    così il blocco 2×2 del livello mip 1 mescola opaco e trasparente.
    {
        const sw: u32 = 1024;
        const sh: u32 = 512;
        const src = try gpa.alignedAlloc(u8, .@"4", sw * sh * 4);
        defer gpa.free(src);
        for (0..sh) |y| for (0..sw) |x| {
            const o = (y * sw + x) * 4;
            src[o..][0..4].* = if (x < 511) .{ 0, 220, 0, 255 } else .{ 0, 0, 0, 0 };
        };
        var mc: MipChain = .{};
        defer mc.deinit(gpa);
        mc.ensure(gpa, src, sw, sh, 1, true);
        try std.testing.expect(mc.n >= 2);
        // Al confine x=255 del livello 1 (colonne 510 opaca + 511 trasparente):
        // alpha = 128 e colore ancora puro (0, 220, 0), nessun alone nero!
        const edge = mc.levels[1][255 * 4 ..][0..4];
        try std.testing.expectEqualSlices(u8, &.{ 0, 220, 0, 128 }, edge);
    }
}

test "trasparenza: 4 sfondi e scacchiera fissa nella finestra con zoom, pan e rotazione" {
    const gpa = std.testing.allocator;
    // 2×2 completamente trasparente (a=0) e un pixel blu semitrasparente.
    const sw: u32 = 40;
    const sh: u32 = 40;
    const src = try gpa.alignedAlloc(u8, .@"4", sw * sh * 4);
    defer gpa.free(src);
    @memset(src, 0);

    const W: u32 = 80;
    const H: u32 = 80;
    const out = try gpa.alignedAlloc(u8, .@"4", W * H * 4);
    defer gpa.free(out);

    // 1) Scacchiera: un punto fisso (dx, dy) dentro l'immagine deve avere lo
    //    stesso colore di scacchiera cambiando zoom, pan e rotazione!
    const px_a: u32 = 30;
    const py_a: u32 = 30;
    const px_b: u32 = 30 + checker_tile_px;
    const py_b: u32 = 30;
    composeFrame(out, W, H, src, sw, sh, 0, 1.0, 0, 0, null, true, .checker);
    const col_a = out[(py_a * W + px_a) * 4 ..][0..4].*;
    const col_b = out[(py_b * W + px_b) * 4 ..][0..4].*;
    try std.testing.expect(col_a[0] != col_b[0]);
    try std.testing.expectEqual(@as(u8, 255), col_a[3]);

    for ([_]struct { rot: u2, z: f32, px: f32, py: f32 }{
        .{ .rot = 1, .z = 1.0, .px = 0, .py = 0 },
        .{ .rot = 2, .z = 1.5, .px = 7, .py = -5 },
        .{ .rot = 3, .z = 5.0, .px = -3, .py = 4 }, // nearest >= 4x
    }) |c| {
        composeFrame(out, W, H, src, sw, sh, c.rot, c.z, c.px, c.py, null, true, .checker);
        try std.testing.expectEqualSlices(u8, &col_a, out[(py_a * W + px_a) * 4 ..][0..4]);
        try std.testing.expectEqualSlices(u8, &col_b, out[(py_b * W + px_b) * 4 ..][0..4]);
    }

    // 2) Vetro, bianco, scuro su pixel con alpha = 0 e alpha = 128.
    src[0..4].* = .{ 200, 100, 50, 128 };
    // Vetro: conserva straight alpha; trasparente puro → (0,0,0,0).
    composeFrame(out, 40, 40, src, sw, sh, 0, 1.0, 0, 0, null, true, .glass);
    try std.testing.expectEqualSlices(u8, &.{ 200, 100, 50, 128 }, out[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, out[4..8]);
    // Bianco: alpha 0 → (255,255,255,255).
    composeFrame(out, 40, 40, src, sw, sh, 0, 1.0, 0, 0, null, true, .light);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, out[4..8]);
    try std.testing.expectEqual(@as(u8, 255), out[3]);
    // Scuro: alpha 0 → (24,24,28,255).
    composeFrame(out, 40, 40, src, sw, sh, 0, 1.0, 0, 0, null, true, .dark);
    try std.testing.expectEqualSlices(u8, &.{ 24, 24, 28, 255 }, out[4..8]);
    try std.testing.expectEqual(@as(u8, 255), out[3]);
}

test "sampleBilinearAlpha e downsample2xAlpha: scorciatoie identiche al bit alla formula u64" {
    var prng = std.Random.DefaultPrng.init(0x41fa);
    const rnd = prng.random();

    const refBilinear = struct {
        fn f(a: [4]u8, b: [4]u8, c: [4]u8, d: [4]u8, wu: u32, wv: u32) [4]u8 {
            const iw = 256 - wu;
            const ih = 256 - wv;
            const wa0: u64 = @as(u64, iw * ih) * a[3];
            const wa1: u64 = @as(u64, wu * ih) * b[3];
            const wa2: u64 = @as(u64, iw * wv) * c[3];
            const wa3: u64 = @as(u64, wu * wv) * d[3];
            const sum_wa = wa0 + wa1 + wa2 + wa3;
            if (sum_wa == 0) return .{ 0, 0, 0, 0 };
            const half = sum_wa / 2;
            var out: [4]u8 = undefined;
            inline for (0..3) |k| {
                const num = @as(u64, a[k]) * wa0 + @as(u64, b[k]) * wa1 + @as(u64, c[k]) * wa2 + @as(u64, d[k]) * wa3;
                out[k] = @intCast((num + half) / sum_wa);
            }
            out[3] = @intCast((sum_wa + 32768) >> 16);
            return out;
        }
    }.f;

    // 1) Tutti i 4 texel opachi, tutti trasparenti, casi estremi (255,255,255,255) e misti.
    for (0..4000) |i| {
        var a: [4]u8 = undefined;
        var b: [4]u8 = undefined;
        var c: [4]u8 = undefined;
        var d: [4]u8 = undefined;
        rnd.bytes(&a);
        rnd.bytes(&b);
        rnd.bytes(&c);
        rnd.bytes(&d);
        if (i < 1000) {
            a[3] = 255;
            b[3] = 255;
            c[3] = 255;
            d[3] = 255;
        } else if (i < 1500) {
            a[3] = 0;
            b[3] = 0;
            c[3] = 0;
            d[3] = 0;
        } else if (i == 1500) {
            a = .{ 255, 255, 255, 255 };
            b = .{ 255, 255, 255, 255 };
            c = .{ 255, 255, 255, 255 };
            d = .{ 255, 255, 255, 255 };
        }
        const wu: u32 = rnd.uintAtMost(u32, 255);
        const wv: u32 = rnd.uintAtMost(u32, 255);
        try std.testing.expectEqualSlices(u8, &refBilinear(a, b, c, d, wu, wv), &sampleBilinearAlpha(&a, &b, &c, &d, wu, wv));
    }

    // 2) downsample2xAlpha su blocchi opachi, trasparenti e misti.
    const gpa = std.testing.allocator;
    const sw: u32 = 32;
    const sh: u32 = 16;
    const src = try gpa.alignedAlloc(u8, .@"4", sw * sh * 4);
    defer gpa.free(src);
    rnd.bytes(src);
    for (0..sh) |y| for (0..sw) |x| {
        const o = (y * sw + x) * 4;
        if (x < 10) src[o + 3] = 255 else if (x < 20) src[o + 3] = 0;
    };
    const got = try gpa.alloc(u8, (sw / 2) * (sh / 2) * 4);
    defer gpa.free(got);
    downsample2xAlpha(src, sw, got, sw / 2, sh / 2);
    for (0..sh / 2) |y| for (0..sw / 2) |x| {
        const p00 = src[((y * 2) * sw + x * 2) * 4 ..][0..4];
        const p01 = src[((y * 2) * sw + x * 2 + 1) * 4 ..][0..4];
        const p10 = src[((y * 2 + 1) * sw + x * 2) * 4 ..][0..4];
        const p11 = src[((y * 2 + 1) * sw + x * 2 + 1) * 4 ..][0..4];
        const a_sum: u32 = @as(u32, p00[3]) + p01[3] + p10[3] + p11[3];
        var want: [4]u8 = .{ 0, 0, 0, 0 };
        if (a_sum > 0) {
            inline for (0..3) |k| {
                const num: u32 = @as(u32, p00[k]) * p00[3] + @as(u32, p01[k]) * p01[3] + @as(u32, p10[k]) * p10[3] + @as(u32, p11[k]) * p11[3];
                want[k] = @intCast((num + a_sum / 2) / a_sum);
            }
            want[3] = @intCast((a_sum + 2) >> 2);
        }
        try std.testing.expectEqualSlices(u8, &want, got[(y * (sw / 2) + x) * 4 ..][0..4]);
    };
}

test "parallelo identico al byte al seriale: bilineare, quattro rotazioni e alpha" {
    const gpa = std.testing.allocator;
    var th: std.Io.Threaded = .init(gpa, .{});
    defer th.deinit();

    var prng = std.Random.DefaultPrng.init(0xc0de81);
    const rnd = prng.random();

    // Copre dimensioni pari/dispari, bilineare <1x e 1..4x, quattro rotazioni,
    // pan non nullo, percorso opaco e tutti e quattro gli sfondi alpha.
    const Case = struct { sw: u32, sh: u32, W: u32, H: u32, zoom: f32, px: f32, py: f32 };
    const cases = [_]Case{
        .{ .sw = 120, .sh = 80, .W = 200, .H = 150, .zoom = 1.0, .px = 0, .py = 0 },
        .{ .sw = 101, .sh = 77, .W = 160, .H = 113, .zoom = 1.7, .px = 19, .py = -13 },
        .{ .sw = 63, .sh = 41, .W = 180, .H = 140, .zoom = 5.5, .px = 25, .py = -15 },
    };

    const prev_thr = test_parallel_px_threshold;
    defer test_parallel_px_threshold = prev_thr;
    const prev_prio = scheduler.threadPriority();
    defer scheduler.setThreadPriority(prev_prio);

    for (cases) |c| {
        const src = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.sw) * c.sh * 4);
        defer gpa.free(src);
        rnd.bytes(src);
        // Inserisci pixel pienamente opachi, pienamente trasparenti e semitrasparenti.
        for (0..@as(usize, c.sw) * c.sh) |idx| {
            if (idx % 7 == 0) src[idx * 4 + 3] = 255 else if (idx % 7 == 1) src[idx * 4 + 3] = 0;
        }
        const out_ser = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.W) * c.H * 4);
        defer gpa.free(out_ser);
        const out_par = try gpa.alignedAlloc(u8, .@"4", @as(usize, c.W) * c.H * 4);
        defer gpa.free(out_par);

        for ([_]u2{ 0, 1, 2, 3 }) |rot| {
            // Seriale (scheduler globale assente)
            @memset(out_ser, 0xAA);
            composeFrame(out_ser, c.W, c.H, src, c.sw, c.sh, rot, c.zoom, c.px, c.py, null, false, .checker);

            // Parallelo (soglia abbassata nei test + 3 worker a priorità critical)
            test_parallel_px_threshold = 1;
            scheduler.initGlobal(th.io(), .{ .workers = 3 });
            scheduler.setThreadPriority(.critical);
            @memset(out_par, 0x55);
            composeFrame(out_par, c.W, c.H, src, c.sw, c.sh, rot, c.zoom, c.px, c.py, null, false, .checker);
            scheduler.deinitGlobal();
            try std.testing.expectEqualSlices(u8, out_ser, out_par);

            // Percorso con alpha su tutti e 4 gli sfondi
            for ([_]AlphaBg{ .checker, .glass, .light, .dark }) |bg| {
                @memset(out_ser, 0xAA);
                composeFrame(out_ser, c.W, c.H, src, c.sw, c.sh, rot, c.zoom, c.px, c.py, null, true, bg);

                scheduler.initGlobal(th.io(), .{ .workers = 3 });
                scheduler.setThreadPriority(.critical);
                @memset(out_par, 0x55);
                composeFrame(out_par, c.W, c.H, src, c.sw, c.sh, rot, c.zoom, c.px, c.py, null, true, bg);
                scheduler.deinitGlobal();
                try std.testing.expectEqualSlices(u8, out_ser, out_par);
            }
        }
    }

    // MipChain.ensure (opaco e con alpha): livelli identici al byte tra seriale e parallelo.
    const mw: u32 = 640;
    const mh: u32 = 520;
    const msrc = try gpa.alignedAlloc(u8, .@"4", @as(usize, mw) * mh * 4);
    defer gpa.free(msrc);
    rnd.bytes(msrc);
    for (0..@as(usize, mw) * mh) |idx| {
        if (idx % 5 == 0) msrc[idx * 4 + 3] = 255 else if (idx % 5 == 1) msrc[idx * 4 + 3] = 0;
    }
    for ([_]bool{ false, true }) |has_alpha| {
        var mc_ser: MipChain = .{};
        defer mc_ser.deinit(gpa);
        mc_ser.ensure(gpa, msrc, mw, mh, 1, has_alpha);

        test_parallel_px_threshold = 1;
        scheduler.initGlobal(th.io(), .{ .workers = 3 });
        scheduler.setThreadPriority(.interactive);
        var mc_par: MipChain = .{};
        defer mc_par.deinit(gpa);
        mc_par.ensure(gpa, msrc, mw, mh, 1, has_alpha);
        scheduler.deinitGlobal();

        try std.testing.expectEqual(mc_ser.n, mc_par.n);
        try std.testing.expect(mc_ser.n >= 2);
        for (1..mc_ser.n) |li| {
            try std.testing.expectEqualSlices(u8, mc_ser.levels[li], mc_par.levels[li]);
        }
    }
}
