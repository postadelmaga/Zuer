//! Gestione input di zuer-gui: i tre callback zrame (tastiera, rotella, mouse),
//! il rilevamento del doppio-click, l'hit-testing/selezione del testo e i
//! comandi di vista (zoom, pan, scroll, pagina PDF, voxel).
//! Estratto da gui.zig: stesse funzioni, stesso comportamento.

const std = @import("std");
const aspect_fit = @import("aspect_fit.zig");
const builtin = @import("builtin");
// CPU frame compositor: qui servono la geometria del blit testo (hit-test) e cpLen.
const compose = @import("compose.zig");
const text_render = @import("text_render.zig");
const table_render = @import("table_render.zig");
const md_layout = @import("md_layout.zig");
const md_link = @import("md_link.zig");
const crash_report = @import("crash_report.zig");
const clipboard = @import("clipboard.zig");
const context_menu = @import("context_menu.zig");
const png_encode = @import("png_encode.zig");
const reveal = @import("reveal.zig");
// Player video nativo: hit-test dei controlli overlay e seek da tastiera/mouse.
const videomod = @import("video.zig");
const nav = @import("nav.zig");
const yt_state = @import("yt_state.zig");
const yt_backend = @import("yt_backend.zig");
const yt_search = @import("yt_search.zig");
const file_explorer = @import("file_explorer.zig");
const home_mod = @import("home.zig");
const card_grid = @import("card_grid.zig");
const search_bar = @import("search_bar.zig");
const anim_ctrl = @import("anim_ctrl.zig");
const hud_mod = @import("hud.zig");
const doc_search = @import("doc_search.zig");
const print_mod = @import("print.zig");
const update_popup = @import("update_popup.zig");
const pitch_shift = @import("pitch_shift.zig");
const theme_pref = @import("theme_pref.zig");
const gui_state_mod = @import("gui_state.zig");
const decoder_mod = @import("decoder.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const resetScroll = gui_state_mod.resetScroll;
const isPdfPath = gui_state_mod.isPdfPath;
const build_options = @import("build_options");
/// Vulkan renderer available: gates the voxel view (GPU-only feature).
const native = build_options.gpu;
const zrame = @import("zrame");
const zicro = @import("zicro");

// evdev key codes standard per Linux
const KEY_ESC: u32 = 1;
const KEY_UP: u32 = 103;
const KEY_DOWN: u32 = 108;
const KEY_LEFT: u32 = 105;
const KEY_RIGHT: u32 = 106;
const KEY_PGUP: u32 = 104;
const KEY_PGDOWN: u32 = 109;
const KEY_C: u32 = 46;
const KEY_V: u32 = 47;
const KEY_F: u32 = 33;
const KEY_F11: u32 = 87;
const KEY_SPACE: u32 = 57;
const KEY_0: u32 = 11;
const KEY_Q: u32 = 16;
const KEY_ENTER: u32 = 28;
const KEY_KPENTER: u32 = 96;
const KEY_Y: u32 = 21;
const KEY_BACKSPACE: u32 = 14;
const KEY_DELETE: u32 = 111;
const KEY_X: u32 = 45;
const KEY_A: u32 = 30;
const KEY_O: u32 = 24;
const KEY_R: u32 = 19;
const KEY_T: u32 = 20;
const KEY_N: u32 = 49;
const KEY_H: u32 = 35;
const KEY_I: u32 = 23;
const KEY_W: u32 = 17;
const KEY_HOME: u32 = 102;
const KEY_END: u32 = 107;
const KEY_P: u32 = 25;

// Stato per il rilevamento del doppio-click sinistro (solo thread finestra).
var last_click_ms: i64 = -1000;
var last_click_x: f32 = 0;
var last_click_y: f32 = 0;

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

/// Orologio monotono in millisecondi (per intervalli, es. doppio-click).
/// POSIX (Linux, macOS): `clock_gettime(MONOTONIC)` di libc; Windows: `GetTickCount64`.
fn nowMs() i64 {
    if (comptime builtin.os.tag == .windows) {
        return @intCast(GetTickCount64());
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }
}
const KEY_LEFTCTRL: u32 = 29;
const KEY_RIGHTCTRL: u32 = 97;
const KEY_LEFTSHIFT: u32 = 42;
const KEY_RIGHTSHIFT: u32 = 54;

const scroll_step: f32 = 60.0;

/// Numero di righe selezionabili: da `TableLayout` (on-demand) per le tabelle,
/// da `text_lines` per documenti di testo/codice/markdown. Con `shared.mutex`.
fn selectableRowCount(state: *const GuiAppState) i32 {
    if (state.shared.text_doc) |*doc| {
        if (doc.table) |*tl| return @intCast(tl.rowCount());
    }
    return @intCast(state.shared.text_lines.items.len);
}

fn selectableRowCpLen(state: *const GuiAppState, row: i32) i32 {
    if (row < 0) return 0;
    const r: usize = @intCast(row);
    if (state.shared.text_doc) |*doc| {
        if (doc.table) |*tl| return if (r < tl.rowCount()) tl.rowCpLen(r) else 0;
    }
    const lines = state.shared.text_lines.items;
    return if (r < lines.len) compose.cpLen(lines[r]) else 0;
}

/// Mappa una coordinata finestra in (riga, colonna) sulla griglia del testo,
/// clampata al documento. Da chiamare con `state.shared.mutex` acquisito.
fn textHit(state: *GuiAppState, W: u32, H: u32, mx: f32, my: f32) [2]i32 {
    const m = state.shared.text_metrics;
    const geom = compose.textBlitGeom(W, H, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w);
    const sx = @as(i32, @intFromFloat(mx)) - @as(i32, @intCast(geom.x_dst)) + @as(i32, @intCast(geom.x_src));
    const sy = @as(i32, @intFromFloat(my)) + @as(i32, @intCast(geom.off_y));
    // Markdown: righe e caratteri a posizioni proporzionali.
    if (state.shared.text_doc) |*doc| if (doc.md != null) return text_render.mdHit(doc, @floatFromInt(sx), @floatFromInt(sy));
    const nrows = selectableRowCount(state);
    var row: i32 = if (m.line_h > 0) @divFloor(sy - m.pad_y, m.line_h) else 0;
    row = std.math.clamp(row, 0, @max(nrows - 1, 0));
    const llen: i32 = if (nrows > 0) selectableRowCpLen(state, row) else 0;
    // Arrotonda alla colonna più vicina (mezza cella) per un aggancio naturale.
    const content_pad_x = m.pad_x + m.gutter_cols * m.advance;
    var col: i32 = if (m.advance > 0) @divFloor(sx - content_pad_x + @divTrunc(m.advance, 2), m.advance) else 0;
    col = std.math.clamp(col, 0, llen);
    return .{ row, col };
}

/// Zoom moltiplicativo attorno al punto focale (`cx`,`cy`) nel viewport `W`×`H`:
/// tiene fisso il contenuto sotto quel punto (zoom verso il cursore, standard nei
/// viewer). Con focale al centro equivale a zoomare centrato. Il pan viene poi
/// clampato dal worker (`clampImagePan`), quindi non serve preoccuparsi dei limiti.
fn applyZoomAt(app_state: *GuiAppState, factor: f32, cx: f32, cy: f32, W: u32, H: u32) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const old = app_state.shared.zoom;
    const nz = std.math.clamp(old * factor, 0.1, 20.0);
    const f = if (old > 0) nz / old else 1.0;
    app_state.shared.zoom = nz;
    const ox = cx - @as(f32, @floatFromInt(W)) / 2.0;
    const oy = cy - @as(f32, @floatFromInt(H)) / 2.0;
    app_state.shared.pan_x = ox * (1.0 - f) + app_state.shared.pan_x * f;
    app_state.shared.pan_y = oy * (1.0 - f) + app_state.shared.pan_y * f;
    gui_state_mod.showZoomHudLocked(app_state, nz);
}

/// Zoom da rotella o da +/-: su un'immagine in finestra prima cresce (o cala) la
/// FINESTRA attorno all'immagine; quando non può più (bordo dello schermo, oppure
/// l'immagine è già zoomata dentro la finestra) si zooma dentro, verso `cx`,`cy`.
/// A schermo intero o massimizzata si zooma sempre dentro.
fn zoomView(app_state: *GuiAppState, win: *zrame.Window, factor: f32, cx: f32, cy: f32) void {
    if (resizeForZoom(app_state, win, factor)) return;
    const cpx = win.contentPx();
    applyZoomAt(app_state, factor, cx, cy, cpx.w, cpx.h);
}

/// La parte "finestra" di `zoomView`: true se ha chiesto un resize.
fn resizeForZoom(app_state: *GuiAppState, win: *zrame.Window, factor: f32) bool {
    if (win.fullscreen or win.maximized) return false;
    var sw: u32 = 0;
    var sh: u32 = 0;
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        defer app_state.shared.mutex.unlock(app_state.io);
        const s = &app_state.shared;
        const plain_image = s.decoded == .image and !s.is_text and !s.is_mesh and !s.loading and
            !isPdfPath(s.current_file_path) and !app_state.video.isActive();
        // Già zoomata dentro la finestra: lo zoom resta dentro finché non torna a 1.
        if (!plain_image or @abs(s.zoom - 1.0) > 0.001) return false;
        const dims = compose.rotatedDims(s.static_w, s.static_h, s.rotation);
        sw = dims[0];
        sh = dims[1];
    }
    if (sw == 0 or sh == 0) return false;
    // Taglia logica dell'immagine adattata alla finestra di adesso (o a quella appena
    // chiesta, se il resize è ancora in volo).
    const now = zicro.widget.nowMs();
    const in_flight = now - app_state.zoom_win_req_ms < 300 and app_state.zoom_win_req[0] > 0;
    const pw: f32 = if (in_flight) app_state.zoom_win_req[0] else @floatFromInt(win.panel_w);
    const ph: f32 = if (in_flight) app_state.zoom_win_req[1] else @floatFromInt(win.panel_h);
    if (pw < 1 or ph < 1) return false;
    const fit = aspect_fit.size(sw, sh, pw, ph) orelse return false;
    var tw = fit[0] * factor;
    var th = fit[1] * factor;
    if (factor > 1.0) {
        // Non oltre l'area utile dello schermo (o un tetto prudente se è ignota).
        const area = win.usableArea();
        const lw: f32 = if (area[0] > 0) @as(f32, @floatFromInt(area[0])) - 16 else 1280;
        const lh: f32 = if (area[1] > 0) @as(f32, @floatFromInt(area[1])) - 16 else 900;
        const k = @min(1.0, @min(lw / tw, lh / th));
        tw *= k;
        th *= k;
        // Nessuno spazio per crescere: si zooma dentro.
        if (tw <= pw + 1 and th <= ph + 1) return false;
    } else {
        // Sotto una taglia minima la finestra si ferma (lo zoom continua dentro).
        if (tw < 200 or th < 150) return false;
    }
    win.requestResizeInPlace(@intFromFloat(@round(tw)), @intFromFloat(@round(th)));
    app_state.zoom_win_req = .{ @round(tw), @round(th) };
    app_state.zoom_win_req_ms = now;
    app_state.shared.mutex.lockUncancelable(app_state.io);
    gui_state_mod.showZoomHudLocked(app_state, tw / @as(f32, @floatFromInt(sw)));
    app_state.shared.mutex.unlock(app_state.io);
    return true;
}

/// Doppio-click su immagine: alterna fit (zoom 1) ↔ 100% (1:1 pixel), zoomando
/// verso il cursore. `z100` è il fattore che porta il contenuto alla risoluzione
/// nativa (rispetto al fit che riempie il viewport).
fn toggleFitActual(app_state: *GuiAppState, cx: f32, cy: f32, W: u32, H: u32) void {
    // Snapshot sotto lock: static_w/h e zoom sono scritti dai thread loader
    // (`applyDecoded`) e dal worker — mai leggerli a nudo dal thread finestra.
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const dims = compose.rotatedDims(app_state.shared.static_w, app_state.shared.static_h, app_state.shared.rotation);
    const sw = dims[0];
    const sh = dims[1];
    const cur = app_state.shared.zoom;
    app_state.shared.mutex.unlock(app_state.io);
    const fit = aspect_fit.sizePx(sw, sh, W, H) orelse return;
    // Esattamente 1:1 in composeImage (aspect_fit.pixels arrotonda il prodotto).
    const z100 = @as(f32, @floatFromInt(sw)) / fit[0];
    if (@abs(cur - 1.0) < 0.01 and @abs(z100 - 1.0) > 0.02) {
        applyZoomAt(app_state, z100 / cur, cx, cy, W, H);
    } else {
        resetView(app_state);
    }
}

/// Reset della vista: fit sullo schermo (zoom 1) e immagine ricentrata (pan 0).
fn resetView(app_state: *GuiAppState) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    app_state.shared.zoom = 1.0;
    app_state.shared.pan_x = 0;
    app_state.shared.pan_y = 0;
    gui_state_mod.showZoomHudLocked(app_state, 1.0);
}

/// Tasto R: ruota la vista di immagini e pagine PDF di un quarto di giro in senso
/// orario (quattro volte = di nuovo dritta). Operazione O(1) senza copie né
/// ricostruzione della MipChain: `static_rgba` e `mips` restano nell'orientamento
/// nativo e `composeFrame` / `aspect_fit` / `imageAspectLocked` / `print_pdf`
/// applicano `shared.rotation`. No-op su testo/tabelle, mesh e video.
fn rotateView(app_state: *GuiAppState) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const sh = &app_state.shared;
    if (sh.decoded != .image or sh.is_text or sh.is_mesh or sh.loading) return;
    if (app_state.video.isActive()) return;
    if (sh.static_w == 0 or sh.static_h == 0) return;
    sh.rotation +%= 1;
    // Il pan era relativo all'orientamento precedente: ricentra (lo zoom resta).
    sh.pan_x = 0;
    sh.pan_y = 0;
    sh.file_changed = true;
}

/// Fattore che porta una pagina dal fit (intera nel viewport) alla larghezza piena:
/// 1 se la pagina è già larga quanto il viewport.
pub fn widthFillFactor(W: u32, H: u32, sw: u32, sh: u32) f32 {
    const fit = aspect_fit.sizePx(sw, sh, W, H) orelse return 1.0;
    return @max(1.0, @as(f32, @floatFromInt(W)) / fit[0]);
}

