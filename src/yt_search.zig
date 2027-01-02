//! UI dell'overlay di ricerca YouTube (tasto `y`): geometria della griglia,
//! gestione mouse/rotella e pittura del pannello.
//!
//! Stato e tipi puri vivono in `yt_state.zig`; logica di ricerca, coda,
//! miniature, streaming e sottotitoli in `yt_backend.zig` (#85).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const has_video = build_options.video;
const zrame = @import("zrame");
const zicro = @import("zicro");
const paint = zicro.paint;
const ui = @import("overlay_ui.zig");
const card_grid = @import("card_grid.zig");
const videomod = @import("video.zig");
const gui_state_mod = @import("gui_state.zig");
const home_mod = @import("home.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const ytdlp = @import("ytdlp.zig");
const yt_state = @import("yt_state.zig");
const yt_backend = @import("yt_backend.zig");
const i18n = @import("i18n.zig");

const mod_prefix = if (builtin.os.tag == .macos) "⌘" else "Ctrl+";

const quality_heights = yt_state.quality_heights;
const quality_labels = yt_state.quality_labels;
const shown = yt_state.shown;
const queuePos = yt_state.queuePos;
const missingShown = yt_state.missingShown;
const hasStatus = yt_state.hasStatus;

// ── Geometria della griglia (condivisa da draw e hit-test) ───────────────────

// Il pannello copre la finestra (fondo pieno, `overlay_ui`): colonne responsive
// calcolate da `card_grid.colsForFrame` sulla larghezza logica (2..8 colonne).
const pad: i32 = 0;
const gap: i32 = 16;
const input_h: i32 = 44;
/// Sotto la miniatura: due righe di titolo e il canale.
const title_strip_h: i32 = 66;
const status_h: i32 = 28;
const panel_top: i32 = 24;

const Layout = struct {
    xp: i32,
    yp: i32,
    wp: i32,
    hp: i32,
    side: i32,
    cols: i32,
    ctrl: card_grid.YtControlsGeom,
    grid_x: i32,
    grid_y: i32,
    card_w: i32,
    thumb_h: i32,
    card_h: i32,
    total_rows: i32,
    vis_rows: i32,
};

/// Geometria del pannello per la finestra `W`×`H` con scala `scale`, `n` risultati
/// e una riga di stato opzionale (errore/apertura). Le card scorrono in pixel
/// (`YtState.scroll`) dentro una banda alta `vis_rows` righe.
fn layoutFor(W: u32, H: u32, scale: f32, n: usize, status: bool) Layout {
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const side = card_grid.sideMarginPx(W, scale);
    const cols = card_grid.colsForFrame(W, scale);
    const wp: i32 = @max(wi - 2 * side, 120);
    const xp = @divTrunc(wi - wp, 2);
    const ctrl = card_grid.YtControlsGeom.compute(wp - pad * 2, @intCast(quality_heights.len));
    const card_w = @max(48, @divTrunc(wp - pad * 2 - gap * (cols - 1), cols));
    const thumb_h = @divTrunc(card_w * 9, 16);
    const card_h = thumb_h + title_strip_h;
    const st: i32 = if (status) status_h else 0;
    const cols_u: usize = @intCast(cols);
    const total_rows: i32 = @intCast((n + cols_u - 1) / cols_u);
    const avail = hi - panel_top - pad * 2 - input_h - ctrl.band_h - st - gap;
    var vis = @max(@as(i32, 1), @divTrunc(avail, card_h + gap));
    vis = @min(vis, @max(total_rows, 1));
    const rows_shown = if (total_rows == 0) 0 else vis;
    const hp = pad * 2 + input_h + ctrl.band_h + st + (if (rows_shown > 0) gap + rows_shown * (card_h + gap) - gap else 0);
    return .{
        .xp = xp,
        .yp = panel_top,
        .wp = wp,
        .hp = hp,
        .side = side,
        .cols = cols,
        .ctrl = ctrl,
        .grid_x = xp + pad,
        .grid_y = panel_top + pad + input_h + ctrl.band_h + st + gap,
        .card_w = card_w,
        .thumb_h = thumb_h,
        .card_h = card_h,
        .total_rows = total_rows,
        .vis_rows = vis,
    };
}

/// Rettangolo del chip qualità `i` (sotto il campo query: sulla stessa riga
/// della Coda se c'è spazio, su una seconda riga sotto su finestre strette).
fn chipRect(lay: Layout, i: usize) [4]i32 {
    return lay.ctrl.qualRect(lay.xp + pad, lay.wp - pad * 2, lay.yp + pad + input_h, @intCast(quality_heights.len), @intCast(i));
}

/// Rettangolo del pulsante "Coda", a sinistra sotto il campo.
fn queueChipRect(lay: Layout) [4]i32 {
    return lay.ctrl.queueRect(lay.xp + pad, lay.wp - pad * 2, lay.yp + pad + input_h);
}

fn rectHit(rc: [4]i32, x: f32, y: f32) bool {
    return x >= @as(f32, @floatFromInt(rc[0])) and x < @as(f32, @floatFromInt(rc[0] + rc[2])) and
        y >= @as(f32, @floatFromInt(rc[1])) and y < @as(f32, @floatFromInt(rc[1] + rc[3]));
}

/// Geometria verticale della griglia, per lo scroll.
fn geom(lay: Layout) card_grid.Geom {
    return .{
        .grid_x = lay.grid_x,
        .grid_y = lay.grid_y,
        .right = lay.xp + lay.wp + @divTrunc(lay.side, 2) + 3, // la scrollbar flottante sta nel margine laterale
        .card_h = lay.card_h,
        .gap = gap,
        .total_rows = lay.total_rows,
        .vis_rows = lay.vis_rows,
    };
}

/// Rettangolo intero della card `i` (indice assoluto) spostato dallo scroll in
/// pixel, o null se nemmeno un pixel cade nella banda visibile. Può sporgere dalla
/// banda: chi disegna taglia alla banda, chi fa hit-test usa `cardHit`.
fn cardRect(lay: Layout, scroll: f32, i: usize) ?[4]i32 {
    const idx: i32 = @intCast(i);
    const row = @divTrunc(idx, lay.cols);
    const col = @mod(idx, lay.cols);
    const y = geom(lay).rowY(scroll, row) orelse return null;
    return .{ lay.grid_x + col * (lay.card_w + gap), y, lay.card_w, lay.card_h };
}

/// Il punto (x,y) cade sulla parte VISIBILE della card `i`?
fn cardHit(lay: Layout, scroll: f32, i: usize, x: f32, y: f32) bool {
    const rc = cardRect(lay, scroll, i) orelse return false;
    return geom(lay).inBand(y) and x >= @as(f32, @floatFromInt(rc[0])) and x < @as(f32, @floatFromInt(rc[0] + rc[2])) and
        y >= @as(f32, @floatFromInt(rc[1])) and y < @as(f32, @floatFromInt(rc[1] + rc[3]));
}

// ── Input mouse ──────────────────────────────────────────────────────────────

/// Dimensioni del frame presentato: col player attivo è il fit-rect (zrame
/// consegna il mouse già nel suo spazio), altrimenti il content rect.
fn overlayDims(state: *GuiAppState, win: *zrame.Window) [2]u32 {
    const cpx = win.contentPx();
    if (has_video and state.video.isActive()) {
        const fr = videomod.videoFitRect(cpx.w, cpx.h, state.shared.static_w, state.shared.static_h);
        return .{ fr.w, fr.h };
    }
    return .{ cpx.w, cpx.h };
}

/// Rotella col pannello aperto: scorre la griglia col passo di zicro
/// (`zicro.scroll.wheel_gain`), con l'easing applicato al disegno.
/// Ritorna true se l'evento è consumato (sempre, a overlay attivo).
pub fn handleWheel(state: *GuiAppState, win: *zrame.Window, axis: u32, value: f32) bool {
    if (!state.shared.yt.isActive()) return false;
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const yt = &state.shared.yt;
    if (!yt.isActive()) return false;
    if (axis != 0 or value == 0) return true;
    _ = win; // la geometria la allinea il prossimo disegno (`GridScroll.tick`)
    yt.scroll.sc.wheel(.vertical, value);
    state.shared.file_changed = true;
    return true;
}

/// Gestione del mouse a overlay attivo: hover seleziona la card, click sinistro
/// la apre, la scrollbar si trascina, click fuori dal pannello chiude l'overlay.
/// Ritorna true se l'evento è consumato (a overlay aperto: sempre, tranne il leave).
pub fn handleMouse(state: *GuiAppState, win: *zrame.Window, event: zrame.MouseEvent) bool {
    if (!state.shared.yt.isActive()) return false;
    var need_save_queue = false;
    var home_refresh_gen: ?u32 = null;
    defer if (need_save_queue) yt_backend.saveQueue(state);
    defer if (home_refresh_gen) |g| home_mod.submitRefresh(state, g);
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const yt = &state.shared.yt;
    if (!yt.isActive()) return false;

    const dims = overlayDims(state, win);
    const lay = layoutFor(dims[0], dims[1], win.scaleFactor(), shown(yt).len, hasStatus(yt));
    yt.grid_cols = lay.cols;

    switch (event.kind) {
        .motion => {
            state.last_x = event.x;
            state.last_y = event.y;
            const m = yt.scroll.onMotion(geom(lay), event.x, event.y);
            if (m.redraw) state.shared.file_changed = true;
            if (m.consumed) return true; // sulla scrollbar o in drag
            for (shown(yt), 0..) |_, i| {
                if (cardHit(lay, yt.scroll.pos(), i, event.x, event.y)) {
                    if (yt.sel != @as(i32, @intCast(i))) {
                        yt.sel = @intCast(i);
                        state.shared.file_changed = true;
                    }
                    break;
                }
            }
            return true;
        },
        .press, .release => {
            // Tasto destro su una card: in coda / fuori dalla coda.
            if (event.button == 0x111) {
                if (event.kind == .press) {
                    for (shown(yt), 0..) |_, i| {
                        if (cardHit(lay, yt.scroll.pos(), i, state.last_x, state.last_y)) {
                            need_save_queue = yt_backend.toggleQueueAtLocked(state, @intCast(i));
                            break;
                        }
                    }
                }
                return true;
            }
            if (event.button != 0x110) return true;
            if (event.kind != .press) {
                if (yt.scroll.onRelease()) state.shared.file_changed = true; // fine del drag
                return true;
            }
            const mx = state.last_x;
            const my = state.last_y;
            // Pressione sulla scrollbar: prende il thumb (o lo porta lì) e inizia il drag.
            if (yt.scroll.onPress(geom(lay), mx, my)) {
                state.shared.file_changed = true;
                return true;
            }
            // Click su un chip qualità: seleziona (e con uno stream attivo riapre
            // il video alla stessa posizione con la nuova qualità).
            for (0..quality_heights.len) |qi| {
                if (rectHit(chipRect(lay, qi), mx, my)) {
                    yt_backend.setQuality(state, @intCast(qi));
                    return true;
                }
            }
            if (rectHit(queueChipRect(lay), mx, my)) {
                yt_backend.toggleQueueView(state);
                return true;
            }
            for (shown(yt), 0..) |_, i| {
                if (cardHit(lay, yt.scroll.pos(), i, mx, my)) {
                    yt.sel = @intCast(i);
                    yt_backend.openSelected(state);
                    return true;
                }
            }
            // Click sul messaggio "yt-dlp non trovato": apre la pagina di download.
            if (missingShown(yt) and statusHit(lay, mx, my)) {
                yt_backend.openUrl(state, ytdlp.download_url);
                return true;
            }
            // Click fuori dal pannello: chiudi l'overlay (dentro ma non su una
            // card — campo, bordi — non fa nulla).
            const inside = mx >= @as(f32, @floatFromInt(lay.xp)) and mx < @as(f32, @floatFromInt(lay.xp + lay.wp)) and
                my >= @as(f32, @floatFromInt(lay.yp)) and my < @as(f32, @floatFromInt(lay.yp + lay.hp));
            if (!inside) {
                yt.setActive(false);
                if (state.shared.source == .none and !state.shared.loading and !state.shared.fx.isActive()) {
                    home_refresh_gen = home_mod.openLocked(state);
                }
                state.shared.file_changed = true;
            }
            return true;
        },
        .leave => {
            yt.scroll.sc.onLeave(); // la scrollbar torna a riposo
            state.shared.file_changed = true;
            return false;
        },
        .scroll => return false, // la rotella passa da `handleWheel`
    }
}

// ── Disegno dell'overlay ─────────────────────────────────────────────────────

fn statusHit(lay: Layout, mx: f32, my: f32) bool {
    const sy = lay.yp + pad + input_h + lay.ctrl.band_h;
    return mx >= @as(f32, @floatFromInt(lay.xp)) and mx < @as(f32, @floatFromInt(lay.xp + lay.wp)) and
        my >= @as(f32, @floatFromInt(sy)) and my < @as(f32, @floatFromInt(sy + status_h));
}

/// Il caret del campo query (barra verticale alta quanto il campo, meno i margini).
fn drawCaret(canvas: *paint.Canvas, x: i32, field_y: i32, rgb: [3]u8) void {
    canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(field_y + 12), 2.0, @floatFromInt(input_h - 24), 1.0, paint.Color.rgba(rgb[0], rgb[1], rgb[2], 0.9));
}