/// Zoom con cui si compone una pagina: un PDF a schermo intero riempie la larghezza
/// dello schermo (si legge scorrendo in verticale) invece di stare intero al centro
/// tra due bande nere. Lo zoom dell'utente si applica sopra.
pub fn viewZoom(zoom: f32, pdf_fullscreen: bool, W: u32, H: u32, sw: u32, sh: u32) f32 {
    return if (pdf_fullscreen) zoom * widthFillFactor(W, H, sw, sh) else zoom;
}

/// Il contenuto corrente è una pagina PDF? (Percorso letto sotto lock.)
fn isPdfNow(app_state: *GuiAppState) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    return app_state.shared.decoded == .image and isPdfPath(app_state.shared.current_file_path);
}

/// Rotella su una pagina PDF: scorre la pagina; arrivati al bordo (o se la pagina sta
/// tutta nella finestra) passa alla successiva / precedente, che si apre dal lato
/// giusto. `down` = rotella verso il basso.
fn wheelPdf(app_state: *GuiAppState, win: *zrame.Window, down: bool, amount: f32) void {
    const cpx = win.contentPx();
    var turn: ?PageMove = null;
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        defer app_state.shared.mutex.unlock(app_state.io);
        const sh = &app_state.shared;
        if (sh.loading or sh.static_w == 0 or sh.static_h == 0) return;
        const dims = compose.rotatedDims(sh.static_w, sh.static_h, sh.rotation);
        const z = viewZoom(sh.zoom, win.fullscreen, cpx.w, cpx.h, dims[0], dims[1]);
        const fh: f32 = @floatFromInt(cpx.h);
        const fit_h = (aspect_fit.sizePx(dims[0], dims[1], cpx.w, cpx.h) orelse return)[1];
        const max_y = @max(0.0, (fit_h * z - fh) / 2.0);
        sh.pan_y = std.math.clamp(sh.pan_y, -max_y, max_y);
        // pan_y = +max_y: si vede la cima; −max_y: il fondo.
        if (down) {
            if (sh.pan_y <= -max_y + 0.5) turn = .next else sh.pan_y = @max(-max_y, sh.pan_y - amount);
        } else {
            if (sh.pan_y >= max_y - 0.5) turn = .prev else sh.pan_y = @min(max_y, sh.pan_y + amount);
        }
        if (turn == null) sh.file_changed = true;
    }
    const move = turn orelse return;
    const now = zicro.widget.nowMs();
    if (now - app_state.pdf_wheel_turn_ms < 350) return;
    app_state.pdf_wheel_turn_ms = now;
    if (move == .prev) {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        app_state.shared.pdf_land_bottom = true;
        app_state.shared.mutex.unlock(app_state.io);
    }
    if (!changePdfPage(app_state, move)) {
        // Prima/ultima pagina: niente cambio, il flag non deve restare per dopo.
        app_state.shared.mutex.lockUncancelable(app_state.io);
        app_state.shared.pdf_land_bottom = false;
        app_state.shared.mutex.unlock(app_state.io);
    }
}

/// Clampa il pan dell'immagine così non possa mai scivolare nel vuoto: quando
/// l'immagine (zoomata) è più piccola del viewport su un asse la RI-CENTRA (pan=0),
/// altrimenti impedisce ai bordi di rientrare dentro il viewport. È il comportamento
/// standard dei viewer: a fit l'immagine è sempre centrata, si pana solo da zoomati.
pub fn clampImagePan(pan_x: *f32, pan_y: *f32, zoom: f32, W: u32, H: u32, sw: u32, sh: u32) void {
    const fit = aspect_fit.sizePx(sw, sh, W, H) orelse return;
    const max_x = @max(0.0, (fit[0] * zoom - @as(f32, @floatFromInt(W))) / 2.0);
    const max_y = @max(0.0, (fit[1] * zoom - @as(f32, @floatFromInt(H))) / 2.0);
    pan_x.* = std.math.clamp(pan_x.*, -max_x, max_x);
    pan_y.* = std.math.clamp(pan_y.*, -max_y, max_y);
}

/// Scroll verticale fluido (rotella/tasti): accumula `delta` px nel buffer di
/// smoothing low-pass della primitiva, che il worker applica in `tick` (stesso feel
/// egui della rotella). Il clamp ai limiti del contenuto avviene nel `tick`.
/// Una cella-nome è una voce apribile se non è una cartella (`/` finale) né una
/// delle righe speciali di riepilogo generate dai decoder archivio.
fn isOpenableEntryName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[name.len - 1] == '/') return false; // cartella
    if (std.mem.startsWith(u8, name, "TOTALE")) return false;
    if (std.mem.startsWith(u8, name, "…")) return false; // "… altre N voci" / "… elenco troncato"
    return true;
}

/// Tasti per la navigazione dentro un archivio. Nel listato (path base, tabella):
/// ↑/↓ spostano `table_sel_row` (saltando le righe di riepilogo) e Invio apre
/// `archivio#voce`. Dentro una voce (`archivio#voce`): Esc torna al listato.
/// Porta la riga selezionata `sel` dentro la viewport agendo sull'offset verticale
/// della primitiva scroll condivisa (stessa che il worker `tick`-a). Da chiamare con
/// `shared.mutex` già acquisito. No-op se la riga è già visibile: non "ruba" lo
/// scroll all'utente quando la selezione si muove entro lo schermo.
fn ensureRowVisible(app_state: *GuiAppState, win: *zrame.Window, sel: i32) void {
    const m = app_state.shared.text_metrics;
    if (m.line_h <= 0) return;
    const line_h: f32 = @floatFromInt(m.line_h);
    const pad_y: f32 = @floatFromInt(m.pad_y);
    const vp_h: f32 = @floatFromInt(win.contentPx().h);
    // Banda header pinnata (riga 0), identica a quella di render_worker.zig/compose.
    const header_h = pad_y + line_h;
    const row_top = pad_y + @as(f32, @floatFromInt(1 + sel)) * line_h; // riga dati
    const row_bot = row_top + line_h;

    var off = app_state.shared.sc.offset[1];
    if (row_top - off < header_h) {
        off = row_top - header_h; // riga sopra il bordo (sotto l'header) → scorri su
    } else if (row_bot - off > vp_h) {
        off = row_bot - vp_h; // riga sotto il bordo inferiore → scorri giù
    } else return; // già visibile

    const content_h: f32 = @floatFromInt(app_state.shared.static_h);
    const max_off = @max(0.0, content_h - vp_h);
    off = std.math.clamp(off, 0.0, max_off);
    app_state.shared.sc.offset[1] = off;
    app_state.shared.sc.vel[1] = 0; // taglia l'inerzia: salto netto alla riga
}

/// Ritorna true se il tasto è stato consumato.
fn handleArchiveKey(app_state: *GuiAppState, win: *zrame.Window, key: u32) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const path = app_state.shared.current_file_path;

    // Esc dentro una voce → ricarica l'archivio base (strip del frammento).
    if (key == KEY_ESC and gui_state_mod.isInsideArchive(path)) {
        const hash = decoder_mod.fragmentIndex(path) orelse {
            app_state.shared.mutex.unlock(app_state.io);
            return false;
        };
        const base = app_state.gpa.dupe(u8, path[0..hash]) catch {
            app_state.shared.mutex.unlock(app_state.io);
            return false;
        };
        app_state.shared.mutex.unlock(app_state.io);
        defer app_state.gpa.free(base);
        nav.postLoad(app_state, base);
        return true;
    }

    // Da qui in poi serve il listato di un archivio.
    if (!gui_state_mod.isArchiveListing(path) or app_state.shared.decoded != .csv) {
        app_state.shared.mutex.unlock(app_state.io);
        return false;
    }
    const rows = app_state.shared.decoded.csv.rows;

    // Ultimo indice apribile: esclude le righe di riepilogo in coda.
    var last_openable: i32 = -1;
    var i: usize = rows.len;
    while (i > 0) {
        i -= 1;
        if (rows[i].len > 0 and isOpenableEntryName(rows[i][0])) {
            last_openable = @intCast(i);
            break;
        }
    }

    if (key == KEY_UP or key == KEY_DOWN) {
        // Nessuna voce apribile (es. archivio vuoto: solo la riga TOTALE): niente
        // selezione da spostare.
        if (last_openable < 0) {
            app_state.shared.mutex.unlock(app_state.io);
            return true;
        }
        var sel = app_state.shared.table_sel_row;
        if (sel < 0) sel = 0;
        sel += if (key == KEY_DOWN) @as(i32, 1) else -1;
        if (sel < 0) sel = 0;
        if (sel > last_openable) sel = last_openable;
        app_state.shared.table_sel_row = sel;
        ensureRowVisible(app_state, win, sel); // segui la selezione con lo scroll
        app_state.shared.file_changed = true; // la selezione è un overlay: ridisegna
        app_state.shared.mutex.unlock(app_state.io);
        return true;
    }

    if (key == KEY_ENTER) {
        const sel = app_state.shared.table_sel_row;
        if (sel < 0 or sel >= @as(i32, @intCast(rows.len)) or rows[@intCast(sel)].len == 0) {
            app_state.shared.mutex.unlock(app_state.io);
            return true;
        }
        const name = rows[@intCast(sel)][0];
        if (!isOpenableEntryName(name)) {
            app_state.shared.mutex.unlock(app_state.io);
            return true;
        }
        // `path` è il listato (nessun `#`): la voce è `path#nome`. allocPrint copia
        // i byte, quindi è sicuro rilasciare il lock subito dopo.
        const new_path = std.fmt.allocPrint(app_state.gpa, "{s}#{s}", .{ path, name }) catch {
            app_state.shared.mutex.unlock(app_state.io);
            return true;
        };
        app_state.shared.mutex.unlock(app_state.io);
        defer app_state.gpa.free(new_path);
        nav.postLoad(app_state, new_path);
        return true;
    }

    app_state.shared.mutex.unlock(app_state.io);
    return false;
}

fn scrollText(app_state: *GuiAppState, delta: f32) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    app_state.shared.sc.unprocessed[1] += delta;
    app_state.shared.file_changed = true;
}

/// Come `scrollText` ma sull'asse orizzontale (tabelle più larghe della finestra).
fn scrollTextX(app_state: *GuiAppState, delta: f32) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    app_state.shared.sc.unprocessed[0] += delta;
    app_state.shared.file_changed = true;
}

/// Scroll immediato (senza smoothing) a una posizione verticale assoluta: per il
/// trascinamento del documento (fallback), dove serve reattività 1:1. Il clamp
/// definitivo ai limiti avviene nel `tick` del worker.
fn scrollTo(app_state: *GuiAppState, y: f32) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    app_state.shared.sc.offset[1] = @max(y, 0);
    app_state.shared.sc.vel[1] = 0;
    app_state.shared.sc.unprocessed[1] = 0;
    app_state.shared.file_changed = true;
}

const PageMove = enum { prev, next, first, last };

/// True se ha chiesto una pagina diversa (il caricamento è asincrono).
fn changePdfPage(app_state: *GuiAppState, move: PageMove) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const path = app_state.gpa.dupe(u8, app_state.shared.current_file_path) catch {
        app_state.shared.mutex.unlock(app_state.io);
        return false;
    };
    // Conteggio pagine STRUTTURATO dal decoder (0 = documento non paginato o
    // sconosciuto): niente più parsing della label di presentazione
    // "(pagina N di M)", fragile perché legata a formato/lingua.
    const total_pages: usize = if (app_state.shared.decoded == .image)
        app_state.shared.decoded.image.total_pages
    else
        0;
    app_state.shared.mutex.unlock(app_state.io);
    defer app_state.gpa.free(path);

    var clean_path = path;
    var current_page: usize = 1;
    if (decoder_mod.fragmentIndex(path)) |hash_idx| {
        clean_path = path[0..hash_idx];
        const suffix = path[hash_idx + 1 ..];
        var page_str = suffix;
        if (std.mem.startsWith(u8, suffix, "page=")) {
            page_str = suffix["page=".len..];
        }
        current_page = std.fmt.parseInt(usize, page_str, 10) catch 1;
    }

    // total_pages == 0 → nessuna paginazione nota: niente navigazione in avanti
    // (mai un fallback tipo 99999, che porterebbe su pagine inesistenti con
    // conseguenti errori di decode).
    const new_page: usize = switch (move) {
        .next => if (total_pages > 0 and current_page < total_pages) current_page + 1 else current_page,
        .prev => if (current_page > 1) current_page - 1 else current_page,
        .first => 1,
        .last => if (total_pages > 0) total_pages else current_page,
    };

    if (new_page == current_page) return false;

    const new_path = gui_state_mod.pdfPagePath(app_state.gpa, clean_path, new_page) catch return false;
    defer app_state.gpa.free(new_path);

    // Cambio pagina in ASINCRONO sul loader thread: il decode PDF lancia un
    // processo esterno (pdftoppm) che bloccherebbe il thread finestra per
    // secondi a ogni pagina. Il numero di pagina viaggia nel suffisso `#N`
    // del percorso, quindi passa pulito per `postLoad` (latest-wins in caso
    // di spam di PgUp/PgDown) e lo spinner resta animato.
    nav.postLoad(app_state, new_path);
    return true;
}

/// Alterna la modalità voxel. Alla prima attivazione voxelizza la mesh corrente
/// (griglia 96³) e la carica nel renderer; le attivazioni successive riusano la
/// griglia già caricata. Tiene il mutex: il thread di render usa lo stesso renderer.
fn toggleVoxel(app_state: *GuiAppState) void {
    if (!native) return; // voxel view is a GPU-only feature
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);

    if (!app_state.shared.voxel_mode and app_state.shared.voxel_dim == 0 and app_state.shared.decoded == .mesh) {
        var grid = app_state.voxelizeFromStage(96) orelse {
            std.debug.print("[voxel] voxelizzazione fallita\n", .{});
            return;
        };
        defer grid.deinit(app_state.gpa);
        {
            // Il renderer è serializzato dal suo lock dedicato (non più da `mutex`).
            app_state.renderer_mutex.lockUncancelable(app_state.io);
            defer app_state.renderer_mutex.unlock(app_state.io);
            if (!gui_state_mod.ensureRendererLocked(app_state)) return;
            app_state.renderer.setVoxels(grid.dim, grid.data) catch |e| {
                std.debug.print("[voxel] setVoxels: {s}\n", .{@errorName(e)});
                return;
            };
        }
        app_state.shared.voxel_bbox_min = grid.bbox_min;
        app_state.shared.voxel_bbox_size = grid.bbox_size;
        app_state.shared.voxel_dim = grid.dim;
    }
    // Il path mesh `render()` è pipelined (fence ping-pong), il voxel è slot 0
    // sincrono: risincronizza il double-buffer a ogni cambio di modalità.
    app_state.renderer_mutex.lockUncancelable(app_state.io);
    if (app_state.renderer_ready) app_state.renderer.resetFrameSync();
    app_state.renderer_mutex.unlock(app_state.io);
    app_state.shared.voxel_mode = !app_state.shared.voxel_mode;
    app_state.shared.file_changed = true; // forza un re-render
}

/// Tasti dell'overlay di ricerca YouTube. Ritorna true se l'evento è consumato:
/// col pannello aperto TUTTA la tastiera è sua; i caratteri arrivano da
/// `textCallback`. A pannello chiuso, `y` lo apre.
///
/// Il fuoco è sul campo query (nessuna card selezionata, `sel < 0`) o sulla
/// griglia: ←/→ muovono il caret o la card di conseguenza; ↓ dal campo entra
/// nella griglia, ↑ dalla prima riga torna al campo. Shift/Ctrl+frecce, Home,
/// End, Backspace e Canc lavorano sempre sul testo (zicro.line_edit).
fn openYtOverlay(app_state: *GuiAppState, swallow_text: bool) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    yt_backend.openOverlayLocked(app_state, swallow_text);
}

fn handleYtKey(app_state: *GuiAppState, key: u32) bool {
    var need_save_queue = false;
    var home_refresh_gen: ?u32 = null;
    defer if (need_save_queue) yt_backend.saveQueue(app_state);
    defer if (home_refresh_gen) |g| home_mod.submitRefresh(app_state, g);
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const yt = &app_state.shared.yt;
    if (!yt.isActive()) {
        if (key == KEY_Y and !app_state.ctrl_down and build_options.video) {
            yt_backend.openOverlayLocked(app_state, true);
            return true;
        }
        return false;
    }
    // Scorciatoie col Ctrl: seleziona tutto / copia / incolla nella textbox.
    const shift = app_state.shift_down;
    if (app_state.ctrl_down) {
        switch (key) {
            KEY_A => yt_backend.editQuery(app_state, .select_all),
            KEY_X => yt_backend.editQuery(app_state, .cut),
            KEY_BACKSPACE => yt_backend.editQuery(app_state, .{ .backspace = true }),
            KEY_DELETE => yt_backend.editQuery(app_state, .{ .delete = true }),
            KEY_LEFT => yt_backend.editQuery(app_state, .{ .left = .{ .word = true, .extend = shift } }),
            KEY_RIGHT => yt_backend.editQuery(app_state, .{ .right = .{ .word = true, .extend = shift } }),
            KEY_HOME => yt_backend.editQuery(app_state, .{ .home = shift }),
            KEY_END => yt_backend.editQuery(app_state, .{ .end = shift }),
            // Con una card selezionata copia il link del video; con Ctrl+A
            // (o senza risultati) copia la query.
            KEY_C => yt_backend.copyQueryOrLink(app_state),
            KEY_V => yt_backend.startPaste(app_state),
            // Ctrl+O: apri nel browser la pagina YouTube della card selezionata
            // (la `o` nuda è testo per la query, quindi serve il modificatore).
            KEY_O => yt_backend.openPageLocked(app_state),
            // Ctrl+Invio: la card selezionata entra nella coda (o ne esce).
            KEY_ENTER => need_save_queue = yt_backend.toggleQueueAtLocked(app_state, yt.sel),
            else => {},
        }
        return true;
    }
    switch (key) {
        KEY_ESC => {
            yt.setActive(false);
            _ = yt.scroll.onRelease();
            if (app_state.shared.source == .none and !app_state.shared.loading and !app_state.shared.fx.isActive()) {
                home_refresh_gen = home_mod.openLocked(app_state);
            }
            app_state.shared.file_changed = true;
        },
        KEY_LEFT, KEY_RIGHT => if (shift or yt.sel < 0) {
            const m: yt_state.Move = .{ .word = false, .extend = shift };
            yt_backend.editQuery(app_state, if (key == KEY_LEFT) .{ .left = m } else .{ .right = m });
        } else gridStep(app_state, key),
        KEY_UP => {
            const cols = @max(yt.grid_cols, card_grid.min_cols);
            if (yt.sel >= 0 and yt.sel < cols) {
                yt.sel = -1; // dalla prima riga si torna al campo
                app_state.shared.file_changed = true;
            } else if (yt.sel >= 0) gridStep(app_state, key);
        },
        KEY_DOWN => if (yt.sel < 0) {
            if (yt_state.shown(yt).len > 0) {
                yt.sel = 0;
                yt.follow_sel = true;
                app_state.shared.file_changed = true;
            }
        } else gridStep(app_state, key),
        KEY_HOME => yt_backend.editQuery(app_state, .{ .home = shift }),
        KEY_END => yt_backend.editQuery(app_state, .{ .end = shift }),
        KEY_DELETE => yt_backend.editQuery(app_state, .{ .delete = false }),
        KEY_PGUP, KEY_PGDOWN => {
            const n: i32 = @intCast(yt_state.shown(yt).len);
            if (n > 0) {
                const cols = @max(yt.grid_cols, card_grid.min_cols);
                const step: i32 = 3 * cols;
                yt.sel = std.math.clamp(yt.sel + (if (key == KEY_PGDOWN) step else -step), 0, n - 1);
                yt.follow_sel = true;
                app_state.shared.file_changed = true;
            }
        },
        KEY_ENTER => {
            // Un link YouTube incollato nella query si apre direttamente,
            // senza passare dalla ricerca.
            if (yt_state.videoIdFromUrl(yt.query.text())) |vid| {
                yt_backend.openById(app_state, vid);
            } else if (yt_state.shown(yt).len > 0 and yt.sel >= 0) {
                yt_backend.openSelected(app_state);
            } else {
                yt_backend.startSearch(app_state);
            }
        },
        // L'autorepeat (tasto tenuto giù) arriva dalla finestra come pressioni ripetute.
        KEY_BACKSPACE => yt_backend.editQuery(app_state, .{ .backspace = false }),
        else => {},
    }
    return true;
}

/// Un passo di navigazione nella griglia: ←/→ di una card, ↑/↓ di una riga. Lo
/// scroll insegue la selezione (solo per la tastiera: follow_sel). Con
/// `shared.mutex` acquisito.
fn gridStep(app_state: *GuiAppState, key: u32) void {
    const yt = &app_state.shared.yt;
    const n: i32 = @intCast(yt_state.shown(yt).len);
    if (n == 0) return;
    const cols: i32 = @max(yt.grid_cols, card_grid.min_cols);
    const step: i32 = switch (key) {
        KEY_LEFT => -1,
        KEY_RIGHT => 1,
        KEY_UP => -cols,
        else => cols,
    };
    yt.sel = std.math.clamp(yt.sel + step, 0, n - 1);
    yt.follow_sel = true;
    app_state.shared.file_changed = true;
}

/// Callback `on_text` di zrame (traduzione xkbcommon layout-correct, additiva a
/// `on_key`): digitazione nel campo query dell'overlay YouTube o della barra di
/// ricerca nel documento.
pub fn textCallback(win: *zrame.Window, bytes: [4]u8, len: u8, user: ?*anyopaque) void {
    const app_state: *GuiAppState = @ptrCast(@alignCast(user orelse return));
    if (len == 0 or len > 4) return;
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const yt = &app_state.shared.yt;
    if (yt.swallow_text) {
        yt.swallow_text = false;
        return;
    }
    if (yt.isActive()) {
        if (app_state.ctrl_down) return;
        // Inserimento al caret (rimpiazza la selezione); invalida i risultati
        // mostrati, che non corrispondono più alla query.
        yt_backend.editQuery(app_state, .{ .insert = bytes[0..len] });
        return;
    }
    const fx = &app_state.shared.fx;
    if (fx.isActive()) {
        if (fx.filter_swallow_text) {
            fx.filter_swallow_text = false;
            if (app_state.ctrl_down or bytes[0] < 0x20) return;
        }
        if (fx.filter_open) {
            if (app_state.ctrl_down or bytes[0] < 0x20) return;
            file_explorer.editFilterLocked(app_state, .{ .insert = bytes[0..len] });
            return;
        }
        if (!app_state.ctrl_down and len == 1 and bytes[0] == '/') {
            file_explorer.openFilterLocked(app_state, false);
            return;
        }
        return;
    }
    if (app_state.shared.home.isActive()) return;
    const srch = &app_state.shared.search;
    if (srch.swallow_text) {
        srch.swallow_text = false;
        // Ignora solo un eventuale evento di controllo prodotto da Ctrl+F: se il
        // compositore non ha emesso `on_text` per Ctrl+F, la prima lettera
        // digitata subito dopo non viene mangiata.
        if (app_state.ctrl_down or bytes[0] < 0x20) return;
    }
    if (app_state.shared.page_jump_open and !app_state.shared.fx.isActive() and app_state.shared.print.phase == .none) {
        // Campo salto a pagina PDF: accetta solo cifre decimali (max 7 cifre).
        if (!app_state.ctrl_down and len == 1 and bytes[0] >= '0' and bytes[0] <= '9') {
            if (app_state.shared.page_jump_len < 7) {
                app_state.shared.page_jump_buf[app_state.shared.page_jump_len] = bytes[0];
                app_state.shared.page_jump_len += 1;
                app_state.shared.file_changed = true;
            }
        }
        return;
    }
    if (srch.open and !app_state.shared.fx.isActive() and app_state.shared.print.phase == .none) {
        // A barra aperta tutti i caratteri stampabili (inclusi `+`, `-`, `=`, `0`)
        // vanno al campo di ricerca e mai a `handleSymbol`.
        if (app_state.ctrl_down or bytes[0] < 0x20) return;
        search_bar.editQueryLocked(app_state, .{ .insert = bytes[0..len] });
        return;
    }
    // Niente campo di testo aperto: un simbolo può essere una scorciatoia.
    if (len == 1 and !app_state.shared.fx.isActive()) {
        app_state.shared.mutex.unlock(app_state.io);
        defer app_state.shared.mutex.lockUncancelable(app_state.io);
        handleSymbol(app_state, win, bytes[0]);
    }
}

/// Gestisce la tastiera quando la barra di ricerca nel documento è aperta.
/// Restituisce true se il tasto è stato gestito (o consumato per evitare che
/// i tasti di stampa attivino scorciatoie come `f`, `r`, `v`, `0`, `e`, `y`).
fn handleSearchKey(app_state: *GuiAppState, key: u32, ctrl: bool, shift: bool) bool {
    var nav_delta: i2 = 0;
    var scroll_delta: f32 = 0;
    var pdf_page_move: ?PageMove = null;
    var pdf_jump_path: ?[]u8 = null;
    var copy_buf: ?[]u8 = null;
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        defer app_state.shared.mutex.unlock(app_state.io);
        if (!app_state.shared.search.open) return false;
        app_state.shared.ui_idle_s = 0;
        const is_pdf = !app_state.shared.is_text and isPdfPath(app_state.shared.current_file_path);
        if (ctrl) {
            switch (key) {
                KEY_A => search_bar.editQueryLocked(app_state, .select_all),
                KEY_C => {
                    const q = &app_state.shared.search.query;
                    const field_sel = q.selectedText();
                    const doc_has_sel = app_state.shared.is_text and app_state.shared.sel_active and
                        !(app_state.shared.sel_a[0] == app_state.shared.sel_b[0] and
                            app_state.shared.sel_a[1] == app_state.shared.sel_b[1]) and
                        selectableRowCount(app_state) > 0;
                    copy_buf = switch (doc_search.copyTarget(field_sel.len > 0, doc_has_sel, q.len > 0)) {
                        .field_sel => app_state.gpa.dupe(u8, field_sel) catch null,
                        .doc_sel => buildSelectedText(app_state, app_state.gpa),
                        .query => app_state.gpa.dupe(u8, q.text()) catch null,
                        .none => null,
                    };
                },
                KEY_X => search_bar.editQueryLocked(app_state, .cut),
                KEY_V => search_bar.startPasteLocked(app_state),
                KEY_BACKSPACE => search_bar.editQueryLocked(app_state, .{ .backspace = true }),
                KEY_DELETE => search_bar.editQueryLocked(app_state, .{ .delete = true }),
                KEY_LEFT => search_bar.editQueryLocked(app_state, .{ .left = .{ .word = true, .extend = shift } }),
                KEY_RIGHT => search_bar.editQueryLocked(app_state, .{ .right = .{ .word = true, .extend = shift } }),
                KEY_HOME => search_bar.editQueryLocked(app_state, .{ .home = shift }),
                KEY_END => search_bar.editQueryLocked(app_state, .{ .end = shift }),
                else => {},
            }
        } else switch (key) {
            KEY_ESC => search_bar.closeLocked(app_state),
            KEY_ENTER, KEY_KPENTER => pdf_jump_path = search_bar.stepLocked(app_state, if (shift) -1 else 1),
            KEY_LEFT => search_bar.editQueryLocked(app_state, .{ .left = .{ .word = false, .extend = shift } }),
            KEY_RIGHT => search_bar.editQueryLocked(app_state, .{ .right = .{ .word = false, .extend = shift } }),
            KEY_HOME => search_bar.editQueryLocked(app_state, .{ .home = shift }),
            KEY_END => search_bar.editQueryLocked(app_state, .{ .end = shift }),
            KEY_BACKSPACE => search_bar.editQueryLocked(app_state, .{ .backspace = false }),
            KEY_DELETE => search_bar.editQueryLocked(app_state, .{ .delete = false }),
            KEY_UP => nav_delta = -1,
            KEY_DOWN => nav_delta = 1,
            KEY_PGUP => if (is_pdf) {
                pdf_page_move = .prev;
            } else {
                scroll_delta = -scroll_step * 10;
            },
            KEY_PGDOWN => if (is_pdf) {
                pdf_page_move = .next;
            } else {
                scroll_delta = scroll_step * 10;
            },
            // Qualsiasi altro tasto (f, r, v, e, y, h, i, 0, Spazio...) viene
            // consumato qui: il carattere corrispondente entra via `textCallback`.
            else => {},
        }
    }
    if (copy_buf) |txt| {
        clipboard.copyAsync(txt);
        app_state.gpa.free(txt);
    }
    if (pdf_jump_path) |p| {
        defer app_state.gpa.free(p);
        nav.postLoad(app_state, p);
    }
    if (pdf_page_move) |mv| _ = changePdfPage(app_state, mv);
    if (nav_delta != 0) nav.navigate(app_state, nav_delta);
    if (scroll_delta != 0) scrollText(app_state, scroll_delta);
    return true;
}