/// Disegna l'overlay di ricerca sul frame corrente (`W`×`H`). Da chiamare con
/// `shared.mutex` acquisito e solo se `yt.active`. `spin_phase` in secondi
/// anima lo spinner mentre ricerca/apertura sono in corso.
pub fn drawOverlay(buf: []u8, W: u32, H: u32, scale: f32, state: *GuiAppState, fonts: ui.Fonts, spin_phase: f32) void {
    if (W < 160 or H < 160) return;
    const yt = &state.shared.yt;
    yt_backend.tickPrefetch(state);

    const status = hasStatus(yt);
    const lay = layoutFor(W, H, scale, shown(yt).len, status);
    const resized = yt.last_grid_w != 0 and (yt.last_grid_w != W or yt.last_grid_cols != lay.cols);
    yt.last_grid_w = W;
    yt.last_grid_cols = lay.cols;
    yt.grid_cols = lay.cols;

    // Scroll a inseguimento della selezione (da tastiera o al ridimensionamento:
    // la card selezionata resta visibile anche se cambia il numero di colonne).
    if ((yt.follow_sel or resized) and yt.sel >= 0) yt.scroll.revealRow(geom(lay), @divTrunc(yt.sel, lay.cols));
    yt.follow_sel = false;
    if (yt.scroll.tick(geom(lay), zicro.widget.nowMs())) state.shared.file_changed = true; // easing o dissolvenza in corso: un altro frame

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const th = state.uiTheme();
    const body = fonts.body;
    const small = fonts.small;
    const body_lh = ui.Fonts.lineH(body);
    const small_lh = ui.Fonts.lineH(small);

    ui.fillBackdrop(&canvas, W, H, th);

    const tr = i18n.tr();
    // ── Campo di ricerca: pillola con la lente, testo proporzionale ────────
    const fx0 = lay.xp + pad;
    const fy0 = lay.yp + pad;
    const fw = lay.wp - pad * 2;
    canvas.fillRoundedRect(@floatFromInt(fx0), @floatFromInt(fy0), @floatFromInt(fw), @floatFromInt(input_h), @as(f32, @floatFromInt(input_h)) / 2.0, if (yt.sel < 0) th.surface_hi else th.surface);
    ui.searchIcon(&canvas, @floatFromInt(fx0 + 24), @floatFromInt(fy0 + @divTrunc(input_h, 2)), 18.0, paint.Color.rgba(th.dim[0], th.dim[1], th.dim[2], 1.0));
    const in_x = fx0 + 46;
    const in_max = fw - 46 - input_h; // a destra lo spinner
    const in_base = fy0 + @divTrunc(input_h - body_lh, 2) + body.ascent;
    if (yt.query.len == 0) {
        _ = ui.text(buf, W, H, body, in_x, in_base, tr.yt_search_placeholder, th.faint, .{ .max_w = in_max });
        if (yt.sel < 0) drawCaret(&canvas, in_x - 3, fy0, th.fg);
    } else {
        // La vista scorre quanto basta a tenere il caret dentro il campo.
        const q = &yt.query;
        const caret_px = ui.measure(body, .regular, q.text()[0..q.cursor]);
        const shift = @max(0, caret_px - (in_max - 6));
        const tx = in_x - shift;
        if (q.selection()) |r| {
            const x0 = @max(in_x, tx + ui.measure(body, .regular, q.text()[0..r.start]));
            const x1 = @min(in_x + in_max, tx + ui.measure(body, .regular, q.text()[0..r.end]));
            if (x1 > x0) canvas.fillRoundedRect(@floatFromInt(x0 - 1), @floatFromInt(fy0 + 10), @floatFromInt(x1 - x0 + 2), @floatFromInt(input_h - 20), 3.0, th.input_sel);
        }
        _ = ui.text(buf, W, H, body, tx, in_base, q.text(), th.fg, .{ .x_lo = in_x, .x_hi = in_x + in_max });
        // Caret solo col fuoco sul campo (nessuna card selezionata: le frecce
        // muovono lui, non la griglia).
        if (yt.sel < 0 and q.selection() == null) drawCaret(&canvas, tx + caret_px, fy0, th.fg);
    }
    if (yt.searching or yt.opening) {
        const scx: f32 = @floatFromInt(fx0 + fw - @divTrunc(input_h, 2));
        const scy: f32 = @floatFromInt(fy0 + @divTrunc(input_h, 2));
        canvas.drawSpinner(scx, scy, @as(f32, @floatFromInt(input_h)) * 0.22, 2.2, spin_phase, th.spinner);
    }

    // ── Riga sotto il campo: Coda a sinistra, qualità a destra (o su due righe strette) ──
    {
        const q0 = chipRect(lay, 0);
        const tb = q0[1] + @divTrunc(lay.ctrl.chip_h - small_lh, 2) + small.ascent;
        // Controllo segmentato: binario comune, il segmento attivo in rilievo.
        const n: i32 = @intCast(quality_labels.len);
        canvas.fillRoundedRect(@floatFromInt(q0[0] - 3), @floatFromInt(q0[1] - 3), @floatFromInt(n * lay.ctrl.chip_w + 6), @floatFromInt(lay.ctrl.chip_h + 6), 9.0, th.surface);
        for (quality_labels, 0..) |lab, qi| {
            const rc = chipRect(lay, qi);
            const selq = yt.quality == @as(u8, @intCast(qi));
            if (selq) canvas.fillRoundedRect(@floatFromInt(rc[0]), @floatFromInt(rc[1]), @floatFromInt(rc[2]), @floatFromInt(rc[3]), 7.0, th.surface_hi);
            ui.textCentered(buf, W, H, small, rc[0] + @divTrunc(rc[2], 2), tb, lab, if (selq) th.fg else th.dim, .{ .max_w = rc[2] - 4 });
        }
        const rc = queueChipRect(lay);
        const qtb = rc[1] + @divTrunc(lay.ctrl.chip_h - small_lh, 2) + small.ascent;
        canvas.fillRoundedRect(@floatFromInt(rc[0] - 3), @floatFromInt(rc[1] - 3), @floatFromInt(rc[2] + 6), @floatFromInt(rc[3] + 6), 9.0, if (yt.show_queue) th.surface_hi else th.surface);
        const lab_rgb = if (yt.show_queue) th.fg else th.dim;
        const lw = ui.text(buf, W, H, small, rc[0] + 12, qtb, tr.yt_queue_chip, lab_rgb, .{});
        if (yt.queue.items.len > 0) {
            var nb: [12]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, "{d}", .{yt.queue.items.len}) catch "";
            const nw = ui.measure(small, .regular, ns);
            const bw = @max(nw + 12, lay.ctrl.chip_h - 8);
            const bx = rc[0] + 12 + lw + 8;
            canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(rc[1] + 4), @floatFromInt(bw), @floatFromInt(lay.ctrl.chip_h - 8), @as(f32, @floatFromInt(lay.ctrl.chip_h - 8)) / 2.0, th.accent);
            ui.textCentered(buf, W, H, small, bx + @divTrunc(bw, 2), qtb, ns, th.on_accent, .{});
        }
    }

    // ── Riga di stato (errore, apertura in corso, coda vuota) ─────────────
    if (status) {
        const sy = lay.yp + pad + input_h + lay.ctrl.band_h;
        const sbase = sy + @divTrunc(status_h - small_lh, 2) + small.ascent;
        const sx = lay.xp + pad + 4;
        const smax = lay.wp - pad * 2 - 8;
        if (yt.opening) {
            _ = ui.text(buf, W, H, small, sx, sbase, tr.yt_opening_stream, th.dim, .{ .max_w = smax });
        } else if (yt.err == null) {
            var qeb: [128]u8 = undefined;
            const qe = i18n.bufPrint(&qeb, .yt_queue_empty, .{ .mod = mod_prefix }) catch "";
            _ = ui.text(buf, W, H, small, sx, sbase, qe, th.dim, .{ .max_w = smax });
        } else if (yt.err) |e| {
            const used = ui.text(buf, W, H, small, sx, sbase, e, th.err, .{ .max_w = smax });
            // Il link per esteso dopo il messaggio, se c'è posto: si legge anche
            // senza cliccare (e si copia a mano).
            if (missingShown(yt)) {
                const lx = sx + used + 12;
                const room = sx + smax - lx;
                if (room >= ui.measure(small, .regular, ytdlp.download_url)) _ = ui.text(buf, W, H, small, lx, sbase, ytdlp.download_url, th.link, .{});
            }
        }
    }

    // ── Stato vuoto: nessun risultato da mostrare ──────────────────────────
    if (shown(yt).len == 0 and !status and !yt.searching) {
        const top = lay.yp + pad + input_h + lay.ctrl.band_h;
        const cy = top + @divTrunc(@as(i32, @intCast(H)) - top, 3);
        const cx = lay.xp + @divTrunc(lay.wp, 2);
        ui.textCentered(buf, W, H, body, cx, cy, if (yt.query.len == 0) tr.yt_empty_prompt else tr.yt_empty_press_enter, th.dim, .{ .max_w = lay.wp });
        var open_hint_buf: [96]u8 = undefined;
        const open_hint = i18n.bufPrint(&open_hint_buf, .yt_hint_open_page, .{ .mod = mod_prefix }) catch "";
        const hints = [_][]const u8{
            tr.yt_hint_queue,
            open_hint,
            tr.yt_hint_close,
        };
        for (hints, 0..) |h, k| {
            ui.textCentered(buf, W, H, small, cx, cy + 14 + body_lh + @as(i32, @intCast(k)) * (small_lh + 6), h, th.faint, .{ .max_w = lay.wp });
        }
    }

    // ── Griglia: miniatura arrotondata, durata, titolo su due righe, canale ─
    // Tutto tagliato alla banda (più i 5 px dell'anello di selezione): le card a
    // metà dello scroll escono dal bordo alto e basso.
    const clip_y0 = lay.grid_y - 5;
    const clip_y1 = lay.grid_y + geom(lay).bandH() + 5;
    const clip: ui.ClipY = .{ .y0 = clip_y0, .y1 = clip_y1 };
    const saved_clip = canvas.setClip(0, @intCast(@max(clip_y0, 0)), W, @intCast(@max(clip_y1 - @max(clip_y0, 0), 0)));
    defer canvas.clip = saved_clip;
    const rad: f32 = 10.0;
    const title_step = body.lineHeight();
    for (shown(yt), 0..) |r, i| {
        const rc = cardRect(lay, yt.scroll.pos(), i) orelse continue;
        const x = rc[0];
        const y = rc[1];
        const selected = @as(i32, @intCast(i)) == yt.sel;

        if (r.thumb_w != 0) {
            ui.thumb(&canvas, buf, W, H, x, y, lay.card_w, lay.thumb_h, r.thumb_rgba, r.thumb_w, r.thumb_h, rad, .cover, th.surface, clip);
        } else {
            // Miniatura non ancora arrivata: segnaposto.
            canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(lay.card_w), @floatFromInt(lay.thumb_h), rad, th.surface);
        }
        if (selected) ui.selectionRing(&canvas, x, y, lay.card_w, lay.thumb_h, rad, th);

        if (r.duration.len > 0) ui.badgeBR(&canvas, buf, W, H, small, x + lay.card_w - 8, y + lay.thumb_h - 8, r.duration, clip);

        // "In coda" in alto a sinistra (nella vista coda solo il numero).
        const qn = queuePos(yt, r.id);
        if (qn > 0) {
            var qb: [24]u8 = undefined;
            const qlab = (if (yt.show_queue) std.fmt.bufPrint(&qb, "#{d}", .{qn}) else i18n.bufPrint(&qb, .yt_queued_badge, .{ .n = qn })) catch tr.yt_queued_badge_short;
            const bw = ui.measure(small, .regular, qlab) + 14;
            const bh = small_lh + 6;
            canvas.fillRoundedRect(@floatFromInt(x + 8), @floatFromInt(y + 8), @floatFromInt(bw), @floatFromInt(bh), @as(f32, @floatFromInt(bh)) / 2.0, th.accent);
            _ = ui.text(buf, W, H, small, x + 15, y + 11 + small.ascent, qlab, th.on_accent, .{ .clip = clip });
        }

        const tbase = y + lay.thumb_h + 10 + body.ascent;
        const lines = ui.text2(buf, W, H, body, x + 2, tbase, title_step, r.title, th.fg, .{ .max_w = lay.card_w - 4, .clip = clip });
        if (r.channel.len > 0) {
            const cbase = tbase + @as(i32, lines) * title_step - body.ascent + 3 + small.ascent;
            _ = ui.text(buf, W, H, small, x + 2, cbase, r.channel, th.dim, .{ .max_w = lay.card_w - 4, .clip = clip });
        }
    }

    // Scrollbar flottante di zicro, come quella del testo.
    canvas.clip = saved_clip;
    yt.scroll.sc.draw(&canvas);
}