pub fn keyCallback(win: *zrame.Window, key: u32, state: u32, user: ?*anyopaque) void {
    const app_state: *GuiAppState = @ptrCast(@alignCast(user orelse return));
    const pressed = (state == 1);
    if (key == KEY_LEFTSHIFT or key == KEY_RIGHTSHIFT) {
        app_state.shift_down = pressed;
    }
    if (key == KEY_LEFTCTRL or key == KEY_RIGHTCTRL) {
        app_state.ctrl_down = pressed;
        return;
    }
    if (!pressed) return;
    if (menuKey(app_state, win, key)) return;
    const ctrl = app_state.ctrl_down;
    const shift = app_state.shift_down;

    // Priorità di chiusura (Esc) e di consegna dei tasti:
    // 1) Overlay YouTube già attivo; 2) Esploratore file già attivo;
    // 3) Stampa (attiva o Ctrl+P); 4) Ctrl+Q/W; 5) Popup guida/info (Esc);
    // 6) Ctrl+F (apre/seleziona barra ricerca) e barra ricerca attiva;
    // 7) Scorciatoie a tasto singolo (y, e, h, i, archivi, navigazione, vista).
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        const yt_on = app_state.shared.yt.isActive();
        const fx_on = app_state.shared.fx.isActive();
        app_state.shared.mutex.unlock(app_state.io);
        if (yt_on and handleYtKey(app_state, key)) return;
        if (fx_on) {
            if (file_explorer.handleKey(app_state, key)) return;
            if (!ctrl and key == KEY_T) toggleTheme(app_state, win);
            return;
        }
    }
    // Stampa: Ctrl+P (⌘P) apre la conferma; col pannello aperto Invio/Esc sono suoi.
    if (print_mod.handleKey(app_state, key)) return;
    // Scheda aggiornamento aperta (#90): Esc la chiude, nessun'altra scorciatoia passa sotto.
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        const upd_open = app_state.shared.update.card_open;
        app_state.shared.mutex.unlock(app_state.io);
        if (upd_open) {
            if (key == KEY_ESC) _ = update_popup.handleEsc(app_state);
            if (ctrl and (key == KEY_Q or key == KEY_W)) win.close();
            return;
        }
    }
    if (ctrl and key == KEY_P) {
        // Sulla schermata iniziale non c'è niente da stampare.
        if (!app_state.shared.home.isActive()) print_mod.request(app_state);
        return;
    }
    // Chiusura rapida: Ctrl+Q / Ctrl+W (Cmd su macOS) valgono sempre.
    if (ctrl and (key == KEY_Q or key == KEY_W)) {
        win.close();
        return;
    }
    // Esc chiude prima un eventuale popup guida/info aperto sopra il documento.
    if (key == KEY_ESC and closePopup(app_state)) return;

    // Schermata iniziale (#88): frecce/Invio/Canc/e/y/Esc (il resto qui sotto).
    switch (home_mod.handleKey(app_state, win, key)) {
        .unhandled => {},
        .handled => return,
        .open_yt => {
            openYtOverlay(app_state, false);
            return;
        },
        .open_yt_swallow => {
            openYtOverlay(app_state, true);
            return;
        },
    }
    if (app_state.shared.home.isActive()) {
        if (!ctrl) switch (key) {
            KEY_H => togglePopup(app_state, .help),
            KEY_T => toggleTheme(app_state, win),
            KEY_F, KEY_F11 => win.toggleFullscreen(),
            else => {},
        };
        return;
    }

    // Ctrl+F (⌘F su macOS): apre la barra di ricerca su testo/codice/Markdown/tabelle/PDF
    // (o seleziona tutto il campo se già aperta). No-op su immagini, video e 3D.
    if (ctrl and key == KEY_F) {
        openSearch(app_state);
        return;
    }

    // Modalità salto a pagina PDF (aperta cliccando l'indicatore «N / Tot», #89):
    // cifre gestite in `textCallback`, Invio salta (clampato a 1..Tot), Esc annulla,
    // ogni altro tasto non-Ctrl consumato per non attivare scorciatoie.
    if (handlePageJumpKey(app_state, key, ctrl)) return;

    // Barra di ricerca nel documento aperta: intercetta i tasti prima delle
    // scorciatoie a singolo tasto (`y`, `e`, `h`, `i`, `f`, `r`, `v`, `0`, …).
    if (handleSearchKey(app_state, key, ctrl, shift)) return;

    // Apertura a tasto nudo degli overlay YouTube (`y`) ed Esploratore file (`e`).
    if (handleYtKey(app_state, key)) return;
    if (file_explorer.handleKey(app_state, key)) return;

    // Tema chiaro / scuro (`t`): libero in ogni contesto senza campo di testo
    // aperto; aggiorna subito il vetro sul thread finestra e il contenuto.
    if (!ctrl and key == KEY_T) {
        toggleTheme(app_state, win);
        return;
    }

    // Popup: `h` la guida, `i` le informazioni sul file (uno alla volta).
    if (!ctrl and (key == KEY_H or key == KEY_I)) {
        togglePopup(app_state, if (key == KEY_I) .info else .help);
        return;
    }

    // Snapshot sotto lock: `current_file_path`, i flag di tipo e `video.isActive()`
    // sono riscritti dal punto unico di commit (thread loader) sotto `mutex`.
    app_state.shared.mutex.lockUncancelable(app_state.io);
    app_state.shared.ui_idle_s = 0; // ogni tasto rivela l'etichetta nome file
    const is_text = app_state.shared.is_text;
    const is_mesh = app_state.shared.is_mesh;
    const is_pdf = isPdfPath(app_state.shared.current_file_path);
    const video_active = app_state.video.isActive();
    app_state.shared.mutex.unlock(app_state.io);

    // Video e audio: Spazio = play/pausa, ←/→ = ∓5 s (Maiusc: ∓30 s), Home =
    // dall'inizio, 0 = tonalità originale (`+`/`-` la spostano: `handleSymbol`).
    // Il resto cade sui tasti comuni (frecce su/giù, Esc, F…).
    if (video_active and !ctrl) {
        const vid = &app_state.video;
        switch (key) {
            KEY_SPACE => {
                app_state.shared.mutex.lockUncancelable(app_state.io);
                vid.playing = !vid.playing;
                vid.idle_s = 0;
                app_state.shared.mutex.unlock(app_state.io);
                return;
            },
            KEY_RIGHT, KEY_LEFT, KEY_HOME => {
                app_state.shared.mutex.lockUncancelable(app_state.io);
                const step: f64 = if (shift) 30 else 5;
                var t: f64 = if (key == KEY_HOME) 0 else vid.pos_s + (if (key == KEY_RIGHT) step else -step);
                if (t < 0) t = 0;
                if (vid.dur_s > 0 and t > vid.dur_s - 0.1) t = vid.dur_s - 0.1;
                vid.seek_to = t;
                vid.idle_s = 0;
                app_state.shared.mutex.unlock(app_state.io);
                return;
            },
            KEY_END => return,
            KEY_0 => {
                if (!shift) stepPitch(app_state, 0);
                return;
            },
            // Video ↔ solo audio (oscilloscopio): l'audio non si ferma.
            KEY_V => {
                nav.toggleVideoTrack(app_state);
                return;
            },
            // YouTube: sottotitoli (al primo uso li scarica yt-dlp su un thread),
            // prossimo della coda "guarda dopo", pagina nel browser.
            KEY_C, KEY_N, KEY_O => {
                app_state.shared.mutex.lockUncancelable(app_state.io);
                switch (key) {
                    KEY_C => yt_backend.toggleSubs(app_state),
                    KEY_N => yt_backend.playNext(app_state),
                    else => yt_backend.openPageLocked(app_state),
                }
                app_state.shared.mutex.unlock(app_state.io);
                return;
            },
            else => {},
        }
    }
    // Ctrl+A seleziona tutto il testo; Ctrl+C copia la selezione (o tutto il
    // testo), e fuori dai testi il percorso del file.
    if (ctrl and key == KEY_A and is_text) return selectAllText(app_state);
    if (ctrl and key == KEY_C) return copyContent(app_state);
    if (ctrl) return; // le altre combinazioni col Ctrl non sono scorciatoie
    // Navigazione archivio: nel listato ↑/↓ spostano la riga e Invio apre la
    // voce; dentro una voce Esc torna al listato. Ha priorità sul resto (il
    // ramo is_text sotto scorrerebbe la tabella invece di selezionare).
    if (handleArchiveKey(app_state, win, key)) return;
    switch (key) {
        // Esc: prima esce dallo schermo intero, poi chiude.
        KEY_ESC => if (win.fullscreen) win.toggleFullscreen() else win.close(),
        KEY_F, KEY_F11 => win.toggleFullscreen(),
        KEY_SPACE => {
            if (!is_text and !is_mesh and !video_active) {
                app_state.shared.mutex.lockUncancelable(app_state.io);
                const is_anim = app_state.shared.anim_active;
                app_state.shared.mutex.unlock(app_state.io);
                if (is_anim) anim_ctrl.togglePause(app_state);
            }
        },
        // ↑/↓ cambiano SEMPRE file, per ogni tipo di contenuto (anche testo, PDF
        // e video): un solo gesto per scorrere la cartella.
        KEY_DOWN, KEY_UP => nav.navigate(app_state, if (key == KEY_DOWN) 1 else -1),
        KEY_LEFT, KEY_RIGHT => {
            // PDF: ←/→ sfogliano le pagine (come il seek nei video); altrove
            // (immagini, mesh, testo) cambiano file.
            if (is_pdf) {
                _ = changePdfPage(app_state, if (key == KEY_RIGHT) .next else .prev);
            } else {
                nav.navigate(app_state, if (key == KEY_RIGHT) 1 else -1);
            }
        },
        KEY_PGUP, KEY_PGDOWN => {
            if (is_pdf) {
                _ = changePdfPage(app_state, if (key == KEY_PGDOWN) .next else .prev);
            } else if (is_text) {
                scrollText(app_state, if (key == KEY_PGDOWN) scroll_step * 10 else -scroll_step * 10);
            }
        },
        // Home/Fine: inizio/fine del documento (testo, PDF), altrove primo/ultimo
        // file della cartella.
        KEY_BACKSPACE => navigateLinkBack(app_state),
        KEY_HOME, KEY_END => {
            const last = key == KEY_END;
            if (is_pdf) {
                _ = changePdfPage(app_state, if (last) .last else .first);
            } else if (is_text) {
                scrollTo(app_state, if (last) std.math.floatMax(f32) else 0);
            } else {
                nav.navigateEdge(app_state, last);
            }
        },
        // 0: immagini e PDF fra adattata e pixel reali (come il doppio click);
        // testo e 3D tornano alla vista iniziale. Con Maiusc lo 0 è un `=`
        // (tastiera italiana): lo zoom lo fa `handleSymbol`.
        KEY_0 => if (!shift) {
            if (is_text or is_mesh) {
                resetView(app_state);
            } else {
                const cpx = win.contentPx();
                toggleFitActual(app_state, @as(f32, @floatFromInt(cpx.w)) / 2.0, @as(f32, @floatFromInt(cpx.h)) / 2.0, cpx.w, cpx.h);
            }
        },
        KEY_R => rotateView(app_state),
        KEY_V => {
            if (is_mesh) {
                toggleVoxel(app_state);
            } else if (!is_pdf and !is_text) {
                // Immagini con trasparenza reale: cicla lo sfondo (scacchiera,
                // vetro, bianco, scuro) senza ridecodificare né ricostruire i mip.
                // Su immagini opache e PDF non fa nulla.
                app_state.shared.mutex.lockUncancelable(app_state.io);
                if (app_state.shared.decoded == .image and app_state.shared.static_has_alpha) {
                    app_state.shared.alpha_bg = app_state.shared.alpha_bg.next();
                    app_state.shared.file_changed = true;
                }
                app_state.shared.mutex.unlock(app_state.io);
            }
        },
        else => {},
    }
}

/// Le scorciatoie fatte di un simbolo (`+`, `-`) arrivano col carattere che il
/// layout produce, non con la posizione del tasto: sulla tastiera italiana il `+`
/// e il `-` non stanno dove li mette quella americana (dove `+` è Maiusc+`=`, e
/// per questo vale anche `=`). Zoom, o durante la riproduzione tonalità di un
/// semitono su o giù. Thread finestra.
fn handleSymbol(app_state: *GuiAppState, win: *zrame.Window, ch: u8) void {
    switch (ch) {
        '+', '=', '-' => {
            const up = ch != '-';
            app_state.shared.mutex.lockUncancelable(app_state.io);
            const video_active = app_state.video.isActive();
            app_state.shared.mutex.unlock(app_state.io);
            if (video_active) return stepPitch(app_state, if (up) 1 else -1);
            const cpx = win.contentPx();
            const f: f32 = if (up) 1.1 else 1.0 / 1.1;
            zoomView(app_state, win, f, @as(f32, @floatFromInt(cpx.w)) / 2.0, @as(f32, @floatFromInt(cpx.h)) / 2.0);
        },
        else => {},
    }
}

/// Tonalità dell'audio: `delta` semitoni in più o in meno, 0 = quella originale.
/// Vale per ciò che suona e per i file aperti dopo (vedi `Shared.audio_pitch`).
fn stepPitch(app_state: *GuiAppState, delta: i8) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const max = pitch_shift.max_semitones;
    const cur = app_state.shared.audio_pitch;
    const next = if (delta == 0) 0 else std.math.clamp(cur + delta, -max, max);
    app_state.shared.audio_pitch = next;
    // Mostra la tonalità nel micro-HUD (in alto a sinistra sul video) e ricompone i controlli.
    gui_state_mod.showPitchHudLocked(app_state, next);
}

/// Gestione tastiera del salto a pagina PDF (cliccando l'indicatore «N / Tot»).
/// Ritorna true se la modalità era aperta e ha consumato il tasto.
fn handlePageJumpKey(app_state: *GuiAppState, key: u32, ctrl: bool) bool {
    var target_req: ?[]u8 = null;
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        defer app_state.shared.mutex.unlock(app_state.io);
        const sh = &app_state.shared;
        if (!sh.page_jump_open) return false;
        if (ctrl) return false;
        switch (key) {
            KEY_ESC => {
                gui_state_mod.closePageJumpLocked(app_state);
                gui_state_mod.showPdfPageHudLocked(app_state);
                return true;
            },
            KEY_BACKSPACE => {
                if (sh.page_jump_len > 0) {
                    sh.page_jump_len -= 1;
                    sh.file_changed = true;
                }
                return true;
            },
            KEY_ENTER, KEY_KPENTER => {
                const digits = sh.page_jump_buf[0..sh.page_jump_len];
                const total: u32 = if (sh.decoded == .image) sh.decoded.image.total_pages else 0;
                const parsed = hud_mod.parseJumpPage(digits, total);
                const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(sh.current_file_path).pageNumber());
                gui_state_mod.closePageJumpLocked(app_state);
                if (parsed) |target| {
                    if (target != cur_page and isPdfPath(sh.current_file_path)) {
                        const base = stripFragment(sh.current_file_path);
                        target_req = std.fmt.allocPrint(app_state.gpa, "{s}#{d}", .{ base, target }) catch null;
                    } else {
                        gui_state_mod.showPdfPageHudLocked(app_state);
                    }
                } else {
                    gui_state_mod.showPdfPageHudLocked(app_state);
                }
            },
            else => return true, // consuma lettere/cifre/tasti per non attivare scorciatoie
        }
    }
    if (target_req) |req| {
        defer app_state.gpa.free(req);
        nav.postLoad(app_state, req);
    }
    return true;
}

/// Alterna tema scuro ↔ chiaro (`t`, #86) sul thread finestra: aggiorna subito
/// il vetro (`win.setStyle`), persiste la preferenza (cancellandola se coincide
/// col sistema) e sveglia il render worker per aggiornare layout e overlay.
fn toggleTheme(app_state: *GuiAppState, win: *zrame.Window) void {
    const next = theme_pref.toggleDefault(app_state.io, app_state.gpa, app_state.themeMode(), app_state.knownSystemTheme());
    app_state.theme_mode.store(@backingInt(next), .release);
    app_state.style_dirty.store(false, .release);
    gui_state_mod.applyWindowStyle(app_state, win);
    app_state.shared.mutex.lockUncancelable(app_state.io);
    app_state.shared.file_changed = true;
    app_state.shared.mutex.unlock(app_state.io);
}

/// Ctrl+A: seleziona tutto il testo (no-op fuori dai testi).
fn selectAllText(app_state: *GuiAppState) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const sh = &app_state.shared;
    if (!sh.is_text) return;
    const nrows = selectableRowCount(app_state);
    if (nrows == 0) return;
    sh.sel_a = .{ 0, 0 };
    sh.sel_b = .{ nrows - 1, selectableRowCpLen(app_state, nrows - 1) };
    sh.sel_active = true;
    sh.file_changed = true;
}

/// Ctrl+C: copia la selezione (o tutto il testo), l'immagine, il link o il percorso.
fn copyContent(app_state: *GuiAppState) void {
    var copy_img = false;
    var txt: ?[]u8 = null;
    {
        app_state.shared.mutex.lockUncancelable(app_state.io);
        defer app_state.shared.mutex.unlock(app_state.io);
        const sh = &app_state.shared;
        if (sh.is_text and selectableRowCount(app_state) > 0) {
            txt = buildSelectedText(app_state, app_state.gpa);
        } else if (yt_backend.currentLink(app_state)) |link| {
            txt = link; // uno stream non ha un percorso: si copia il suo indirizzo
        } else if (sh.decoded == .image and !app_state.video.isActive() and !sh.source.isMessage()) {
            copy_img = true;
        } else {
            txt = app_state.gpa.dupe(u8, stripFragment(sh.current_file_path)) catch null;
        }
    }
    if (copy_img) return startCopyImage(app_state);
    const t = txt orelse return;
    // Non `copy`: lancia un processo e lo aspetta, e questo è il thread finestra.
    clipboard.copyAsync(t);
    app_state.gpa.free(t);
    app_state.shared.mutex.lockUncancelable(app_state.io);
    gui_state_mod.setStatusMsgLocked(app_state, "Copiato", false, 1.8);
    app_state.shared.mutex.unlock(app_state.io);
}

/// Ctrl+F: apre la barra di ricerca, dove il contenuto si può cercare.
fn openSearch(app_state: *GuiAppState) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    if (!search_bar.isSearchableLocked(app_state)) return;
    app_state.shared.help = false;
    app_state.shared.info = false;
    gui_state_mod.closePageJumpLocked(app_state);
    search_bar.openLocked(app_state);
}

/// Consegna al menu del tasto destro un evento; true se era suo.
fn menuOutcome(app_state: *GuiAppState, win: *zrame.Window, out: context_menu.Outcome) bool {
    switch (out) {
        .pass => return false,
        .consumed => {},
        .run => |action| switch (action) {
            .copy => copyContent(app_state),
            .select_all => selectAllText(app_state),
            .find => openSearch(app_state),
            .minimize => win.inner.setMinimized(),
            .maximize => if (comptime context_menu.has_maximize) win.inner.toggleMaximized(),
            .fullscreen => win.toggleFullscreen(),
            .close => win.close(),
        },
    }
    return true;
}

fn menuMouse(app_state: *GuiAppState, win: *zrame.Window, event: zrame.MouseEvent) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const menu = &app_state.shared.menu;
    const was_open = menu.open;
    const was_hover = menu.hover;
    const out = menu.onMouse(event, app_state.last_x, app_state.last_y);
    if (menu.open != was_open or menu.hover != was_hover) app_state.shared.file_changed = true;
    if (was_open and event.kind == .motion) {
        app_state.last_x = event.x;
        app_state.last_y = event.y;
    }
    app_state.shared.mutex.unlock(app_state.io);
    return menuOutcome(app_state, win, out);
}

fn menuKey(app_state: *GuiAppState, win: *zrame.Window, key: u32) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const was_open = app_state.shared.menu.open;
    const out = app_state.shared.menu.onKey(key);
    if (was_open) app_state.shared.file_changed = true;
    app_state.shared.mutex.unlock(app_state.io);
    return menuOutcome(app_state, win, out);
}

/// Il tasto destro tenuto premuto: oltre una piccola soglia sposta la finestra, lasciato
/// da fermo apre il menu. Ritorna true se l'evento era suo.
fn rightPressMouse(app_state: *GuiAppState, win: *zrame.Window, event: zrame.MouseEvent) bool {
    const at = app_state.right_press orelse return false;
    switch (event.kind) {
        .motion => {
            const dx = event.x - at[0];
            const dy = event.y - at[1];
            if (dx * dx + dy * dy > 25.0) {
                app_state.right_press = null;
                win.beginMove();
            }
            return true;
        },
        .release => {
            if (event.button != 0x111) return false;
            app_state.right_press = null;
            app_state.shared.mutex.lockUncancelable(app_state.io);
            defer app_state.shared.mutex.unlock(app_state.io);
            const sh = &app_state.shared;
            if (sh.loading or sh.help or sh.info or sh.update.card_open or sh.print.phase != .none) return true;
            const is_sel_text = sh.is_text and selectableRowCount(app_state) > 0;
            const sel = sh.sel_active and (sh.sel_a[0] != sh.sel_b[0] or sh.sel_a[1] != sh.sel_b[1]);
            const video = app_state.video.isActive();
            sh.menu.show(at[0], at[1], .{
                // Gli stessi casi di `copyContent`.
                .copy_label = if (is_sel_text)
                    (if (sel) "Copia" else "Copia tutto")
                else if (sh.source.streamTitle().len > 0)
                    "Copia link"
                else if (sh.decoded == .image and !video and !sh.source.isMessage())
                    (if (isPdfPath(sh.current_file_path)) "Copia pagina" else "Copia immagine")
                else
                    "Copia percorso",
                .select_all = is_sel_text,
                .find = search_bar.isSearchableLocked(app_state),
                .maximized = win.maximized,
                .fullscreen = win.fullscreen,
            });
            sh.md_hover_link = null;
            sh.file_changed = true;
            return true;
        },
        .leave => {
            app_state.right_press = null;
            return false;
        },
        .press, .scroll => return false,
    }
}

const Popup = enum { help, info };

/// Apre il popup chiesto (chiudendo l'altro) o lo chiude se è già aperto.
fn togglePopup(app_state: *GuiAppState, which: Popup) void {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const sh = &app_state.shared;
    const was = if (which == .help) sh.help else sh.info;
    sh.help = which == .help and !was;
    sh.info = which == .info and !was;
    // Forza la ricostruzione della scheda: il file può essere cambiato su disco.
    if (sh.info) sh.info_card.seq = 0;
    sh.file_changed = true;
}

/// Chiude il popup aperto; false se non ce n'era uno.
fn closePopup(app_state: *GuiAppState) bool {
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const sh = &app_state.shared;
    if (!sh.help and !sh.info) return false;
    sh.help = false;
    sh.info = false;
    sh.file_changed = true;
    return true;
}

fn stripFragment(path: []const u8) []const u8 {
    // Il frammento `#…` dei PDF è la pagina; dentro un archivio è la voce, e lì il
    // percorso utile resta quello dell'archivio.
    return decoder_mod.stripFragment(path);
}

/// La rotella (`.scroll` di `on_mouse`): `value` in unità d'asse Wayland, positivo =
/// scorri in giù / a destra.
/// Pixel per unità d'asse: il passo della rotella di zicro, uguale in tutto lo stack.
const wheel_px = zicro.scroll.wheel_gain;

fn handleScroll(app_state: *GuiAppState, win: *zrame.Window, axis: u32, value: f32) void {
    // Overlay YouTube aperto: la rotella sfoglia la griglia dei risultati.
    if (yt_search.handleWheel(app_state, win, axis, value)) return;
    // Esploratore file aperto: la rotella sfoglia la griglia delle voci.
    if (file_explorer.handleWheel(app_state, win, axis, value)) return;
    // Schermata iniziale aperta: la rotella scorre i recenti.
    if (home_mod.handleWheel(app_state, axis, value)) return;
    // Snapshot sotto lock (stesso pattern di `is_pdf` nel key handler):
    // `is_text` è riscritto da `applyDecoded` sui thread loader.
    app_state.shared.mutex.lockUncancelable(app_state.io);
    const is_text = app_state.shared.is_text;
    app_state.shared.mutex.unlock(app_state.io);
    if (axis == 1) {
        // Asse orizzontale (trackpad/tilt-wheel): scorre le tabelle larghe.
        if (is_text) {
            const val = value;
            scrollTextX(app_state, val * wheel_px);
        }
        return;
    }
    if (axis == 0) {
        const val = value;
        if (is_text) {
            // Shift+rotella = scroll orizzontale (per chi non ha rotella orizzontale).
            if (app_state.shift_down) {
                scrollTextX(app_state, val * wheel_px);
                return;
            }
            // Documento: la rotella scorre (lo zoom testo resta su +/-)
            scrollText(app_state, val * wheel_px);
            return;
        }
        // PDF: la rotella scorre la pagina e sfoglia ai bordi; lo zoom è su Ctrl.
        if (!app_state.ctrl_down and isPdfNow(app_state)) {
            wheelPdf(app_state, win, val > 0, @abs(val) * wheel_px);
            return;
        }
        // Rotella = zoom immagini/mesh VERSO IL CURSORE (ultima posizione nota).
        if (val < 0) {
            zoomView(app_state, win, 1.1, app_state.last_x, app_state.last_y);
        } else if (val > 0) {
            zoomView(app_state, win, 1.0 / 1.1, app_state.last_x, app_state.last_y);
        }
    }
}

/// Pressione del sinistro sui pulsanti a schermo. true se ne ha preso uno.
fn pressChrome(app_state: *GuiAppState) bool {
    const x = app_state.last_x;
    const y = app_state.last_y;
    // Stampa (in alto a destra): apre la conferma, come Ctrl+P.
    if (print_mod.buttonHit(x, y)) {
        print_mod.request(app_state);
        return true;
    }
    // Nome del file (in alto a destra): «Mostra nella cartella» (#76).
    if (gui_state_mod.labelRectHit(x, y)) {
        startRevealCurrentFile(app_state);
        return true;
    }
    // Pillola aggiornamento (accanto al nome file, #90): apre la scheda.
    if (update_popup.pill_rect.hit(x, y)) {
        update_popup.openCard(app_state);
        return true;
    }
    // Indicatore di pagina PDF «N / Tot» (in basso a sinistra): apre il salto a
    // pagina; una pressione altrove lo chiude (#89).
    app_state.shared.mutex.lockUncancelable(app_state.io);
    defer app_state.shared.mutex.unlock(app_state.io);
    const sh = &app_state.shared;
    if (gui_state_mod.pdf_hud_rect.hit(x, y)) {
        if (sh.decoded == .image and sh.decoded.image.total_pages > 1 and isPdfPath(sh.current_file_path)) {
            sh.page_jump_open = true;
            sh.page_jump_len = 0;
            sh.pdf_hud_hover = false;
            sh.file_changed = true;
        }
        return true;
    }
    if (sh.page_jump_open) {
        gui_state_mod.closePageJumpLocked(app_state);
        gui_state_mod.showPdfPageHudLocked(app_state);
    }
    return false;
}

/// Ritorna true se zuer ha "consumato" l'evento: zrame allora salta le sue azioni
/// di default (spostamento/ridimensionamento finestra dal bordo, senza titlebar).
/// Così un click sulla scrollbar afferra il thumb invece di spostare la finestra.
pub fn mouseCallback(win: *zrame.Window, event: zrame.MouseEvent, user: ?*anyopaque) bool {
    const app_state: *GuiAppState = @ptrCast(@alignCast(user orelse return false));
    if (rightPressMouse(app_state, win, event)) return true;
    if (menuMouse(app_state, win, event)) return true;
    // Scheda aggiornamento o interruttore nel popup di aiuto (#90).
    if (update_popup.handleMouse(app_state, event)) return true;
    if (event.kind == .scroll) {
        if (event.scroll_dx != 0) handleScroll(app_state, win, 1, event.scroll_dx) else handleScroll(app_state, win, 0, event.scroll_dy);
        return true;
    }
    // Overlay di ricerca YouTube aperto: il mouse è suo (hover seleziona la
    // card, click apre, click fuori dal pannello chiude). `handleMouse` ritorna
    // false solo a overlay chiuso o sul leave → si prosegue col flusso normale.
    if (yt_search.handleMouse(app_state, win, event)) return true;
    // Esploratore file aperto: hover seleziona; su una cartella click sinistro
    // entra e destro avvia l'anteprima; su un file qualsiasi tasto la apre.
    if (file_explorer.handleMouse(app_state, win, event)) return true;
    // Schermata iniziale aperta (#88): azioni rapide e recenti.
    switch (home_mod.handleMouse(app_state, win, event)) {
        .unhandled => {},
        .handled => return true,
        .open_yt => {
            openYtOverlay(app_state, false);
            return true;
        },
        .open_yt_swallow => {
            openYtOverlay(app_state, true);
            return true;
        },
    }
    // Barra di ricerca aperta: consuma clic, doppio clic e trascinamento nel
    // proprio rettangolo (posiziona cursore / seleziona nel campo); rotella e
    // tasto destro continuano ad agire su documento e finestra.
    if (search_bar.handleMouse(app_state, event)) return true;
    // Gli eventi puntatore arrivano da zrame già in coordinate del frame presentato
    // (vedi `zrame.MouseEvent`): lo stesso spazio in cui zuer disegna, quindi tutti gli
    // hit-test qui sotto (scrollbar, selezione testo, tab bar, controlli video) usano
    // le coordinate così come sono.
    switch (event.kind) {
        .press, .release => {
            // 0x110 = BTN_LEFT (click sinistro), 0x111 = BTN_RIGHT (click destro)
            if (event.button != 0x110 and event.button != 0x111) return false;
            const down = (event.kind == .press);
            // Tasto destro tenuto premuto: trascina la finestra da qualunque punto.
            // Senza bordi né barra del titolo è l'unico modo comodo su macOS/Windows
            // (su Linux resta anche Meta+trascina del compositore). Il sinistro
            // continua a fare pan/selezione/controlli; gli overlay (esploratore,
            // ricerca YouTube) hanno già consumato il loro destro qui sopra.
            if (event.button == 0x111) {
                if (!down) return true;
                // Un clic fermo apre il menu: si decide al primo movimento o al
                // rilascio (`rightPressMouse`).
                app_state.right_press = .{ app_state.last_x, app_state.last_y };
                return true;
            }
            // Pulsanti a schermo (stampa, nome del file, pagina PDF): agiscono alla
            // pressione e si prendono anche il rilascio, ma solo il proprio
            // (`chrome_press`): niente selezione o pan sotto un clic.
            if (down) {
                app_state.chrome_press = pressChrome(app_state);
                if (app_state.chrome_press) return true;
            } else if (app_state.chrome_press) {
                app_state.chrome_press = false;
                return true;
            }
            // Snapshot dei flag di tipo e stato video sotto lock.
            app_state.shared.mutex.lockUncancelable(app_state.io);
            const is_text = app_state.shared.is_text;
            const is_mesh = app_state.shared.is_mesh;
            const is_table = app_state.shared.is_table;
            const video_active = app_state.video.isActive();
            app_state.shared.mutex.unlock(app_state.io);
            // Doppio-click sinistro: video → fullscreen; immagine → fit ↔ 100% (verso
            // il cursore). Standard e comodo. Rilevato a orologio (gli eventi button
            // di zrame non portano timestamp).
            var is_dbl = false;
            if (down and event.button == 0x110) {
                const now = nowMs();
                const cxp = app_state.last_x;
                const cyp = app_state.last_y;
                const near = (cxp - last_click_x) * (cxp - last_click_x) + (cyp - last_click_y) * (cyp - last_click_y) < 36.0;
                const dbl = (now - last_click_ms) < 350 and near;
                is_dbl = dbl;
                last_click_ms = now;
                last_click_x = cxp;
                last_click_y = cyp;
                if (dbl) {
                    if (video_active) {
                        win.toggleFullscreen();
                        return true;
                    } else if (!is_text and !is_mesh) {
                        const cpx = win.contentPx();
                        toggleFitActual(app_state, cxp, cyp, cpx.w, cpx.h);
                        return true;
                    }
                }
            }
            // Video: controlli overlay. Click sinistro su play/pausa o timeline;
            // il rilascio termina lo scrubbing. Click sul corpo → non consumato
            // (zrame muove/ridimensiona la finestra come al solito).
            if (video_active and event.button == 0x110) {
                const vid = &app_state.video;
                // Tutto nella STESSA sezione critica: static_w/h (per il fit-rect)
                // sono riscritti dal worker (`advanceVideo`) e dai thread loader,
                // e lo stato del player (scrubbing/playing/seek_to) è condiviso
                // col worker — l'hit-test deve vedere dimensioni coerenti.
                app_state.shared.mutex.lockUncancelable(app_state.io);
                // Il buffer video presentato È il fit-rect (zrame lo centra nel vetro e
                // consegna il mouse già nel suo spazio): serve solo la sua dimensione.
                const cpx = win.contentPx();
                const fr = videomod.videoFitRect(cpx.w, cpx.h, app_state.shared.static_w, app_state.shared.static_h);
                const vx = app_state.last_x;
                const vy = app_state.last_y;
                if (!down) {
                    if (vid.scrubbing) {
                        vid.scrubbing = false;
                        vid.idle_s = 0;
                        app_state.shared.mutex.unlock(app_state.io);
                        return true;
                    }
                    app_state.shared.mutex.unlock(app_state.io);
                } else switch (videomod.videoControlsHit(fr.w, fr.h, vx, vy)) {
                    .toggle => {
                        vid.playing = !vid.playing;
                        vid.idle_s = 0;
                        app_state.shared.mutex.unlock(app_state.io);
                        return true;
                    },
                    .timeline => {
                        vid.scrubbing = true;
                        vid.seek_to = videomod.videoTimelineFrac(fr.w, fr.h, vx) * (if (vid.dur_s > 0) vid.dur_s else 0);
                        vid.idle_s = 0;
                        app_state.shared.mutex.unlock(app_state.io);
                        return true;
                    },
                    .none => app_state.shared.mutex.unlock(app_state.io),
                }
            }
            if (!down) {
                const link_down = app_state.md_link_down_id;
                const link_dragged = app_state.md_link_dragged;
                const dx_click = app_state.last_x - app_state.md_link_down_x;
                const dy_click = app_state.last_y - app_state.md_link_down_y;
                const click_dist2 = dx_click * dx_click + dy_click * dy_click;
                app_state.md_link_down_id = null;
                app_state.md_link_dragged = false;

                var activate_url: ?[]u8 = null;
                var activate_cur_path: ?[]u8 = null;
                var activate_sy: f32 = 0;
                var activate_sx: f32 = 0;
                const cpx = win.contentPx();

                app_state.shared.mutex.lockUncancelable(app_state.io);
                _ = app_state.shared.sc.onButtonUp();
                app_state.shared.sel_selecting = false;
                if (link_down != null and !link_dragged and click_dist2 <= 25.0) {
                    const up_id = mdLinkAtWindowLocked(app_state, cpx.w, cpx.h, app_state.last_x, app_state.last_y);
                    if (up_id == link_down) {
                        if (app_state.shared.text_doc) |*doc| {
                            if (doc.md) |*mdv| {
                                if (link_down.? < mdv.doc.links.len) {
                                    activate_url = app_state.gpa.dupe(u8, mdv.doc.links[link_down.?].url) catch null;
                                    activate_cur_path = app_state.gpa.dupe(u8, app_state.shared.current_file_path) catch null;
                                    activate_sy = app_state.shared.scroll_y;
                                    activate_sx = app_state.shared.scroll_x;
                                }
                            }
                        }
                        app_state.shared.sel_active = false;
                        app_state.shared.file_changed = true;
                    }
                }
                // Click senza trascinamento (ancora == estremo) → deseleziona.
                if (app_state.shared.sel_a[0] == app_state.shared.sel_b[0] and app_state.shared.sel_a[1] == app_state.shared.sel_b[1]) {
                    app_state.shared.sel_active = false;
                    app_state.shared.file_changed = true;
                }
                app_state.dragging = false;
                app_state.shared.mutex.unlock(app_state.io);

                if (activate_url) |u| {
                    defer app_state.gpa.free(u);
                    const cp = activate_cur_path orelse "";
                    defer if (activate_cur_path) |p| app_state.gpa.free(p);
                    activateMdLink(app_state, u, cp, activate_sy, activate_sx, cpx.h);
                } else if (activate_cur_path) |p| {
                    app_state.gpa.free(p);
                }
                return true;
            }
            // Click sinistro sulla barra delle linguette (in fondo): cambia foglio.
            if (event.button == 0x110 and is_table) {
                const H = win.contentPx().h;
                // `tab_bar` (count/h/bounds) è riscritta per intero da `rasterizeText`
                // sul worker sotto `mutex`: va letta sotto lock, non a nudo.
                app_state.shared.mutex.lockUncancelable(app_state.io);
                const tb = &app_state.shared.tab_bar;
                const on_bar = tb.count > 0 and tb.h <= H and app_state.last_y >= @as(f32, @floatFromInt(H - tb.h));
                if (on_bar) {
                    const mx: u32 = @intFromFloat(@max(app_state.last_x, 0));
                    var idx: usize = 0;
                    while (idx < tb.count and mx >= tb.bounds[idx]) : (idx += 1) {}
                    // Percorso da (ri)aprire quando il foglio scelto non è ancora
                    // stato decodificato; null = niente da caricare.
                    var lazy_req: ?[]u8 = null;
                    if (idx < tb.count and app_state.shared.decoded == .workbook) {
                        const wb = &app_state.shared.decoded.workbook;
                        if (idx < wb.sheets.len and wb.active != idx) {
                            const sheet = wb.sheets[idx];
                            if (sheet.data.headers.len == 0 and sheet.data.rows.len == 0) {
                                // Foglio ancora senza dati: il plugin office decodifica
                                // per intero solo quello attivo e degli altri tiene il
                                // solo nome (per la linguetta). Si chiede al loader
                                // asincrono il documento col frammento del foglio,
                                // `percorso.xlsx#sheet=N` (N 1-based), con lo stesso
                                // meccanismo del cambio pagina dei PDF: `applyDecoded`
                                // tratta come STESSO documento i percorsi che
                                // differiscono solo per il frammento, e l'host rilegge
                                // di lì il foglio attivo.
                                const cur = app_state.shared.current_file_path;
                                const base = decoder_mod.stripFragment(cur);
                                lazy_req = std.fmt.allocPrint(app_state.gpa, "{s}#sheet={d}", .{ base, idx + 1 }) catch null;
                            } else {
                                // Foglio già in memoria (tipicamente il primo): cambio
                                // immediato, nessuna ridecodifica.
                                wb.active = idx;
                                // Nuovo foglio: riparti dall'alto/sinistra e ri-rasterizza.
                                app_state.shared.scroll_y = 0;
                                app_state.shared.scroll_x = 0;
                                resetScroll(&app_state.shared.sc);
                                app_state.shared.load_seq +%= 1;
                                gui_state_mod.setTruncationReasonLocked(app_state, wb.truncationReason());
                                app_state.shared.file_changed = true;
                                if (app_state.shared.search.open) search_bar.startSearchLocked(app_state, .from_viewport);
                            }
                        }
                    }
                    app_state.shared.mutex.unlock(app_state.io);
                    // Fuori dal lock: `postLoad` riacquisisce lo stesso mutex.
                    if (lazy_req) |req| {
                        defer app_state.gpa.free(req);
                        nav.postLoad(app_state, req);
                    }
                    return true; // click sulla barra consumato (niente selezione)
                }
                app_state.shared.mutex.unlock(app_state.io);
            }
            // Click sinistro: prima offri la pressione alla scrollbar (afferra il
            // thumb o salta sotto il cursore); se la consuma, niente selezione/drag.
            if (event.button == 0x110) {
                app_state.shared.mutex.lockUncancelable(app_state.io);
                const grabbed = app_state.shared.sc.onButtonDown(app_state.last_x, app_state.last_y);
                if (grabbed) app_state.shared.file_changed = true;
                app_state.shared.mutex.unlock(app_state.io);
                if (grabbed) return true;
            }
            // Pressione sinistra sul testo: avvia la selezione — ma non troppo vicino al
            // bordo, dove (se il thumb non ha già afferrato sopra) lasciamo a zrame il
            // ridimensionamento della finestra. Senza questo, ogni click sul contenuto
            // consuma l'evento e la finestra risulta "fissa".
            if (event.button == 0x110 and is_text) {
                const cpx = win.contentPx();
                const W = cpx.w;
                const H = cpx.h;
                const eb: f32 = 8.0; // banda resize di zrame (resizeEdgeAt)
                const rx = app_state.last_x;
                const ry = app_state.last_y;
                const near_edge = rx < eb or ry < eb or
                    rx > @as(f32, @floatFromInt(W)) - eb or
                    ry > @as(f32, @floatFromInt(H)) - eb;
                if (near_edge) {
                    app_state.dragging = down;
                    return false; // bordo libero: zrame ridimensiona
                }
                app_state.shared.mutex.lockUncancelable(app_state.io);
                if (selectableRowCount(app_state) > 0) {
                    // Registra l'eventuale link Markdown sotto la pressione: un
                    // rilascio sullo stesso link senza trascinamento lo apre, mentre
                    // un trascinamento continua a selezionare testo normalmente.
                    app_state.md_link_down_id = if (!is_dbl) mdLinkAtWindowLocked(app_state, W, H, app_state.last_x, app_state.last_y) else null;
                    app_state.md_link_down_x = app_state.last_x;
                    app_state.md_link_down_y = app_state.last_y;
                    app_state.md_link_dragged = false;

                    const hit = textHit(app_state, W, H, app_state.last_x, app_state.last_y);
                    app_state.shared.sel_a = hit;
                    app_state.shared.sel_b = hit;
                    app_state.shared.sel_active = true;
                    app_state.shared.sel_selecting = true;
                    // Selezionare nel documento col mouse toglie la selezione
                    // nel campo ricerca così l'ultima fatta vince su Ctrl+C.
                    if (app_state.shared.search.open) app_state.shared.search.query.anchor = null;
                    app_state.shared.file_changed = true;
                    app_state.shared.mutex.unlock(app_state.io);
                    return true;
                }
                app_state.shared.mutex.unlock(app_state.io);
            }
            app_state.dragging = down;
            // Non consumato: click nel contenuto senza elemento interattivo — lascia a
            // zrame l'eventuale move/resize dal bordo (comportamento di default).
            return false;
        },
        .motion => {
            // Un solo lock iniziale: gestisce il ramo video (se attivo), altrimenti
            // aggiorna scrollbar/hover e campiona `sel_selecting` in modo atomico
            // senza letture a nudo di `Shared` o `video`.
            app_state.shared.mutex.lockUncancelable(app_state.io);
            if (app_state.video.isActive()) {
                const vid = &app_state.video;
                vid.idle_s = 0;
                app_state.shared.ui_idle_s = 0;
                const scrub = vid.scrubbing;
                if (scrub) {
                    const cpx = win.contentPx();
                    const fr = videomod.videoFitRect(cpx.w, cpx.h, app_state.shared.static_w, app_state.shared.static_h);
                    vid.seek_to = videomod.videoTimelineFrac(fr.w, fr.h, event.x) * (if (vid.dur_s > 0) vid.dur_s else 0);
                }
                app_state.shared.mutex.unlock(app_state.io);
                app_state.last_x = event.x;
                app_state.last_y = event.y;
                return scrub;
            }
            // La scrollbar vede sempre il movimento: aggiorna hover/thumb e, se sta
            // trascinando il cursore, muove l'offset. Se lo consuma (sopra la barra o
            // in drag), non facciamo selezione/pan.
            app_state.shared.ui_idle_s = 0; // mostra l'etichetta nome file
            app_state.shared.mouse_x = event.x;
            app_state.shared.mouse_y = event.y;
            if (app_state.md_link_down_id != null and !app_state.md_link_dragged) {
                const dxm = event.x - app_state.md_link_down_x;
                const dym = event.y - app_state.md_link_down_y;
                if (dxm * dxm + dym * dym > 25.0) app_state.md_link_dragged = true;
            }
            print_mod.onMotion(&app_state.shared, event.x, event.y);
            const l_hov = gui_state_mod.labelRectHit(event.x, event.y);
            if (l_hov != app_state.shared.label_hover) {
                app_state.shared.label_hover = l_hov;
                app_state.shared.file_changed = true;
            }
            const t_hov = gui_state_mod.trunc_badge_rect.hit(event.x, event.y);
            if (t_hov != app_state.shared.trunc_hover) {
                app_state.shared.trunc_hover = t_hov;
                app_state.shared.file_changed = true;
            }
            const u_hov = update_popup.pill_rect.hit(event.x, event.y);
            if (u_hov != app_state.shared.update.pill_hover) {
                app_state.shared.update.pill_hover = u_hov;
                app_state.shared.file_changed = true;
            }
            const p_hov = gui_state_mod.pdf_hud_rect.hit(event.x, event.y);
            if (p_hov != app_state.shared.pdf_hud_hover) {
                app_state.shared.pdf_hud_hover = p_hov;
                app_state.shared.file_changed = true;
            }
            // Su un PDF multipagina, muovere il puntatore rivela l'indicatore
            // cliccabile «N / Tot» (senza disturbare un HUD più recente né
            // forzare ridisegni inutili se è già visibile a opacità 1).
            if (!app_state.shared.page_jump_open and app_state.shared.decoded == .image and
                app_state.shared.decoded.image.total_pages > 1 and isPdfPath(app_state.shared.current_file_path))
            {
                if (app_state.shared.hud_kind == .none) {
                    gui_state_mod.showPdfPageHudLocked(app_state);
                } else if (app_state.shared.hud_kind == .pdf_page) {
                    const was_fading = app_state.shared.link_msg_s < hud_mod.fade_s;
                    app_state.shared.link_msg_s = hud_mod.pdf_page_dur_s;
                    if (was_fading) app_state.shared.file_changed = true;
                }
            }
            const sc_consumed = app_state.shared.sc.onMotion(event.x, event.y);
            if (sc_consumed) app_state.shared.file_changed = true;
            var sel_selecting = app_state.shared.sel_selecting;
            if (!sc_consumed and sel_selecting) {
                const cpx = win.contentPx();
                app_state.shared.sel_b = textHit(app_state, cpx.w, cpx.h, event.x, event.y);
                app_state.shared.file_changed = true;
            } else if (app_state.shared.is_text) {
                const cpx = win.contentPx();
                const new_hover = if (sc_consumed) null else mdLinkAtWindowLocked(app_state, cpx.w, cpx.h, event.x, event.y);
                if (new_hover != app_state.shared.md_hover_link) {
                    app_state.shared.md_hover_link = new_hover;
                    if (new_hover != null) gui_state_mod.clearLinkMsgLocked(app_state);
                    app_state.shared.file_changed = true;
                }
            }
            app_state.shared.mutex.unlock(app_state.io);
            if (sc_consumed) {
                app_state.last_x = event.x;
                app_state.last_y = event.y;
                return true;
            }
            if (!sel_selecting and app_state.dragging) {
                const dx = event.x - app_state.last_x;
                const dy = event.y - app_state.last_y;
                // Flag di tipo e camera sotto lo stesso mutex del pan: yaw/pitch
                // sono letti dal renderWorker e AZZERATI dal commit sotto `mutex`.
                app_state.shared.mutex.lockUncancelable(app_state.io);
                sel_selecting = app_state.shared.sel_selecting;
                if (app_state.shared.is_mesh) {
                    app_state.shared.yaw += dx * 0.01;
                    app_state.shared.pitch += dy * 0.01;
                    app_state.shared.mutex.unlock(app_state.io);
                } else if (app_state.shared.is_text) {
                    // Fallback (testo senza righe selezionabili, es. percorso GPU):
                    // il trascinamento scorre il documento. `scrollTo` riprende il
                    // lock da sé: rilascialo prima, con lo scroll_y già campionato.
                    const sy = app_state.shared.scroll_y;
                    app_state.shared.mutex.unlock(app_state.io);
                    scrollTo(app_state, sy - dy);
                } else {
                    app_state.shared.pan_x += dx;
                    app_state.shared.pan_y += dy;
                    app_state.shared.file_changed = true;
                    app_state.shared.mutex.unlock(app_state.io);
                }
            }
            app_state.last_x = event.x;
            app_state.last_y = event.y;
            // Consuma il movimento mentre selezioni/trascini, così zrame non mostra il
            // cursore di resize sul bordo durante l'interazione.
            return sel_selecting or app_state.dragging;
        },
        .scroll => return true, // gestito in cima
        .leave => {
            // Puntatore fuori dalla finestra: spegni l'hover della scrollbar (fade)
            // e dimentica l'ultima posizione così un click successivo non parte da
            // coordinate stantie.
            app_state.shared.mutex.lockUncancelable(app_state.io);
            app_state.shared.sc.onLeave();
            app_state.shared.mouse_x = -1;
            app_state.shared.mouse_y = -1;
            app_state.shared.md_hover_link = null;
            app_state.shared.label_hover = false;
            app_state.shared.trunc_hover = false;
            app_state.shared.update.pill_hover = false;
            app_state.shared.pdf_hud_hover = false;
            app_state.shared.file_changed = true;
            app_state.shared.mutex.unlock(app_state.io);
            app_state.md_link_down_id = null;
            app_state.md_link_dragged = false;
            app_state.last_x = -1;
            app_state.last_y = -1;
            return false;
        },
    }
}

/// Avvia su un thread dedicato la copia negli appunti dell'immagine o pagina PDF
/// corrente come PNG a piena risoluzione (con rotazione e alpha conservati, #76).
/// Se a schermo è ancora presente l'anteprima provvisoria (`decoded_is_coarse`),
/// attende il completamento del decode pieno (o decodifica direttamente il file
/// chiesto se nel frattempo l'utente cambia file).
fn startCopyImage(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    const sh = &state.shared;
    if (sh.decoded != .image or sh.source.isMessage()) {
        state.shared.mutex.unlock(state.io);
        return;
    }
    const rot = sh.rotation;
    if (sh.decoded_is_coarse) {
        const path = state.gpa.dupe(u8, sh.current_file_path) catch {
            state.shared.mutex.unlock(state.io);
            return;
        };
        gui_state_mod.setStatusMsgLocked(state, "Attesa immagine completa…", false, 3.0);
        state.shared.mutex.unlock(state.io);
        clipboard.beginCopy();
        const t = std.Thread.spawn(.{}, copyCoarseImageWorker, .{ state, path, rot }) catch {
            clipboard.endCopy();
            state.gpa.free(path);
            return;
        };
        t.detach();
        return;
    }
    const w: usize = sh.static_w;
    const h: usize = sh.static_h;
    const has_alpha = sh.static_has_alpha;
    const is_pdf = isPdfPath(sh.current_file_path);
    const orig_w: usize = if (sh.orig_w > 0) sh.orig_w else w;
    const orig_h: usize = if (sh.orig_h > 0) sh.orig_h else h;
    // Immagine oltre 4096 px (ridotta in vista): copia la risoluzione piena
    // dal file sorgente, entro il tetto di 64 megapixel (#73).
    if (!is_pdf and !sh.anim_active and sh.source == .file and (orig_w > w or orig_h > h)) {
        const orig_px = std.math.mul(usize, orig_w, orig_h) catch {
            gui_state_mod.setStatusMsgLocked(state, "Immagine troppo grande per gli appunti (max 64 MP)", true, 3.5);
            state.shared.mutex.unlock(state.io);
            return;
        };
        if (orig_px > png_encode.max_copy_pixels) {
            gui_state_mod.setStatusMsgLocked(state, "Immagine troppo grande per gli appunti (max 64 MP)", true, 3.5);
            state.shared.mutex.unlock(state.io);
            return;
        }
        const path = state.gpa.dupe(u8, sh.current_file_path) catch {
            state.shared.mutex.unlock(state.io);
            return;
        };
        const max_dim: u32 = @intCast(@max(orig_w, orig_h));
        gui_state_mod.setStatusMsgLocked(state, "Copia a piena risoluzione…", false, 3.0);
        state.shared.mutex.unlock(state.io);
        clipboard.beginCopy();
        const t = std.Thread.spawn(.{}, copyFullResImageWorker, .{ state, path, rot, max_dim }) catch {
            clipboard.endCopy();
            state.gpa.free(path);
            return;
        };
        t.detach();
        return;
    }
    const pixels = std.math.mul(usize, w, h) catch {
        gui_state_mod.setStatusMsgLocked(state, "Immagine troppo grande per gli appunti (max 64 MP)", true, 3.5);
        state.shared.mutex.unlock(state.io);
        return;
    };
    if (w == 0 or h == 0 or sh.static_rgba.len < pixels * 4) {
        state.shared.mutex.unlock(state.io);
        return;
    }
    if (pixels > png_encode.max_copy_pixels) {
        gui_state_mod.setStatusMsgLocked(state, "Immagine troppo grande per gli appunti (max 64 MP)", true, 3.5);
        state.shared.mutex.unlock(state.io);
        return;
    }
    const snap = state.gpa.dupe(u8, sh.static_rgba[0 .. pixels * 4]) catch {
        gui_state_mod.setStatusMsgLocked(state, "Memoria insufficiente per copiare l'immagine", true, 3.5);
        state.shared.mutex.unlock(state.io);
        return;
    };
    state.shared.mutex.unlock(state.io);

    clipboard.beginCopy();
    const t = std.Thread.spawn(.{}, copyImageSnapWorker, .{ state, snap, w, h, rot, has_alpha }) catch {
        clipboard.endCopy();
        state.gpa.free(snap);
        return;
    };
    t.detach();
}

fn finishImageCopyMsg(state: *GuiAppState, outcome: clipboard.ImageCopyOutcome) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    switch (outcome) {
        .ok => gui_state_mod.setStatusMsgLocked(state, "Copiato", false, 2.0),
        .missing_wl_copy => gui_state_mod.setStatusMsgLocked(state, "wl-copy non trovato: installa wl-clipboard", true, 4.0),
        .missing_xclip => gui_state_mod.setStatusMsgLocked(state, "xclip non trovato: impossibile copiare l'immagine", true, 4.0),
        .failed => gui_state_mod.setStatusMsgLocked(state, "Copia immagine fallita", true, 3.5),
    }
}

fn encodeAndCopyRgba(state: *GuiAppState, rgba: []const u8, w: usize, h: usize, rot: u2, has_alpha: bool) void {
    const gpa = state.gpa;
    const png = png_encode.encodeRgbaRotated(gpa, rgba, w, h, rot, has_alpha) catch |e| {
        state.shared.mutex.lockUncancelable(state.io);
        const msg = if (e == error.ImageTooLarge)
            "Immagine troppo grande per gli appunti (max 64 MP)"
        else
            "Codifica PNG fallita";
        gui_state_mod.setStatusMsgLocked(state, msg, true, 3.5);
        state.shared.mutex.unlock(state.io);
        return;
    };
    defer gpa.free(png);

    const dib: ?[]u8 = if (comptime builtin.os.tag == .windows)
        png_encode.encodeDibRotated(gpa, rgba, w, h, rot) catch null
    else
        null;
    defer if (dib) |d| gpa.free(d);

    const res = clipboard.copyPng(png, dib);
    finishImageCopyMsg(state, res);
}

fn copyImageSnapWorker(state: *GuiAppState, snap: []u8, w: usize, h: usize, rot: u2, has_alpha: bool) void {
    defer clipboard.endCopy();
    defer state.gpa.free(snap);
    encodeAndCopyRgba(state, snap, w, h, rot, has_alpha);
}

fn copyFullResImageWorker(state: *GuiAppState, req_path: []u8, rot: u2, max_dim: u32) void {
    defer clipboard.endCopy();
    defer state.gpa.free(req_path);
    const gpa = state.gpa;
    if (decoder_mod.decodeHiRes(req_path, state.io, gpa, max_dim)) |dec_val| {
        var dec = dec_val;
        defer dec.deinit(gpa);
        if (dec == .image) {
            const img = dec.image;
            const px = std.math.mul(usize, img.width, img.height) catch 0;
            if (px > 0 and px <= png_encode.max_copy_pixels and img.pixels.len >= px * 4) {
                encodeAndCopyRgba(state, img.pixels[0 .. px * 4], img.width, img.height, rot, img.has_alpha);
                return;
            }
        }
    }
    state.shared.mutex.lockUncancelable(state.io);
    gui_state_mod.setStatusMsgLocked(state, "Impossibile decodificare a piena risoluzione", true, 3.0);
    state.shared.mutex.unlock(state.io);
}

fn copyCoarseImageWorker(state: *GuiAppState, req_path: []u8, rot: u2) void {
    defer clipboard.endCopy();
    defer state.gpa.free(req_path);
    const gpa = state.gpa;

    // Attende al più 15 s che l'immagine piena arrivi in `shared`; se nel
    // frattempo l'utente ha cambiato file, passa subito al decode diretto del
    // percorso chiesto così si copia comunque l'immagine originale.
    var waited_ms: u32 = 0;
    while (waited_ms < 15_000) : (waited_ms += 25) {
        state.shared.mutex.lockUncancelable(state.io);
        const same = std.mem.eql(u8, state.shared.current_file_path, req_path);
        if (!same) {
            state.shared.mutex.unlock(state.io);
            break;
        }
        if (state.shared.decoded == .image and !state.shared.decoded_is_coarse and !state.shared.loading) {
            const w: usize = state.shared.static_w;
            const h: usize = state.shared.static_h;
            const has_alpha = state.shared.static_has_alpha;
            const pixels = std.math.mul(usize, w, h) catch 0;
            if (pixels > png_encode.max_copy_pixels) {
                gui_state_mod.setStatusMsgLocked(state, "Immagine troppo grande per gli appunti (max 64 MP)", true, 3.5);
                state.shared.mutex.unlock(state.io);
                return;
            }
            if (pixels > 0 and state.shared.static_rgba.len >= pixels * 4) {
                const snap = gpa.dupe(u8, state.shared.static_rgba[0 .. pixels * 4]) catch {
                    gui_state_mod.setStatusMsgLocked(state, "Memoria insufficiente per copiare l'immagine", true, 3.5);
                    state.shared.mutex.unlock(state.io);
                    return;
                };
                state.shared.mutex.unlock(state.io);
                defer gpa.free(snap);
                encodeAndCopyRgba(state, snap, w, h, rot, has_alpha);
                return;
            }
        }
        state.shared.mutex.unlock(state.io);
        state.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }

    // Fallback: il file è cambiato o l'attesa è scaduta → decodifica a piena
    // risoluzione il percorso richiesto fuori da `shared.mutex`.
    var d = decoder_mod.decode(req_path, state.io, gpa);
    defer d.deinit(gpa);
    if (d != .image or d.image.width == 0 or d.image.height == 0) {
        finishImageCopyMsg(state, .failed);
        return;
    }
    encodeAndCopyRgba(state, d.image.pixels, d.image.width, d.image.height, rot, d.image.has_alpha);
}

/// Avvia «Mostra nella cartella» (#76) sul file corrente su un thread separato.
/// No-op per stream YouTube o messaggi d'errore; per voci d'archivio apre
/// l'archivio sul disco.
fn startRevealCurrentFile(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    const path: ?[]u8 = if (state.shared.source == .file and reveal.targetPathForReveal(state.shared.current_file_path) != null)
        state.gpa.dupe(u8, state.shared.current_file_path) catch null
    else
        null;
    state.shared.mutex.unlock(state.io);
    const p = path orelse return;
    const t = std.Thread.spawn(.{}, revealWorker, .{ state, p }) catch {
        state.gpa.free(p);
        return;
    };
    t.detach();
}

fn revealWorker(state: *GuiAppState, path: []u8) void {
    defer state.gpa.free(path);
    if (!reveal.revealFile(state.io, state.gpa, path)) {
        state.shared.mutex.lockUncancelable(state.io);
        gui_state_mod.setStatusMsgLocked(state, "Impossibile aprire la cartella", true, 3.0);
        state.shared.mutex.unlock(state.io);
    }
}

/// Offset di byte del `col`-esimo codepoint in una riga UTF-8 (o fine stringa).
fn byteAtCol(s: []const u8, col: i32) usize {
    if (col <= 0) return 0;
    var n: i32 = 0;
    var i: usize = 0;
    while (i < s.len and n < col) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(@as(usize, seq), s.len - i);
        n += 1;
    }
    return i;
}

/// Costruisce il testo selezionato (righe unite da '\n'). Con `state.shared.mutex`
/// acquisito. Se non c'è selezione attiva o la selezione è di ampiezza zero, restituisce
/// l'intero documento. Ritorna null se il file è vuoto. Il chiamante libera il buffer.
fn buildSelectedText(state: *GuiAppState, gpa: std.mem.Allocator) ?[]u8 {
    const nrows = selectableRowCount(state);
    if (nrows == 0) return null;
    var a: [2]i32 = undefined;
    var b: [2]i32 = undefined;
    var use_all = !state.shared.sel_active;
    if (state.shared.sel_active) {
        a = state.shared.sel_a;
        b = state.shared.sel_b;
        if (a[0] > b[0] or (a[0] == b[0] and a[1] > b[1])) {
            const t = a;
            a = b;
            b = t;
        }
        if (a[0] == b[0] and a[1] == b[1]) use_all = true;
    }
    if (use_all) {
        a = .{ 0, 0 };
        b = .{ nrows - 1, selectableRowCpLen(state, nrows - 1) };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const tbl: ?*const table_render.TableLayout = if (state.shared.text_doc) |*doc|
        (if (doc.table) |*tl| tl else null)
    else
        null;
    const lines = state.shared.text_lines.items;
    var row: i32 = std.math.clamp(a[0], 0, nrows - 1);
    while (row <= b[0] and row < nrows) : (row += 1) {
        const llen = selectableRowCpLen(state, row);
        const c0 = std.math.clamp(if (row == a[0]) a[1] else 0, 0, llen);
        const c1 = std.math.clamp(if (row == b[0]) b[1] else llen, 0, llen);
        if (tbl) |tl| {
            tl.appendRowSlice(gpa, &out, @intCast(row), c0, c1) catch return null;
        } else {
            const line = lines[@intCast(row)];
            const bs = byteAtCol(line, c0);
            const be = byteAtCol(line, c1);
            if (be > bs) out.appendSlice(gpa, line[bs..be]) catch return null;
        }
        if (row < b[0]) out.append(gpa, '\n') catch return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

// ── Link cliccabili nei Markdown (#76) ───────────────────────────────────────

/// Indice del link Markdown sotto le coordinate finestra `(mx, my)`, rispettando
/// la precedenza di overlay, barra di ricerca, popup, stampa e scrollbar.
/// Da chiamare con `state.shared.mutex` acquisito.
fn mdLinkAtWindowLocked(state: *GuiAppState, W: u32, H: u32, mx: f32, my: f32) ?u32 {
    const sh = &state.shared;
    if (!sh.is_text or sh.loading) return null;
    if (mx < 0 or my < 0) return null;
    if (sh.fx.isActive() or sh.yt.isActive() or sh.help or sh.info or sh.print.phase != .none) return null;
    if (sh.search.open and sh.search.last_rect.hit(mx, my)) return null;
    if (print_mod.buttonHit(mx, my)) return null;
    if (sh.sc.dragging != null or sh.sc.over_bar[0] or sh.sc.over_bar[1]) return null;
    const doc = if (sh.text_doc) |*d| d else return null;
    if (doc.md == null) return null;
    const geom = compose.textBlitGeom(W, H, sh.static_w, sh.static_h, sh.scroll_y, sh.scroll_x, sh.text_layout_w, sh.text_center_min_w);
    const dx: f32 = @as(f32, @floatFromInt(geom.x_dst)) - @as(f32, @floatFromInt(geom.x_src));
    const oy: f32 = @floatFromInt(geom.off_y);
    return text_render.mdLinkAt(doc, mx - dx, my + oy);
}

fn openBrowserWorker(gpa: std.mem.Allocator, url: []u8) void {
    defer gpa.free(url);
    // Doppia guardia: a `openBrowser` (ShellExecute su Windows) non deve mai
    // arrivare nulla che non sia http, https o mailto.
    if (!md_link.isAllowedExternal(url)) return;
    _ = crash_report.openBrowser(gpa, url);
}

/// Esegue l'azione associata a un link Markdown cliccato (FUORI da `shared.mutex`).
fn activateMdLink(state: *GuiAppState, raw_url: []const u8, cur_path: []const u8, scroll_y: f32, scroll_x: f32, vp_h: u32) void {
    switch (md_link.classify(raw_url)) {
        .external => |ext_url| {
            const dup = state.gpa.dupe(u8, ext_url) catch return;
            const t = std.Thread.spawn(.{}, openBrowserWorker, .{ state.gpa, dup }) catch {
                state.gpa.free(dup);
                return;
            };
            t.detach();
        },
        .blocked => |reason| {
            state.shared.mutex.lockUncancelable(state.io);
            gui_state_mod.setLinkMsgLocked(state, reason.message());
            state.shared.mutex.unlock(state.io);
        },
        .anchor => |raw_frag| {
            const norm = md_link.normalizeAnchorAlloc(state.gpa, raw_frag) catch return;
            defer state.gpa.free(norm);
            state.shared.mutex.lockUncancelable(state.io);
            defer state.shared.mutex.unlock(state.io);
            const doc = if (state.shared.text_doc) |*d| d else return;
            const mdv = if (doc.md) |*m| m else return;
            if (md_layout.findAnchorY(&mdv.doc, norm)) |ay| {
                gui_state_mod.pushLinkHistoryLocked(state, cur_path, scroll_y, scroll_x);
                const max_y = @max(0.0, @as(f32, @floatFromInt(state.shared.static_h)) - @as(f32, @floatFromInt(vp_h)));
                state.shared.sc.offset[1] = std.math.clamp(@max(0.0, ay - 16.0), 0.0, max_y);
                state.shared.sc.vel[1] = 0;
                state.shared.sc.unprocessed[1] = 0;
                state.shared.file_changed = true;
            } else {
                gui_state_mod.setLinkMsgLocked(state, "Sezione non trovata");
            }
        },
        .local => |raw_local| {
            if (gui_state_mod.isInsideArchive(cur_path)) {
                state.shared.mutex.lockUncancelable(state.io);
                gui_state_mod.setLinkMsgLocked(state, "Link locali non supportati dentro un archivio");
                state.shared.mutex.unlock(state.io);
                return;
            }
            const base_dir = std.fs.path.dirname(cur_path) orelse ".";
            var target = md_link.resolveLocalTarget(state.io, state.gpa, base_dir, raw_local) catch {
                state.shared.mutex.lockUncancelable(state.io);
                gui_state_mod.setLinkMsgLocked(state, "Impossibile risolvere il percorso");
                state.shared.mutex.unlock(state.io);
                return;
            };
            defer target.deinit(state.gpa);
            switch (target) {
                .missing => {
                    state.shared.mutex.lockUncancelable(state.io);
                    gui_state_mod.setLinkMsgLocked(state, "File non trovato");
                    state.shared.mutex.unlock(state.io);
                },
                .dir => |dir_path| {
                    if (!file_explorer.openDir(state, dir_path)) {
                        state.shared.mutex.lockUncancelable(state.io);
                        gui_state_mod.setLinkMsgLocked(state, "Cartella non accessibile");
                        state.shared.mutex.unlock(state.io);
                    }
                },
                .file => |f| {
                    const pending: gui_state_mod.PendingAction = if (f.anchor) |anc|
                        if (state.gpa.dupe(u8, anc)) |dup| .{ .anchor = dup } else |_| .none
                    else
                        .none;
                    state.shared.mutex.lockUncancelable(state.io);
                    gui_state_mod.pushLinkHistoryLocked(state, cur_path, scroll_y, scroll_x);
                    state.shared.mutex.unlock(state.io);
                    nav.openFileInDir(state, f.path, pending, false);
                },
            }
        },
    }
}

/// Tasto `Backspace`: torna al documento (e alla stessa altezza di scorrimento)
/// da cui si era seguito un link Markdown (anche `#sezione`). No-op a cronologia
/// vuota o con un popup aperto.
fn navigateLinkBack(state: *GuiAppState) void {
    var load_entry: ?gui_state_mod.LinkHistoryEntry = null;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        if (state.shared.help or state.shared.info or state.shared.print.phase != .none or state.shared.loading) return;
        const entry = gui_state_mod.popLinkHistoryLocked(state) orelse return;
        if (std.mem.eql(u8, entry.path, state.shared.current_file_path)) {
            // Stesso documento (salto precedente a `#sezione`): ripristino immediato.
            state.shared.sc.offset[1] = @max(0.0, entry.scroll_y);
            state.shared.sc.offset[0] = @max(0.0, entry.scroll_x);
            state.shared.sc.vel = .{ 0, 0 };
            state.shared.sc.unprocessed = .{ 0, 0 };
            state.shared.file_changed = true;
            state.gpa.free(entry.path);
            return;
        }
        load_entry = entry;
    }
    if (load_entry) |e| {
        defer state.gpa.free(e.path);
        nav.openFileInDir(state, e.path, .{ .restore_scroll = .{ .y = e.scroll_y, .x = e.scroll_x } }, false);
    }
}
