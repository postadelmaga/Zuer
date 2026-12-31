//! Ciclo di rendering offscreen e compositing di `zuer-gui`.
//!
//! Gira sul thread dedicato avviato da `gui.zig`: gestisce spinner, video/audio,
//! aggiornamento e pittura di testo/immagini/mesh, nitidezza allo zoom, overlay,
//! consegna del fotogramma, traccia e attesa di fine giro.

const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu_renderer.zig");
const image_gpu_mod = @import("image_gpu.zig");
const vk = @import("renderer/vk.zig");
const vk_loader = @import("renderer/vk_loader.zig");
const decoder_mod = @import("decoder.zig");
const scheduler = @import("scheduler.zig");
const text_render = @import("text_render.zig");
const table_render = @import("table_render.zig");
const md_layout = @import("md_layout.zig");
const md_link = @import("md_link.zig");
const videomod = @import("video.zig");
const compose = @import("compose.zig");
const glyph = @import("glyph.zig");
const overlay_ui = @import("overlay_ui.zig");
const ui_theme = @import("ui_theme.zig");
const max_tabs = compose.max_tabs;
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const freeTextLines = gui_state_mod.freeTextLines;
const nav = @import("nav.zig");
const input = @import("input.zig");
const yt_backend = @import("yt_backend.zig");
const yt_search = @import("yt_search.zig");
const help_popup = @import("help_popup.zig");
const info_popup = @import("info_popup.zig");
const print_mod = @import("print.zig");
const file_explorer = @import("file_explorer.zig");
const home_mod = @import("home.zig");
const search_bar = @import("search_bar.zig");
const hud_mod = @import("hud.zig");
const hires_mod = @import("hires.zig");
const follow_mod = @import("follow.zig");
const build_options = @import("build_options");
const native = build_options.gpu;
const has_video = build_options.video;
const zrame = @import("zrame");
const zicro = @import("zicro");
const paint = zicro.paint;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// Il testo viene ri-rasterizzato al pointsize scalato: oltre questi limiti la
// resa degrada (corpo minuscolo) o esplode in memoria (immagini enormi).
const text_zoom_min: f32 = 0.4;
const text_zoom_max: f32 = 6.0;

/// Rasterizza il contenuto testuale corrente alla larghezza richiesta e al
/// corpo scalato dallo zoom, sostituendo il buffer statico RGBA.
/// Da chiamare con `state.shared.mutex` già acquisito.
/// (Ri)impagina/rasterizza il contenuto testuale. Chiamata e ritorno con
/// `shared.mutex` ACQUISITO, ma internamente lo RILASCIA per la fase pesante
/// (protocollo pin di `decoded`, vedi commento nel corpo): al rientro il
/// chiamante deve trattare lo stato condiviso come potenzialmente cambiato.
fn rasterizeText(state: *GuiAppState, width: u32, text_zoom: f32, preserve_selection: bool) std.ArrayList(decoder_mod.Decoded) {
    const pointsize: usize = @intFromFloat(@round(14.0 * text_zoom));
    const th = state.uiTheme();
    const opts = text_render.RenderOpts{ .width = @max(width, 64), .pointsize = @max(pointsize, 6), .theme = th };

    // La geometria (wrapping) cambia con larghezza/zoom: la vecchia selezione
    // non è più valida. Se cambia SOLO il tema a parità di larghezza, zoom e
    // file, la geometria è identica e la selezione resta dov'è.
    freeTextLines(state);
    gui_state_mod.freeTextDoc(state);
    if (!preserve_selection) {
        state.shared.sel_active = false;
        state.shared.sel_selecting = false;
    }

    // Layout/raster (centinaia di ms sui documenti grandi) FUORI dal lock:
    // si PINNA `decoded` — `applyDecoded` o `followPoll`, se sostituiscono nel
    // frattempo, parcheggiano il vecchio valore in `decoded_retired` invece di
    // liberarlo — e si lavora su uno snapshot shallow (layoutDoc prende `*const`;
    // i payload puntati restano vivi per contratto del pin). I risultati si
    // installano al rientro nel lock SOLO se `load_seq` non è cambiato:
    // altrimenti descrivono il contenuto vecchio e si buttano.
    var name_buf: [512]u8 = undefined;
    const base = gui_state_mod.labelName(state);
    const nlen = @min(base.len, name_buf.len);
    @memcpy(name_buf[0..nlen], base[0..nlen]);
    const name = name_buf[0..nlen];

    const seq0 = state.shared.load_seq;
    const dec = state.shared.decoded; // snapshot shallow: i payload sono pinnati
    gui_state_mod.pinDecodedLocked(state);
    state.shared.mutex.unlock(state.io);

    var lines: std.ArrayList([]const u8) = .empty;
    var metrics: text_render.Metrics = .{ .advance = 1, .line_h = 1, .pad_x = 20, .pad_y = 14 };
    var new_doc: ?text_render.DocLayout = null;
    var ok = true;

    // TUTTI i contenuti testuali (testo/codice/markdown E tabelle csv/workbook)
    // passano dal layout ritenuto: niente bitmap del documento — la pittura
    // avviene per viewport a ogni compose. static_w/h restano le dimensioni
    // LOGICHE (scrollbar/selezione/hit-test), static_rgba resta vuoto.
    // Markdown: i blocchi analizzati restano fra uno zoom e l'altro (vedi `MdParsed`).
    // Se l'analisi fallisce (memoria) li rifà `layoutDoc`, e il prossimo giro riprova.
    const md_blocks: ?[]const md_layout.Block = if (dec == .markdown)
        state.md_parsed.get(state.gpa, seq0, dec.markdown.content) catch null
    else
        null;
    if (text_render.layoutDoc(state.gpa, &state.raster_cache, &dec, name, opts, md_blocks, &lines, &metrics)) |doc| {
        new_doc = doc;
    } else |err| {
        std.debug.print("Impossibile impaginare il testo: {s}\n", .{@errorName(err)});
        ok = false;
    }
    // Barra delle linguette dei workbook: anch'essa fuori lock, sullo snapshot.
    var tb_local: compose.TabBarState = .{};
    if (ok and dec == .workbook) {
        const wb = &dec.workbook;
        if (table_render.renderTabBar(state.gpa, &state.raster_cache, wb.sheets, wb.active, @max(width, 64), &tb_local.bounds, th)) |img_val| {
            var img = img_val;
            defer img.deinit(state.gpa);
            tb_local.w = @intCast(img.width);
            tb_local.h = @intCast(img.height);
            tb_local.rgba = @constCast(img.pixels);
            img.pixels = &.{};
            tb_local.count = if (tb_local.rgba.len > 0) @min(wb.sheets.len, max_tabs) else 0;
        } else |_| {}
    }

    state.shared.mutex.lockUncancelable(state.io);
    const retired = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
    if (state.shared.load_seq != seq0 or !ok) {
        // Contenuto cambiato durante il raster (o errore): risultati da buttare.
        for (lines.items) |l| state.gpa.free(l);
        lines.deinit(state.gpa);
        if (new_doc) |*d| d.deinit();
        if (tb_local.rgba.len > 0) state.gpa.free(tb_local.rgba);
        return retired;
    }

    state.shared.text_lines.deinit(state.gpa);
    state.shared.text_lines = lines;
    state.shared.text_metrics = metrics;
    gui_state_mod.retireOrFreeStaticRgbaLocked(state, state.shared.static_rgba);
    state.shared.static_serial +%= 1;
    state.shared.static_rgba = &.{};
    state.shared.static_w = @intCast(new_doc.?.width);
    state.shared.static_h = @intCast(new_doc.?.height);
    state.shared.text_layout_w = width;
    state.shared.text_center_min_w = new_doc.?.center_min_w;
    state.shared.text_doc = new_doc;
    state.shared.text_doc_seq = seq0;
    state.shared.md_hover_link = null;
    if (dec == .markdown and dec.truncationReason().len == 0) {
        gui_state_mod.setTruncationReasonLocked(state, state.md_parsed.truncated orelse "");
    }
    state.gpa.free(state.shared.tab_bar.rgba);
    state.shared.tab_bar = tb_local;
    // Dopo zoom o ridimensionamento, mantieni in vista il match attivo.
    if (state.shared.search.open and state.shared.search.active_valid and state.shared.search.results.len() > 0) {
        state.shared.search.scroll_pending = true;
    }
    return retired;
}

const FollowOutcome = struct {
    changed: bool = false,
    pin_bottom: bool = false,
    /// Byte già letti che non si sono potuti mostrare: serve una ricarica.
    lost: bool = false,
};

fn appendRetiredList(gpa: std.mem.Allocator, dst: *std.ArrayList(decoder_mod.Decoded), src: *std.ArrayList(decoder_mod.Decoded)) void {
    defer src.deinit(gpa);
    for (src.items) |d| {
        dst.append(gpa, d) catch {
            var copy = d;
            copy.deinit(gpa);
        };
    }
}

fn lineCpCount(s: []const u8) i32 {
    var n: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + seq, s.len);
        n += 1;
    }
    return n;
}

/// Mantiene valida la selezione dopo un'aggiunta incrementale in `-f`: se cade
/// interamente prima di `first_changed_row` non viene toccata; altrimenti viene
/// clampata ai nuovi limiti senza azzerarla. Con `shared.mutex` acquisito.
fn clampSelectionAfterAppendLocked(state: *GuiAppState, first_changed_row: usize) void {
    if (!state.shared.sel_active) return;
    const n_rows = state.shared.text_lines.items.len;
    if (n_rows == 0) {
        state.shared.sel_active = false;
        state.shared.sel_selecting = false;
        return;
    }
    const fc: i32 = @intCast(@min(first_changed_row, std.math.maxInt(i32)));
    if (state.shared.sel_a[0] < fc and state.shared.sel_b[0] < fc) return;
    const max_row: i32 = @intCast(n_rows - 1);
    for ([2]*[2]i32{ &state.shared.sel_a, &state.shared.sel_b }) |pt| {
        pt[0] = std.math.clamp(pt[0], 0, max_row);
        const max_col = lineCpCount(state.shared.text_lines.items[@intCast(pt[0])]);
        pt[1] = std.math.clamp(pt[1], 0, max_col);
    }
}

/// Applica un evento già letto dal thread `follow.Watcher` (#82). Chiamata e
/// ritorno con `shared.mutex` acquisito; può rilasciarlo temporaneamente SOLO
/// per allocazione/copia del buffer di crescita geometrica o per il taglio in
/// testa al tetto di memoria (mai I/O sotto lock). Eventuali vecchi buffer da
/// liberare finiscono in `retired_to_free` (liberati fuori lock dal chiamante).
fn applyFollowEvent(
    state: *GuiAppState,
    ev: *follow_mod.Event,
    viewport_h: u32,
    max_bytes: usize,
    retired_to_free: *std.ArrayList(decoder_mod.Decoded),
) FollowOutcome {
    if (!state.shared.is_text or state.shared.loading or state.shared.decoded != .text or state.shared.source != .file) {
        return .{};
    }

    // Agganciato al fondo? Valutato con l'altezza PRE-crescita (2 px di margine).
    const pinned = state.shared.scroll_y + @as(f32, @floatFromInt(viewport_h)) >=
        @as(f32, @floatFromInt(state.shared.static_h)) - 2.0;

    switch (ev.*) {
        .none => return .{},
        .reset => |r| {
            if (r.seq != state.shared.follow_session) return .{};
            const fresh = r.data;
            ev.* = .none; // trasferimento proprietà

            gui_state_mod.freeTextDoc(state);
            freeTextLines(state);
            state.shared.sel_active = false;
            state.shared.sel_selecting = false;

            gui_state_mod.restoreFollowBackingLocked(state);
            const old_dec = state.shared.decoded;
            if (state.shared.decoded_pin_count > 0) {
                gui_state_mod.retireDecodedLocked(state, old_dec);
            } else {
                retired_to_free.append(state.gpa, old_dec) catch {
                    var copy = old_dec;
                    copy.deinit(state.gpa);
                };
            }
            state.shared.decoded = .{ .text = fresh };
            gui_state_mod.setTruncationReasonLocked(
                state,
                if (r.truncated_head) "log tagliato in testa (limite memoria)" else "",
            );
            state.shared.load_seq +%= 1;
            state.shared.file_changed = true;
            search_bar.onFollowResetLocked(state);
            return .{ .changed = true, .pin_bottom = pinned };
        },
        .append => |a| {
            if (a.seq != state.shared.follow_session or a.data.len == 0) return .{};
            const old_len = state.shared.decoded.text.len;
            const delta = a.data;

            // 1) Oltre il tetto di memoria: taglia in testa fuori dal lock,
            //    allineando al '\n' così non si spezzano righe né UTF-8.
            if (old_len + delta.len > max_bytes) {
                const sess = state.shared.follow_session;
                const seq0 = state.shared.load_seq;
                const old_slice = state.shared.decoded.text;
                gui_state_mod.pinDecodedLocked(state);
                state.shared.mutex.unlock(state.io);

                const trimmed = follow_mod.trimHeadForCap(state.gpa, old_slice, delta, max_bytes) catch null;

                state.shared.mutex.lockUncancelable(state.io);
                var ret = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
                appendRetiredList(state.gpa, retired_to_free, &ret);

                const kept = trimmed orelse return .{ .lost = true };
                if (state.shared.follow_session != sess or state.shared.load_seq != seq0 or
                    state.shared.decoded != .text or state.shared.loading)
                {
                    retired_to_free.append(state.gpa, .{ .text = kept }) catch state.gpa.free(kept);
                    return .{ .lost = true };
                }

                gui_state_mod.freeTextDoc(state);
                freeTextLines(state);
                state.shared.sel_active = false;
                state.shared.sel_selecting = false;
                gui_state_mod.restoreFollowBackingLocked(state);
                const old_dec = state.shared.decoded;
                if (state.shared.decoded_pin_count > 0) {
                    gui_state_mod.retireDecodedLocked(state, old_dec);
                } else {
                    retired_to_free.append(state.gpa, old_dec) catch {
                        var copy = old_dec;
                        copy.deinit(state.gpa);
                    };
                }
                state.shared.decoded = .{ .text = kept };
                gui_state_mod.setTruncationReasonLocked(state, "log tagliato in testa (limite memoria)");
                state.shared.load_seq +%= 1;
                state.shared.file_changed = true;
                search_bar.onFollowResetLocked(state);
                return .{ .changed = true, .pin_bottom = pinned };
            }

            // 2) Percorso veloce: capacità già disponibile in `follow_backing`.
            //    Scriviamo solo oltre `old_len`: anche con una ricerca pinnata su
            //    `[0..old_len]` non c'è alcuna corsa sui dati.
            if (state.shared.follow_backing) |backing| {
                if (backing.len >= old_len + delta.len) {
                    @memcpy(backing[old_len .. old_len + delta.len], delta);
                    state.shared.decoded.text = backing[0 .. old_len + delta.len];
                } else {
                    if (!growFollowBacking(state, delta, max_bytes, retired_to_free)) return .{ .lost = true };
                }
            } else {
                if (!growFollowBacking(state, delta, max_bytes, retired_to_free)) return .{ .lost = true };
            }

            // 3) Aggiornamento incrementale del layout (senza toccare le righe
            //    precedenti né la selezione). Se il gutter si allarga o si supera
            //    `max_rich_bytes`, si chiede un rifacimento completo.
            if (state.shared.text_doc) |*doc| {
                if (state.shared.text_doc_seq == state.shared.load_seq) {
                    if (doc.appendText(state.shared.decoded.text, &state.shared.text_lines)) |ar| {
                        switch (ar) {
                            .no_change => return .{},
                            .appended => |first_changed| {
                                state.shared.static_h = @intCast(doc.height);
                                clampSelectionAfterAppendLocked(state, first_changed);
                                state.shared.file_changed = true;
                                search_bar.onFollowAppendLocked(state, old_len);
                                return .{ .changed = true, .pin_bottom = pinned };
                            },
                            .need_full_rebuild => {},
                        }
                    } else |_| {}
                }
            }

            // Rifacimento completo (layout assente, gutter allargato o soglia rich→plain).
            gui_state_mod.freeTextDoc(state);
            freeTextLines(state);
            state.shared.sel_active = false;
            state.shared.sel_selecting = false;
            state.shared.load_seq +%= 1;
            state.shared.file_changed = true;
            search_bar.onFollowAppendLocked(state, old_len);
            return .{ .changed = true, .pin_bottom = pinned };
        },
    }
}

/// Alloca un nuovo `follow_backing` con crescita geometrica (1,5×, entro
/// `max_bytes`) e copia il testo + `delta` FUORI da `shared.mutex`, così anche
/// su un log da 100 MB il lock non viene mai tenuto durante la copia.
fn growFollowBacking(
    state: *GuiAppState,
    delta: []const u8,
    max_bytes: usize,
    retired_to_free: *std.ArrayList(decoder_mod.Decoded),
) bool {
    const sess = state.shared.follow_session;
    const seq0 = state.shared.load_seq;
    const old_slice = state.shared.decoded.text;
    const needed = old_slice.len + delta.len;
    const target_cap = @min(max_bytes, @max(needed, old_slice.len + old_slice.len / 2 + 65536));

    gui_state_mod.pinDecodedLocked(state);
    state.shared.mutex.unlock(state.io);

    const new_backing = state.gpa.alloc(u8, target_cap) catch null;
    if (new_backing) |nb| {
        @memcpy(nb[0..old_slice.len], old_slice);
        @memcpy(nb[old_slice.len .. old_slice.len + delta.len], delta);
    }

    state.shared.mutex.lockUncancelable(state.io);
    var ret = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
    appendRetiredList(state.gpa, retired_to_free, &ret);

    const nb = new_backing orelse return false;
    if (state.shared.follow_session != sess or state.shared.load_seq != seq0 or
        state.shared.decoded != .text or state.shared.decoded.text.len != old_slice.len or
        state.shared.loading)
    {
        retired_to_free.append(state.gpa, .{ .text = nb }) catch state.gpa.free(nb);
        return false;
    }

    gui_state_mod.restoreFollowBackingLocked(state);
    const old_dec = state.shared.decoded;
    if (state.shared.decoded_pin_count > 0) {
        gui_state_mod.retireDecodedLocked(state, old_dec);
    } else {
        retired_to_free.append(state.gpa, old_dec) catch {
            var copy = old_dec;
            copy.deinit(state.gpa);
        };
    }
    state.shared.follow_backing = nb;
    state.shared.decoded = .{ .text = nb[0..needed] };
    return true;
}

/// Schermata di caricamento: sfondo completamente trasparente (si vede il vetro
/// della finestra / blur del compositore) con lo **spinner** di zicro al centro —
/// un arco rotante che "respira", identico a egui. `frame` (contatore a ~60 Hz)
/// fornisce la fase temporale in secondi. Quando `bbox_only` è vero il resto del
/// framebuffer è già trasparente (stessa taglia, nessun overlay): si azzera solo
/// il riquadro dello spinner invece dell'intero buffer a 60 Hz.
fn drawLoader(buf: []u8, W: u32, H: u32, frame: u32, bbox_only: bool, th: *const ui_theme.Theme) void {
    const cx: f32 = @as(f32, @floatFromInt(W)) / 2.0;
    const cy: f32 = @as(f32, @floatFromInt(H)) / 2.0;
    const radius: f32 = @max(@as(f32, @floatFromInt(@min(W, H))) / 14.0, 18.0);
    const width: f32 = @max(radius / 4.0, 3.0);

    if (bbox_only) {
        const pad: i32 = @intFromFloat(@ceil(radius + width) + 4.0);
        const ix: i32 = @intFromFloat(cx);
        const iy: i32 = @intFromFloat(cy);
        const x0: usize = @intCast(@max(0, ix - pad));
        const y0: usize = @intCast(@max(0, iy - pad));
        const x1: usize = @intCast(@min(@as(i32, @intCast(W)), ix + pad + 1));
        const y1: usize = @intCast(@min(@as(i32, @intCast(H)), iy + pad + 1));
        if (x1 > x0) {
            const stride: usize = @as(usize, W) * 4;
            const span: usize = (x1 - x0) * 4;
            var y = y0;
            while (y < y1) : (y += 1) {
                const off = y * stride + x0 * 4;
                @memset(buf[off .. off + span], 0);
            }
        }
    } else {
        const n_px: usize = @as(usize, W) * H;
        // Sfondo trasparente: solo lo spinner resta visibile sul pannello di vetro.
        @memset(buf[0 .. n_px * 4], 0);
    }

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const phase: f32 = @as(f32, @floatFromInt(frame)) / 60.0; // clock ~60 Hz → secondi
    canvas.drawSpinner(cx, cy, radius, width, phase, th.spinner);
}

const blendLabelPx = compose.blendPixel;

/// Disegna il nome file in alto a destra: pill scura semi-trasparente + testo
/// monospazio (Hack) bianco. Right-aligned con margine; se il nome è più largo
/// della finestra si ancora a sinistra. Chiamato dal worker su ogni frame reso.
/// Opacità dell'etichetta nome file in funzione dell'inattività: piena per 2.5 s
/// dall'ultimo mouse/tasto/nuovo file, poi dissolvenza di 0.3 s (come i controlli
/// video): il contenuto resta pulito quando non si sta interagendo.
fn labelAlpha(idle_s: f32) f32 {
    if (idle_s < 2.5) return 1.0;
    return std.math.clamp(1.0 - (idle_s - 2.5) / 0.3, 0.0, 1.0);
}

/// Riquadro in pixel occupato dall'etichetta nome-file (e dall'eventuale
/// pulsante di stampa) nel frame `W × H`, con 2 px di margine per l'AA dei
/// bordi arrotondati: usato come dirty-rect in `presentRgbaRegion` durante la
/// dissolvenza così il compositor aggiorna solo quell'angolo invece del frame intero.
/// Rettangolo (in pixel del buffer `W×H`, con 2 px di margine per AA) occupato
/// dall'etichetta nome file, dall'eventuale badge «incompleto» e dal pulsante di
/// stampa. Usato per il solo dirty-rect durante la dissolvenza dell'etichetta.
fn filenameLabelRect(W: u32, H: u32, raster: *glyph.Raster, name: []const u8, has_print_btn: bool, truncated_badge: bool) ?zrame.Rect {
    if (name.len == 0 or W == 0 or H == 0) return null;
    var view = std.unicode.Utf8View.init(name) catch return null;
    const cell = raster.advance;
    var n: i32 = 0;
    {
        var it = view.iterator();
        while (it.nextCodepoint()) |_| n += 1;
    }
    if (n == 0 or cell <= 0) return null;
    const line_h = raster.ascent - raster.descent;
    const pad_x: i32 = 8;
    const pad_y: i32 = 3;
    const margin: i32 = 12;
    const box_w = n * cell + pad_x * 2;
    const box_h = line_h + pad_y * 2;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const box_y: i32 = margin;
    const btn_s: i32 = box_h + 8;
    const right = if (has_print_btn) wi - margin - btn_s - 6 else wi - margin;
    var x0 = right - box_w;
    if (x0 < margin) x0 = margin;
    var y0 = box_y;
    var x1 = x0 + box_w;
    var y1 = box_y + box_h;
    if (truncated_badge) {
        const badge_w = 10 * cell + pad_x * 2; // "incompleto" = 10 glifi ASCII
        const bx = x0 - 6 - badge_w;
        if (bx >= margin) x0 = bx;
    }
    if (has_print_btn) {
        const bx = wi - margin - btn_s;
        const by = box_y + @divTrunc(box_h - btn_s, 2);
        if (bx > x0 + box_w) {
            x1 = @max(x1, bx + btn_s);
            y0 = @min(y0, by);
            y1 = @max(y1, by + btn_s);
        }
    }
    const rx0: u32 = @intCast(@max(0, x0 - 2));
    const ry0: u32 = @intCast(@max(0, y0 - 2));
    const rx1: u32 = @intCast(@min(wi, x1 + 2));
    const ry1: u32 = @intCast(@min(hi, y1 + 2));
    if (rx1 <= rx0 or ry1 <= ry0) return null;
    return .{ .x = rx0, .y = ry0, .w = rx1 - rx0, .h = ry1 - ry0 };
}

/// Azzera un rettangolo del framebuffer RGBA (per il solo dirty-rect sul piano
/// dmabuf trasparente durante la dissolvenza dell'etichetta).
fn clearRectRgba(buf: []u8, W: u32, r: zrame.Rect) void {
    const stride: usize = @as(usize, W) * 4;
    const span: usize = @as(usize, r.w) * 4;
    var y: usize = r.y;
    while (y < @as(usize, r.y) + r.h) : (y += 1) {
        const off = y * stride + @as(usize, r.x) * 4;
        @memset(buf[off .. off + span], 0);
    }
}

/// Disegna testo monospazio (con alpha) dentro `buf` alla baseline data.
fn drawMonoLabelText(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, txt: []const u8, x_start: i32, baseline: i32, rgb: [3]u8, alpha: f32) void {
    var view = std.unicode.Utf8View.init(txt) catch return;
    const cell = raster.advance;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    var pen_x = x_start;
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
                    const cov0 = gph.bitmap[@intCast(gy * gph.w + gx)];
                    if (cov0 == 0) continue;
                    const cov: u8 = @intFromFloat(@as(f32, @floatFromInt(cov0)) * alpha);
                    blendLabelPx(buf, @intCast((py * wi + px) * 4), rgb[0], rgb[1], rgb[2], cov);
                }
            }
        }
        pen_x += cell;
    }
}

/// `print_btn`: il contenuto si può stampare; il pulsante della stampa sta
/// all'estrema destra e l'etichetta gli si affianca a sinistra.
/// `clickable`: file reale su disco → clic sull'etichetta apre la cartella
/// («Mostra nella cartella»); `truncated_badge`: mostra un badge discreto
/// «incompleto» in colore `warn` subito a sinistra del nome file (#89).
fn drawFilenameLabel(
    buf: []u8,
    W: u32,
    H: u32,
    raster: *glyph.Raster,
    name: []const u8,
    alpha: f32,
    print_btn: ?bool,
    clickable: bool,
    label_hover: bool,
    truncated_badge: bool,
    trunc_hover: bool,
    th: *const ui_theme.Theme,
    on_media: bool,
) void {
    print_mod.button.store(0, .monotonic);
    gui_state_mod.label_rect.store(0, .monotonic);
    gui_state_mod.trunc_badge_rect.clear();
    if (name.len == 0 or W == 0 or H == 0 or alpha <= 0.01) return;
    var view = std.unicode.Utf8View.init(name) catch return;

    const cell = raster.advance;
    var n: i32 = 0;
    {
        var it = view.iterator();
        while (it.nextCodepoint()) |_| n += 1;
    }
    if (n == 0 or cell <= 0) return;

    const asc = raster.ascent;
    const line_h = asc - raster.descent;
    const pad_x: i32 = 8;
    const pad_y: i32 = 3;
    const margin: i32 = 12;
    const box_w = n * cell + pad_x * 2;
    const box_h = line_h + pad_y * 2;
    const wi: i32 = @intCast(W);
    const box_y: i32 = margin;
    // Pulsante della stampa: un cerchio poco più alto dell'etichetta, centrato
    // sulla sua riga.
    const btn_s: i32 = box_h + 8;
    const right = if (print_btn != null) wi - margin - btn_s - 6 else wi - margin;
    var box_x = right - box_w;
    if (box_x < margin) box_x = margin;

    if (clickable and box_w > 0 and box_h > 0) {
        gui_state_mod.label_rect.store(gui_state_mod.packLabelRect(box_x, box_y, box_w, box_h), .monotonic);
    }

    // Sfondo pill via il Canvas straight di zicro (buffer 4-allineato).
    // Sopra foto/video/3D (`on_media`) resta testo chiaro su velo scuro in
    // entrambi i temi; sopra documenti di testo segue la palette del tema.
    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    if (print_btn) |hover| {
        const bx = wi - margin - btn_s;
        const by = box_y + @divTrunc(box_h - btn_s, 2);
        if (bx > box_x + box_w) print_mod.drawButton(&canvas, @floatFromInt(bx), @floatFromInt(by), @floatFromInt(btn_s), alpha, hover, th, on_media);
    }
    const hover_hi = clickable and label_hover;
    const label_fg: [3]u8 = if (on_media) .{ 235, 238, 245 } else th.fg;
    if (on_media) {
        if (hover_hi) {
            canvas.fillRoundedRect(@floatFromInt(box_x - 1), @floatFromInt(box_y - 1), @floatFromInt(box_w + 2), @floatFromInt(box_h + 2), 7.0, paint.Color.rgba(128, 178, 255, 0.55 * alpha));
            canvas.fillRoundedRect(@floatFromInt(box_x), @floatFromInt(box_y), @floatFromInt(box_w), @floatFromInt(box_h), 6.0, paint.Color.rgba(34, 42, 66, 0.88 * alpha));
        } else {
            canvas.fillRoundedRect(@floatFromInt(box_x), @floatFromInt(box_y), @floatFromInt(box_w), @floatFromInt(box_h), 6.0, paint.Color.rgba(16, 18, 26, 0.62 * alpha));
        }
    } else {
        const bcol = if (hover_hi) th.pill_border_hi else th.pill_border;
        const fcol = if (hover_hi) th.pill_bg_hi else th.pill_bg;
        canvas.fillRoundedRect(@floatFromInt(box_x - 1), @floatFromInt(box_y - 1), @floatFromInt(box_w + 2), @floatFromInt(box_h + 2), 7.0, zicro.theme.alpha(bcol, bcol.a * alpha));
        canvas.fillRoundedRect(@floatFromInt(box_x), @floatFromInt(box_y), @floatFromInt(box_w), @floatFromInt(box_h), 6.0, zicro.theme.alpha(fcol, fcol.a * alpha));
    }

    const baseline = box_y + pad_y + asc;
    drawMonoLabelText(buf, W, H, raster, name, box_x + pad_x, baseline, label_fg, alpha);

    // Badge discreto «incompleto» in colore warn a sinistra del nome (#89).
    if (truncated_badge) {
        const btxt = "incompleto";
        const bw = @as(i32, @intCast(btxt.len)) * cell + pad_x * 2;
        const bx = box_x - 6 - bw;
        if (bx >= margin) {
            gui_state_mod.trunc_badge_rect.store(bx, box_y, bw, box_h);
            const border_a: f32 = if (trunc_hover) 0.85 else 0.55;
            const fill_a: f32 = if (trunc_hover) 0.90 else 0.78;
            const w_col = if (on_media) ui_theme.dark.warn else th.warn;
            const w_bg = if (on_media) ui_theme.dark.warn_bg else th.warn_bg;
            canvas.fillRoundedRect(@floatFromInt(bx - 1), @floatFromInt(box_y - 1), @floatFromInt(bw + 2), @floatFromInt(box_h + 2), 7.0, paint.Color.rgba(w_col[0], w_col[1], w_col[2], border_a * alpha));
            canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(box_y), @floatFromInt(bw), @floatFromInt(box_h), 6.0, zicro.theme.alpha(w_bg, fill_a * alpha));
            drawMonoLabelText(buf, W, H, raster, btxt, bx + pad_x, baseline, w_col, alpha);
        }
    }
}

/// Popup sopra ogni altro overlay: guida dei tasti o scheda informazioni (uno solo
/// alla volta). Con `shared.mutex` acquisito.
fn drawPopups(state: *GuiAppState, buf: []u8, W: u32, H: u32, raster: *glyph.Raster) void {
    const th = state.uiTheme();
    if (state.shared.help) {
        help_popup.draw(buf, W, H, raster, th);
    } else if (state.shared.info) {
        info_popup.draw(buf, W, H, raster, &state.shared.info_card, th);
    }
    print_mod.draw(buf, W, H, raster, &state.shared.print, th);
}

/// Assicura che il framebuffer RGBA del worker (`composited_rgba`, 4-byte
/// aligned per il `Canvas` di zicro) contenga almeno `cur_w × cur_h × 4` byte.
/// Su OOM azzera lo slice (il vecchio è già liberato), logga e ritorna false
/// così il worker salta il frame invece di terminare lasciando la finestra morta.
fn ensureFramebuffer(gpa: std.mem.Allocator, composited_rgba: *[]align(4) u8, cur_w: u32, cur_h: u32, comptime tag: []const u8) bool {
    const need = @as(usize, cur_w) * cur_h * 4;
    if (composited_rgba.len >= need) return true;
    gpa.free(composited_rgba.*);
    composited_rgba.* = gpa.alignedAlloc(u8, .@"4", need) catch |e| {
        composited_rgba.* = &.{};
        std.debug.print("[gui] alloc framebuffer ({s}) fallita: {s}\n", .{ tag, @errorName(e) });
        return false;
    };
    return true;
}

/// Ricalcola l'indice del link Markdown sotto il puntatore rispetto al layout e
/// allo scorrimento correnti (mai puntatori al `Doc` precedente). Con `shared.mutex`.
/// Ritorna true se il link evidenziato è cambiato.
fn recomputeMdHoverLocked(state: *GuiAppState, W: u32, H: u32) bool {
    const sh = &state.shared;
    const old = sh.md_hover_link;
    const new: ?u32 = blk: {
        if (!sh.is_text or sh.loading or sh.sel_selecting) break :blk null;
        if (sh.mouse_x < 0 or sh.mouse_y < 0) break :blk null;
        if (sh.fx.isActive() or sh.yt.isActive() or sh.help or sh.info or sh.print.phase != .none) break :blk null;
        if (sh.search.open and sh.search.last_rect.hit(sh.mouse_x, sh.mouse_y)) break :blk null;
        if (print_mod.buttonHit(sh.mouse_x, sh.mouse_y)) break :blk null;
        if (gui_state_mod.labelRectHit(sh.mouse_x, sh.mouse_y)) break :blk null;
        if (gui_state_mod.trunc_badge_rect.hit(sh.mouse_x, sh.mouse_y)) break :blk null;
        if (sh.sc.dragging != null or sh.sc.over_bar[0] or sh.sc.over_bar[1]) break :blk null;
        const doc = if (sh.text_doc) |*d| d else break :blk null;
        if (doc.md == null) break :blk null;
        const geom = compose.textBlitGeom(W, H, sh.static_w, sh.static_h, sh.scroll_y, sh.scroll_x, sh.text_layout_w, sh.text_center_min_w);
        const dx: f32 = @as(f32, @floatFromInt(geom.x_dst)) - @as(f32, @floatFromInt(geom.x_src));
        const oy: f32 = @floatFromInt(geom.off_y);
        break :blk text_render.mdLinkAt(doc, sh.mouse_x - dx, sh.mouse_y + oy);
    };
    sh.md_hover_link = new;
    return new != old;
}

/// Pillola micro-HUD nello stile di `overlay_ui` (#89): uno alla volta, il più
/// recente vince — salto a pagina PDF, indicatori con dissolvenza (zoom,
/// tonalità, «Copiato», pagina PDF «N / Tot» cliccabile), avvisi e destinazione
/// link Markdown. Sul video sta in alto a sinistra per non coprire mai controlli
/// o sottotitoli; altrove in basso a sinistra (sopra le linguette dei workbook).
/// Con `shared.mutex` acquisito.
fn drawLinkPillLocked(state: *GuiAppState, buf: []u8, W: u32, H: u32, small: *glyph.Raster, in_video: bool) ?zrame.Rect {
    gui_state_mod.pdf_hud_rect.clear();
    if (W < 120 or H < 60) return null;
    const sh = &state.shared;
    const on_media = in_video or !sh.is_text;
    // Sopra video/foto/PDF/3D la pillola resta chiara su velo scuro in entrambi i temi.
    const th = if (on_media) &ui_theme.dark else state.uiTheme();
    var disp_buf: [512]u8 = undefined;
    var msg_txt: []const u8 = "";
    var fg_rgb = th.fg;
    var alpha: f32 = 1.0;
    var is_pdf_clickable = false;
    var is_jump_input = false;
    var caret_after_prefix: ?[]const u8 = null;

    if (sh.page_jump_open and sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path)) {
        const digits = sh.page_jump_buf[0..sh.page_jump_len];
        msg_txt = hud_mod.formatPdfJump(&disp_buf, digits, sh.decoded.image.total_pages);
        // Caret subito dopo `"Pag. " ++ digits`
        caret_after_prefix = disp_buf[0 .. "Pag. ".len + digits.len];
        is_pdf_clickable = true;
        is_jump_input = true;
        alpha = 1.0;
    } else if (sh.hud_kind == .status and sh.link_msg_s > 0) {
        if (sh.link_msg) |m| {
            msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, m);
            fg_rgb = if (sh.link_msg_warn) th.warn else th.fg;
            alpha = hud_mod.fadeAlpha(sh.link_msg_s);
        }
    } else if (sh.hud_kind == .pdf_page and sh.link_msg_s > 0 and
        sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path))
    {
        const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(sh.current_file_path).pageNumber());
        msg_txt = hud_mod.formatPdfPage(&disp_buf, cur_page, sh.decoded.image.total_pages);
        alpha = hud_mod.fadeAlpha(sh.link_msg_s);
        is_pdf_clickable = alpha > 0.05;
    } else if (sh.trunc_hover and sh.truncation_reason.len > 0) {
        msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, sh.truncation_reason);
        fg_rgb = th.warn;
    }
    if (msg_txt.len == 0) {
        const hover = sh.md_hover_link orelse return null;
        const doc = if (sh.text_doc) |*d| d else return null;
        const mdv = if (doc.md) |*m| m else return null;
        if (hover >= mdv.doc.links.len) return null;
        msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, mdv.doc.links[hover].url);
    }
    if (msg_txt.len == 0 or alpha <= 0.01) return null;

    const margin: i32 = 10;
    const pad_x: i32 = 10;
    const pad_y: i32 = 5;
    const lh = overlay_ui.Fonts.lineH(small);
    const pill_h = lh + pad_y * 2;
    const max_pill_w = @min(@as(i32, @intCast(W)) - margin * 2, 680);
    if (max_pill_w <= pad_x * 2 + 12) return null;
    const max_text_w = max_pill_w - pad_x * 2;
    const tw = @min(overlay_ui.measure(small, .regular, msg_txt), max_text_w);
    const pill_w = @min(max_pill_w, tw + pad_x * 2 + (if (is_jump_input) @as(i32, 4) else 0));
    const px: i32 = if (in_video) 12 else margin;
    const tab_h: i32 = if (!in_video and sh.is_text and sh.tab_bar.count > 0) @intCast(sh.tab_bar.h) else 0;
    const py: i32 = if (in_video) 12 else @as(i32, @intCast(H)) - margin - pill_h - tab_h;
    if (py < 0) return null;

    if (is_pdf_clickable) {
        gui_state_mod.pdf_hud_rect.store(px, py, pill_w, pill_h);
    }

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const hi_border = is_jump_input or (is_pdf_clickable and sh.pdf_hud_hover);
    const border_base = if (hi_border) th.bar_border_hi else th.bar_border;
    const bg_base = if (hi_border) th.bar_bg_hi else th.bar_bg;
    const border_col = zicro.theme.alpha(border_base, border_base.a * alpha);
    const bg_col = zicro.theme.alpha(bg_base, bg_base.a * alpha);
    canvas.fillRoundedRect(@floatFromInt(px - 1), @floatFromInt(py - 1), @floatFromInt(pill_w + 2), @floatFromInt(pill_h + 2), 8.0, border_col);
    canvas.fillRoundedRect(@floatFromInt(px), @floatFromInt(py), @floatFromInt(pill_w), @floatFromInt(pill_h), 7.0, bg_col);
    const base = py + pad_y + small.ascent;
    _ = overlay_ui.text(buf, W, H, small, px + pad_x, base, msg_txt, fg_rgb, .{ .max_w = max_text_w, .alpha = alpha });
    if (caret_after_prefix) |pref| {
        const cx = px + pad_x + overlay_ui.measure(small, .regular, pref) + 1;
        canvas.fillRoundedRect(@floatFromInt(cx), @floatFromInt(py + pad_y + 1), 1.5, @floatFromInt(@max(lh - 2, 8)), 0.5, zicro.theme.alpha(th.accent, 0.95));
    }
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const rx0: u32 = @intCast(@max(0, px - 2));
    const ry0: u32 = @intCast(@max(0, py - 2));
    const rx1: u32 = @intCast(@min(wi, px + pill_w + 2));
    const ry1: u32 = @intCast(@min(hi, py + pill_h + 2));
    if (rx1 <= rx0 or ry1 <= ry0) return null;
    return .{ .x = rx0, .y = ry0, .w = rx1 - rx0, .h = ry1 - ry0 };
}

fn unionRectOpt(a: ?zrame.Rect, b: ?zrame.Rect) ?zrame.Rect {
    if (a == null) return b;
    if (b == null) return a;
    const ra = a.?;
    const rb = b.?;
    const x0 = @min(ra.x, rb.x);
    const y0 = @min(ra.y, rb.y);
    const x1 = @max(ra.x + ra.w, rb.x + rb.w);
    const y1 = @max(ra.y + ra.h, rb.y + rb.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Disegna gli overlay comuni (esploratore file, ricerca YouTube e popup) sopra
/// il frame `W × H`. Con `shared.mutex` acquisito.
fn drawOverlaysLocked(
    state: *GuiAppState,
    buf: []u8,
    W: u32,
    H: u32,
    name_raster: *?glyph.Raster,
    ui_body: *?glyph.Raster,
    ui_small: *?glyph.Raster,
    spin_frame: *u32,
    draw_popups: bool,
    win_fullscreen: bool,
    scale: f32,
    in_video: bool,
) void {
    if (state.shared.search.open or state.shared.fx.isActive() or state.shared.yt.isActive() or state.shared.home.isActive() or
        (draw_popups and (state.shared.help or state.shared.info or state.shared.print.phase != .none)))
    {
        // Barra di ricerca, overlay o popup coprono l'etichetta in alto a destra:
        // le aree cliccabili dell'icona di stampa, del nome e del badge non restano attive sotto.
        print_mod.button.store(0, .monotonic);
        gui_state_mod.label_rect.store(0, .monotonic);
        gui_state_mod.trunc_badge_rect.clear();
    }
    if (!state.shared.fx.isActive() and !state.shared.yt.isActive() and !state.shared.home.isActive() and
        !(draw_popups and (state.shared.help or state.shared.info or state.shared.print.phase != .none)))
    {
        if (ui_small.*) |*sm| _ = drawLinkPillLocked(state, buf, W, H, sm, in_video);
    } else {
        gui_state_mod.pdf_hud_rect.clear();
    }
    if (state.shared.search.open and !state.shared.fx.isActive() and !state.shared.yt.isActive() and !state.shared.home.isActive()) {
        if (uiFonts(ui_body, ui_small)) |f| search_bar.draw(buf, W, H, state, f, @as(f32, @floatFromInt(spin_frame.*)) / 60.0, win_fullscreen);
        if (state.shared.search.searching or state.shared.search.pending_restart) spin_frame.* +%= 1;
    }
    if (state.shared.home.isActive() and !state.shared.fx.isActive() and !state.shared.yt.isActive()) {
        if (uiFonts(ui_body, ui_small)) |f| home_mod.drawOverlay(buf, W, H, scale, state, f, @as(f32, @floatFromInt(spin_frame.*)) / 60.0);
        if (state.shared.home.checking) spin_frame.* +%= 1;
    }
    if (state.shared.fx.isActive()) {
        if (uiFonts(ui_body, ui_small)) |f| file_explorer.drawOverlay(buf, W, H, scale, state, f, @as(f32, @floatFromInt(spin_frame.*)) / 60.0);
        if (state.shared.fx.scanning or state.shared.fx.sorting) spin_frame.* +%= 1;
    }
    if (state.shared.yt.isActive()) {
        if (uiFonts(ui_body, ui_small)) |f| yt_search.drawOverlay(buf, W, H, scale, state, f, @as(f32, @floatFromInt(spin_frame.*)) / 60.0);
        spin_frame.* +%= 1;
    }
    if (draw_popups) {
        if (name_raster.*) |*r| drawPopups(state, buf, W, H, r);
    }
}

/// Aggiorna il blocco delle proporzioni della finestra sul contenuto corrente
/// (video, immagini, pagine PDF; libero su testo, tabelle, mesh e audio-only).
/// Con `shared.mutex` acquisito.
fn updateWindowAspectLocked(state: *GuiAppState, win: *zrame.Window, win_aspect: *u64) void {
    var want_aspect: u64 = 0;
    var video_on = false;
    if (comptime has_video) {
        if (state.video.isActive()) {
            video_on = true;
            if (!state.video.audio_only) if (state.video.decoder) |dec| {
                if (dec.src_w > 0 and dec.src_h > 0) want_aspect = @as(u64, dec.src_w) << 32 | dec.src_h;
            };
        }
    }
    if (!video_on) want_aspect = gui_state_mod.imageAspectLocked(&state.shared);
    if (state.shared.loading) want_aspect = win_aspect.*;
    if (want_aspect != win_aspect.*) {
        win_aspect.* = want_aspect;
        win.setContentAspect(@intCast(want_aspect >> 32), @intCast(want_aspect & 0xffff_ffff));
    }
}

/// Formatta una riga di stato deterministica su stderr quando `ZUER_TEST_STATE=1`
/// (usata da `scripts/gui-check.sh` per attendere stati reali invece di sleep
/// fissi). Stampa SOLO quando la riga cambia rispetto a `prev`, così a riposo
/// non scrive nulla. Con `shared.mutex` acquisito.
fn emitTestStateLocked(state: *const GuiAppState, prev: *[1536]u8, prev_len: *usize) void {
    const sh = &state.shared;
    var buf: [1536]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const path = decoder_mod.stripFragment(sh.current_file_path);
    const file_name = if (path.len > 0) std.fs.path.basename(path) else gui_state_mod.labelName(state);
    const dir_full = if (path.len > 0) (std.fs.path.dirname(path) orelse ".") else ".";
    const dir_name = if (std.fs.path.basename(dir_full).len > 0) std.fs.path.basename(dir_full) else dir_full;

    const is_pdf = sh.decoded == .image and gui_state_mod.isPdfPath(sh.current_file_path);
    const cur_page: u32 = if (is_pdf) @intCast(decoder_mod.DocTarget.parse(sh.current_file_path).pageNumber()) else 0;
    const tot_pages: u32 = if (is_pdf) sh.decoded.image.total_pages else 0;

    const sheet_name: []const u8 = if (sh.decoded == .workbook and sh.decoded.workbook.sheets.len > 0)
        sh.decoded.workbook.sheets[@min(sh.decoded.workbook.active, sh.decoded.workbook.sheets.len - 1)].name
    else
        "-";

    const srch = &sh.search;
    const srch_act: usize = if (srch.active_valid and srch.results.len() > 0) srch.active + 1 else 0;
    const sc_drag: u8 = @intFromBool(sh.sc.dragging != null);

    const fx = &sh.fx;
    const fx_open = fx.isActive();
    var fx_thumbs_vis: usize = 0;
    var fx_top_buf: [160]u8 = undefined;
    var fx_top_w: std.Io.Writer = .fixed(&fx_top_buf);
    if (fx_open) {
        const vis = fx.visible.items;
        const limit = @min(vis.len, 16);
        for (vis[0..limit], 0..) |ei, i| {
            if (ei < fx.entries.len) {
                if (fx.entries[ei].thumb_rgba.len > 0) fx_thumbs_vis += 1;
                if (i < 3) {
                    if (i > 0) fx_top_w.writeByte(',') catch {};
                    fx_top_w.writeAll(fx.entries[ei].name) catch {};
                }
            }
        }
    }
    const fx_top = if (fx_top_w.end > 0) fx_top_buf[0..fx_top_w.end] else "-";

    const lbl_raw = gui_state_mod.label_rect.load(.monotonic);
    const pb_raw = print_mod.button.load(.monotonic);
    const hud_raw = gui_state_mod.pdf_hud_rect.raw.load(.monotonic);
    const sb = sh.search.last_rect;

    var hit_buf: [160]u8 = undefined;
    var hit_w: std.Io.Writer = .fixed(&hit_buf);
    if (lbl_raw != 0) {
        const cx = (lbl_raw & 0xFFFF) + ((lbl_raw >> 32) & 0xFFFF) / 2;
        const cy = ((lbl_raw >> 16) & 0xFFFF) + ((lbl_raw >> 48) & 0xFFFF) / 2;
        hit_w.print("lbl={d},{d}", .{ cx, cy }) catch {};
    } else hit_w.writeAll("lbl=-") catch {};
    if (pb_raw != 0) {
        const s = (pb_raw >> 32) & 0xFFFF;
        const cx = (pb_raw & 0xFFFF) + s / 2;
        const cy = ((pb_raw >> 16) & 0xFFFF) + s / 2;
        hit_w.print(";pb={d},{d}", .{ cx, cy }) catch {};
    } else hit_w.writeAll(";pb=-") catch {};
    if (hud_raw != 0) {
        const cx = (hud_raw & 0xFFFF) + ((hud_raw >> 32) & 0xFFFF) / 2;
        const cy = ((hud_raw >> 16) & 0xFFFF) + ((hud_raw >> 48) & 0xFFFF) / 2;
        hit_w.print(";hud={d},{d}", .{ cx, cy }) catch {};
    } else hit_w.writeAll(";hud=-") catch {};
    if (srch.open and sb.w > 0 and sb.h > 0) {
        hit_w.print(";sbar={d},{d}", .{ sb.x + @divTrunc(sb.w, 2), sb.y + @divTrunc(sb.h, 2) }) catch {};
    } else hit_w.writeAll(";sbar=-") catch {};
    if (sh.home.isActive() and sh.home.first_card_center[0] >= 0) {
        hit_w.print(";h0={d},{d}", .{ sh.home.first_card_center[0], sh.home.first_card_center[1] }) catch {};
    } else hit_w.writeAll(";h0=-") catch {};
    const hit_str = hit_buf[0..hit_w.end];

    w.print(
        "[state] seq={d} load={d} file={s} dir={s} page={d}/{d} sheet={s} scroll={d},{d} pan={d},{d} zoom={d:.2} sel={d}:{d}:{d} ",
        .{
            sh.load_seq,
            @intFromBool(sh.loading),
            file_name,
            dir_name,
            cur_page,
            tot_pages,
            sheet_name,
            @as(i32, @intFromFloat(@round(sh.scroll_x))),
            @as(i32, @intFromFloat(@round(sh.scroll_y))),
            @as(i32, @intFromFloat(@round(sh.pan_x))),
            @as(i32, @intFromFloat(@round(sh.pan_y))),
            sh.zoom,
            @intFromBool(sh.sel_active),
            @intFromBool(sh.sel_selecting),
            sc_drag,
        },
    ) catch return;
    w.print(
        "srch={d}:{d}:{d}:{d}:{d} fx={d}:{d}:{d}:{d}:{s}:{s} home={d}:{d}:{d} yt={d} theme={s} glass={s} print={s} pjump={d} trunc={d} hov={d} anim={d}:{d} static={d}x{d}{s} hit={s}\n",
        .{
            @intFromBool(srch.open),
            @intFromBool(srch.searching or srch.pending_restart),
            @intFromBool(srch.search_done),
            srch.results.len(),
            srch_act,
            @intFromBool(fx_open),
            @intFromBool(fx.scanning or fx.sorting),
            if (fx_open) fx.visible.items.len else 0,
            fx_thumbs_vis,
            @tagName(fx.sort_mode),
            fx_top,
            @intFromBool(sh.home.isActive()),
            @intFromBool(sh.home.checking),
            if (sh.home.isActive()) sh.home.items.len else 0,
            @intFromBool(sh.yt.isActive()),
            @tagName(state.themeMode()),
            @tagName(ui_theme.Mode.fromU8(state.glass_mode.load(.acquire))),
            @tagName(sh.print.phase),
            @intFromBool(sh.page_jump_open),
            @intFromBool(sh.truncation_reason.len > 0),
            if (sh.md_hover_link) |h| @as(i32, @intCast(h)) else @as(i32, -1),
            sh.anim_frame,
            @intFromBool(sh.anim_paused),
            sh.static_w,
            sh.static_h,
            // «!»: il buffer dell'immagine non ha le misure dichiarate.
            if (sh.decoded == .image and sh.static_rgba.len != @as(usize, sh.static_w) * sh.static_h * 4) "!" else "",
            hit_str,
        },
    ) catch return;

    const line = buf[0..w.end];
    if (line.len == prev_len.* and std.mem.eql(u8, line, prev[0..prev_len.*])) return;
    @memcpy(prev[0..line.len], line);
    prev_len.* = line.len;
    std.debug.print("{s}", .{line});
}

/// Stato che vive fra un giro e l'altro del render worker, raggruppato per uso.
/// Ciò che vale un solo fotogramma resta locale al giro (o in una struct di giro).
const RenderWorker = struct {
    const anim_hidden_after: u32 = 4;
    const wake_burst_ns: i96 = 8 * std.time.ns_per_ms;

    const VideoOvlTrace = struct {
        full: u32 = 0,
        band: u32 = 0,
        ns: u64 = 0,
        acc: f32 = 0,
    };

    const CleanOverlayBuf = struct {
        ptr: usize = 0,
        w: u32 = 0,
        h: u32 = 0,
        lbl_key: u64 = 0,
        hud_key: u64 = 0,
        lbl_rect: ?zrame.Rect = null,
        hud_rect: ?zrame.Rect = null,
    };

    win: *zrame.Window,
    state: *GuiAppState,
    composited_rgba: *[]align(4) u8,

    // --- Finestra e ciclo di vita del contenuto ---
    last_w: u32 = 0,
    last_h: u32 = 0,
    last_seq: u32 = 0,
    last_theme_mode: ui_theme.Mode,
    last_label_alpha: f32 = 1,
    // Taglia del framebuffer già azzerato dal loader (senza overlay): finché
    // resta la stessa si pulisce solo il riquadro dello spinner.
    loader_clean_w: u32 = 0,
    loader_clean_h: u32 = 0,
    // Taglia dell'ultimo frame intero presentato (non video/loader/dmabuf):
    // consente di consegnare il solo rettangolo dell'etichetta durante il fade.
    full_frame_w: u32 = 0,
    full_frame_h: u32 = 0,
    // Presentazioni di fila senza conferma del compositor (vedi le animazioni).
    anim_misses: u32 = 0,
    // Fotogramma dello spinner di caricamento (animazione a 60 Hz).
    spin_frame: u32 = 0,
    // PDF a schermo intero al frame precedente (per partire dalla cima all'ingresso).
    prev_pdf_fs: bool = false,
    // Proporzioni imposte alla finestra (`w << 32 | h`, 0 = libere).
    win_aspect: u64 = 0,
    // Dopo un cambio contenuto (navigazione) ripresenta per qualche frame: il
    // frame staged viene committato dal thread finestra solo su un suo "wake", e
    // se il primo redraw è differito (entrambi gli slot buffer occupati) resterebbe
    // in sospeso finché un input non risveglia il loop → la mesh/immagine "appare
    // solo dopo un click". Più present ravvicinati garantiscono il commit.
    present_pulse: u32 = 0,
    // Soglia anti-flash dello spinner: mostralo solo se il caricamento supera
    // ~120 ms (i file veloci/piccoli si aprono senza far lampeggiare il loader).
    // Sotto soglia il worker continua a mostrare il contenuto PRECEDENTE.
    load_elapsed: f64 = 0,
    was_loading: bool = false,

    // --- Testo ---
    last_text_w: u32 = 0,
    pending_text_w: u32 = 0,
    resize_quiet_s: f32 = 0,
    last_text_zoom: f32 = 0,

    // --- Video ---
    // Tracking del ramo video per il gate "presenta solo se cambia qualcosa":
    // dimensioni e alpha dei controlli all'ultimo present.
    vid_pw: u32 = 0,
    vid_ph: u32 = 0,
    vid_prev_ctrl: f32 = -1,
    // Video sul piano dmabuf: qui si compone solo l'overlay, trasparente sul video.
    // `vid_prev_gpu` coglie l'ingresso/uscita (va ripresentato subito: il poster CPU
    // coprirebbe il piano); `vid_ovl_acc` cadenza i controlli visibili a ~8 Hz.
    vid_prev_gpu: bool = false,
    vid_ovl_acc: f32 = 0,
    vid_ovl_key: u64 = 0,
    // Taglia del buffer all'ultimo present INTERO: un present della sola fascia dei
    // controlli vale solo se il resto del buffer è ancora quello.
    vid_full_w: u32 = 0,
    vid_full_h: u32 = 0,

    // --- Mesh ---
    // Ultima camera renderizzata: le mesh si ri-renderizzano SOLO quando cambia
    // (NaN iniziale ⇒ primo frame sempre reso). Senza questo il worker presenta
    // a 60 Hz all'infinito anche a mesh ferma, contendendo il socket Wayland col
    // thread di dispatch input → tasti (ESC) poco reattivi.
    last_yaw: f32 = std.math.nan(f32),
    last_pitch: f32 = std.math.nan(f32),
    last_zoom: f32 = std.math.nan(f32),
    // Mesh: render GPU solo quando cambia qualcosa (camera, taglia, contenuto); a
    // camera ferma (dissolvenza dell'etichetta, spinner, present di rinforzo) si
    // ricompone l'ultimo readback. `render` è pipelined e restituisce il frame
    // precedente: dopo l'ultimo cambio serve UN render in più (`mesh_settle`)
    // perché a schermo arrivi la camera finale. Col piano dmabuf si renderizza
    // sempre, come prima (il readback lì è stantio di proposito).
    mesh_settle: bool = false,
    last_mesh_dmabuf: bool = false,

    // --- Tempi ---
    pacer_60: zicro.time.Pacer,
    pacer_20: zicro.time.Pacer,
    // Pacer dedicato al video in riproduzione: campiona il clock più fitto (120 Hz)
    // per rilevare i confini dei frame con meno jitter → meno scatti.
    pacer_vid: zicro.time.Pacer,
    // Secondi trascorsi dall'ultimo giro: misurati in Zuer sull'orologio `awake`
    // così il passaggio tra 60 Hz e risveglio anticipato su `Wake` (#92) usa
    // sempre il tempo reale e non fa scattare le dissolvenze. Primo giro: 1/60.
    frame_dt: f32 = 1.0 / 60.0,
    last_tick_ns: i96,
    // L'ultima attesa su `render_wake` è finita per una notifica (vedi fondo ciclo).
    wake_burst: bool = false,

    // --- Font (passati sempre per puntatore, mai copiati) ---
    // Rasterizzatore monospazio (Hack) per la label del nome file in alto a destra.
    // Creato una volta e riusato; null se l'init fallisce (label semplicemente omessa).
    name_raster: ?glyph.Raster = null,
    // Testo proporzionale dei pannelli a griglia (YouTube, esploratore): corpo e dettagli.
    ui_body: ?glyph.Raster = null,
    ui_small: ?glyph.Raster = null,
    // Raster dedicato ai sottotitoli (corpo più grande della label nome file).
    sub_raster: ?glyph.Raster = null,

    // --- Traccia e stato di test ---
    // ZUER_TRACE=1: stampa ogni secondo quante ricomposizioni e per quale motivo.
    trace_on: bool,
    // ZUER_TEST_STATE=1: emette una riga `[state]` su stderr a ogni cambio stato.
    test_state_on: bool,
    last_state_buf: [1536]u8 = undefined,
    last_state_len: usize = 0,
    tr_acc: f32 = 0,
    tr: [8]u32 = @splat(0), // ticks, renders, size, file_changed, mesh, pulse, sc_tick, mesh_gpu
    tr_lock_ns: u64 = 0,
    tr_paint_ns: u64 = 0,
    tr_present_ns: u64 = 0,
    tr_bg_ns: u64 = 0,
    tr_glyph_ns: u64 = 0,
    tr_doc_frames: u32 = 0,
    tr_last_taken: u32,
    tr_last_video_shown: u32,
    tr_gpu_ns: u64 = 0,
    tr_gpu_frames: u32 = 0,
    // ZUER_TRACE: ricomposizioni dell'overlay video al secondo (piene / a fascia) e
    // tempo speso a comporle e consegnarle.
    ovl_tr: VideoOvlTrace = .{},

    // --- Percorso GPU 2D immagini (#81, Linux/Wayland; ZUER_IMAGE_GPU=0 lo spegne) ---
    img_gpu_mode: enum { off, auto, force } = .off,
    img_gpu_seen_serial: u32 = 0,
    img_gpu_open_zoom: f32 = 0,
    img_gpu_open_pan: [2]f32 = .{ 0, 0 },
    img_gpu_open_rot: u2 = 0,
    img_gpu_open_w: u32 = 0,
    img_gpu_open_h: u32 = 0,
    img_gpu_active: bool = false,
    img_gpu_verified: bool = false,
    img_gpu_base_commits: u32 = 0,
    img_gpu_parent_clean: bool = false,
    img_gpu_parent_w: u32 = 0,
    img_gpu_parent_h: u32 = 0,
    img_gpu_parent_key: u64 = 0,
    img_gpu_parent_lbl_key: u64 = 0,
    img_gpu_parent_hud_key: u64 = 0,
    img_gpu_parent_lbl_rect: ?zrame.Rect = null,
    img_gpu_parent_hud_rect: ?zrame.Rect = null,
    /// Stato per puntatore dei 3 buffer nel giro di `presentRgbaSwap` (`composited_rgba`,
    /// `staged`, `front`): consente di aggiornare etichetta e pillola HUD con
    /// `clearRectRgba` + `presentSwap` sul solo dirty-rect, senza mai azzerare né
    /// copiare i 33 MB a 4K durante zoom e pan.
    img_gpu_clean_bufs: [3]CleanOverlayBuf = @splat(.{}),
    img_gpu_clean_next: usize = 0,
    img_gpu_uploaded_key: image_gpu_mod.TexKey = .{},
    img_gpu_too_large_serial: u32 = 0,
    img_gpu_has_tex: bool = false,
    img_gpu_has_slots: bool = false,
    img_gpu_last_slots_bytes: u64 = 0,

    // --- Follow (-f, #82) ---
    // Limite di RAM e ultima sessione agganciata al watcher.
    follow_max_bytes: usize,
    follow_synced_session: u32 = 0,

    fn init(win: *zrame.Window, state: *GuiAppState, composited_rgba: *[]align(4) u8) RenderWorker {
        return .{
            .win = win,
            .state = state,
            .composited_rgba = composited_rgba,
            .last_theme_mode = state.themeMode(),
            .pacer_60 = zicro.time.Pacer.hz(state.io, 60.0),
            .pacer_20 = zicro.time.Pacer.hz(state.io, 20.0),
            .pacer_vid = zicro.time.Pacer.hz(state.io, 120.0),
            .last_tick_ns = std.Io.Clock.awake.now(state.io).nanoseconds,
            .name_raster = glyph.Raster.init(state.gpa, 13.0) catch null,
            .ui_body = glyph.Raster.initFamily(state.gpa, 14.5, .prose) catch null,
            .ui_small = glyph.Raster.initFamily(state.gpa, 12.5, .prose) catch null,
            .sub_raster = if (has_video) glyph.Raster.init(state.gpa, 17.0) catch null else null,
            .trace_on = getenv("ZUER_TRACE") != null,
            .test_state_on = getenv("ZUER_TEST_STATE") != null,
            .tr_last_taken = win.framesTaken(),
            .tr_last_video_shown = win.videoFramesShown(),
            .img_gpu_mode = blk: {
                if (comptime !native or builtin.os.tag != .linux or builtin.abi == .android) break :blk .off;
                if (getenv("ZUER_IMAGE_GPU")) |raw| {
                    const s = std.mem.sliceTo(raw, 0);
                    if (std.mem.eql(u8, s, "0")) break :blk .off;
                    if (std.mem.eql(u8, s, "1")) break :blk .force;
                }
                break :blk .auto;
            },
            .follow_max_bytes = if (state.follow) decoder_mod.maxFollowSize(state.io, state.gpa) else 0,
        };
    }

    fn deinit(self: *RenderWorker) void {
        if (self.sub_raster) |*r| r.deinit();
        if (self.ui_small) |*r| r.deinit();
        if (self.ui_body) |*r| r.deinit();
        if (self.name_raster) |*r| r.deinit();
    }

    const FollowSync = struct {
        pin_bottom: bool = false,
        buf: [std.fs.max_path_bytes]u8 = undefined,
        len: usize = 0,
        sess: u32 = 0,
        shown: u64 = 0,
        reload: bool = false,
        want_clear: bool = false,
    };

    const MeshJob = struct {
        push: ?gpu.PushConstants = null,
        voxel_push: ?gpu.VoxelPush = null,
        vt_zoom: f32 = 1.0,
        name_buf: [512]u8 = undefined,
        name_len: usize = 0,
        clickable: bool = false,
        label_hover: bool = false,
        truncated: bool = false,
        trunc_hover: bool = false,
        reuse: bool = false,

        fn active(self: *const MeshJob) bool {
            return self.push != null or self.voxel_push != null or self.reuse;
        }
    };

    const HiResWork = struct {
        free_buf: []align(4) u8 = &.{},
        launch: ?HiResReq = null,
        debouncing: bool = false,
    };

    const ImageGpuJob = struct {
        active: bool = false,
        need_draw: bool = false,
        need_upload: bool = false,
        pinned: bool = false,
        snap: image_gpu_mod.MipSnapshot = .{ .key = .{} },
        params: image_gpu_mod.RenderParams = .{
            .win_w = 0,
            .win_h = 0,
            .src_w = 0,
            .src_h = 0,
            .rotation = 0,
            .view_zoom = 1,
            .pan_x = 0,
            .pan_y = 0,
            .corner_radius = 0,
            .glass_r = 0,
            .glass_g = 0,
            .glass_b = 0,
            .glass_a = 1,
            .sheen = 0,
        },
        need_parent_present: bool = false,
        parent_dirty: ?zrame.Rect = null,
    };

    const FrameState = struct {
        w: u32,
        h: u32,
        label_alpha: f32,
        label_ch: bool,
        theme_changed: bool,
        now_loading: bool,
        mesh_moved: bool,
        mesh_dirty: bool,
        need_render: bool,
        non_label_render: bool,
        text_animating: bool = false,
        did_compose: bool = false,
        did_gpu_present: bool = false,
        frame_dirty: ?zrame.Rect = null,
        anim_running: bool = false,
        fx_need_kick: bool = false,
        iter_lock_ns: u64 = 0,
        follow_sync: FollowSync = .{},
        hires: HiResWork = .{},
        mesh: MeshJob = .{},
        img_gpu: ImageGpuJob = .{},
        want_hide_img_gpu: bool = false,
        want_release_img_tex: bool = false,
    };

    fn run(self: *RenderWorker) void {
        while (!self.win.closed) self.step();
    }

    /// Un giro del ciclo di rendering: controlla caricamento/video, aggiorna e
    /// compone il fotogramma sotto `shared.mutex`, poi esegue render GPU, present,
    /// traccia e attesa di fine giro fuori dal lock.
    fn step(self: *RenderWorker) void {
        const state = self.state;
        var follow_ev: follow_mod.Event = .none;
        defer follow_ev.deinit(state.gpa);
        // Eventuali `Decoded` ritirati da liberare DOPO l'unlock di `shared.mutex`
        // (il defer copre anche le uscite anticipate su OOM del framebuffer).
        var retired_to_free: std.ArrayList(decoder_mod.Decoded) = .empty;
        defer if (retired_to_free.items.len > 0) gui_state_mod.freeRetiredDecoded(state.gpa, &retired_to_free);

        // Dimensione FISICA del content rect (non `panel_w/h`, che sono logici):
        // su output scalati (HiDPI/frazionario) un frame logico verrebbe centrato
        // da zrame con un bordo vuoto tutt'attorno — presentando a contentPx il
        // contenuto riempie il vetro da bordo a bordo, 1:1 col puntatore.
        const cpx = self.win.contentPx();
        const cur_w = cpx.w;
        const cur_h = cpx.h;
        if (cur_w == 0 or cur_h == 0) {
            self.skipFrame20();
            return;
        }

        // Protocollo Wake (#92): snapshot PRIMA di acquisire il lock e leggere lo
        // stato; i produttori notificano DOPO aver rilasciato il lock. Così una
        // notifica arrivata in mezzo non si perde mai.
        const wake_snap = state.render_wake.prepare();
        state.shared.mutex.lockUncancelable(state.io);
        const lock_t0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;

        // Scheda informazioni aperta: segue il contenuto (navigazione, pagina PDF).
        if (state.shared.info and state.shared.info_card.seq != state.shared.load_seq) {
            info_popup.build(state);
            state.shared.file_changed = true;
        }

        updateWindowAspectLocked(state, self.win, &self.win_aspect);

        // Traccia da quanto dura il caricamento per la soglia anti-flash.
        const now_loading = state.shared.loading;
        if (now_loading and !self.was_loading) self.load_elapsed = 0;
        self.load_elapsed = if (now_loading) self.load_elapsed + self.frame_dt else 0;
        self.was_loading = now_loading;
        // Inattività per l'auto-hide dell'etichetta nome file (reset da input/nav).
        state.shared.ui_idle_s += self.frame_dt;
        print_mod.tick(&state.shared, self.frame_dt);
        const label_alpha = labelAlpha(state.shared.ui_idle_s);
        const label_ch = !state.shared.home.isActive() and @abs(label_alpha - self.last_label_alpha) > 0.002;

        // Caricamento in corso da oltre la soglia: anima lo spinner a 60 Hz.
        if (now_loading and self.load_elapsed >= 0.12) {
            self.runLoaderUnlocking(cur_w, cur_h);
            return;
        }

        // Video e audio: percorso dedicato (solo con `has_video` attivo a comptime).
        const media_active = has_video and state.video.isActive();
        if (media_active != state.media_active.load(.monotonic)) {
            state.media_active.store(media_active, .release);
            state.style_dirty.store(true, .release);
            state.shared.file_changed = true; // il present sveglia `on_draw`
        }
        if (comptime has_video) {
            if (media_active) {
                self.runMediaUnlocking(cur_w, cur_h, label_alpha, label_ch);
                return;
            }
        }

        var f = self.beginFrameLocked(cur_w, cur_h, label_alpha, label_ch, now_loading);
        // Se il piano GPU era in attesa della verifica `importVerified`, appena il
        // primo commit è passato serve un giro per svuotare il buffer finestra.
        if (self.img_gpu_active and !self.img_gpu_verified and self.win.videoFramesShown() != self.img_gpu_base_commits) {
            self.img_gpu_verified = true;
            self.img_gpu_parent_clean = false;
            f.need_render = true;
            f.non_label_render = true;
        }
        self.pollFollowLocked(&f, &follow_ev, &retired_to_free);
        self.updateTextLocked(&f, &retired_to_free);

        // Rilascia texture e slot dmabuf appena si lascia un'immagine opaca (testo,
        // mesh, alpha, animazione, ecc.) così tutta la VRAM torna subito libera.
        const opaque_img_now = !state.shared.is_mesh and !state.shared.is_text and
            state.shared.decoded == .image and !state.shared.static_has_alpha and !state.shared.anim_active and
            state.shared.static_w > 0 and state.shared.static_h > 0;
        if (!opaque_img_now and (self.img_gpu_has_tex or (self.img_gpu_has_slots and !self.img_gpu_active))) {
            f.want_release_img_tex = true;
        }

        if (f.need_render) {
            self.loader_clean_w = 0;
            state.shared.file_changed = false;
            self.last_w = cur_w;
            self.last_h = cur_h;

            if (!ensureFramebuffer(state.gpa, self.composited_rgba, cur_w, cur_h, "frame")) {
                self.full_frame_w = 0;
                state.shared.file_changed = true;
                state.shared.mutex.unlock(state.io);
                self.skipFrame20();
                return;
            }

            if (!f.non_label_render and f.label_ch and self.full_frame_w == cur_w and self.full_frame_h == cur_h and
                !self.last_mesh_dmabuf and !self.img_gpu_active and !state.shared.fx.isActive() and !state.shared.yt.isActive() and !state.shared.home.isActive() and
                !state.shared.search.open and !state.shared.help and !state.shared.info and state.shared.print.phase == .none)
            {
                if (self.name_raster) |*r| {
                    f.frame_dirty = filenameLabelRect(cur_w, cur_h, r, gui_state_mod.labelName(state), !state.shared.is_mesh and print_mod.printable(state), state.shared.truncation_reason.len > 0);
                }
            }

            if (native and state.shared.is_mesh) {
                if (self.img_gpu_active) f.want_hide_img_gpu = true;
                self.sampleMeshLocked(&f);
            } else if (state.shared.is_text) {
                if (self.img_gpu_active) f.want_hide_img_gpu = true;
                self.paintTextLocked(cur_w, cur_h);
            } else if (self.trySampleImageGpuLocked(&f, cur_w, cur_h, label_alpha)) {
                // Gestito dal percorso GPU 2D fuori dal lock.
            } else {
                if (self.img_gpu_active) f.want_hide_img_gpu = true;
                self.paintImageLocked(cur_w, cur_h);
            }

            // Nome file in alto a destra (monospazio) e overlay sopra ogni contenuto.
            // Nei rami mesh e immagine GPU il frame/overlay si completa fuori dal lock
            // o solo quando il buffer della finestra cambia davvero.
            if (!f.mesh.active() and !f.img_gpu.active) {
                self.drawCpuLabelAndOverlaysLocked(cur_w, cur_h, label_alpha);
                f.did_compose = true;
            }
        }

        f.hires = self.updateHiResLocked(cur_w, cur_h);

        if (self.test_state_on) emitTestStateLocked(state, &self.last_state_buf, &self.last_state_len);
        f.anim_running = state.shared.anim_active and !state.shared.anim_paused;
        f.fx_need_kick = state.shared.fx.need_kick;
        if (self.trace_on) f.iter_lock_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - lock_t0));
        state.shared.mutex.unlock(state.io);

        // Lavoro post-lock: watcher follow, buffer hires/retired, job miniature.
        if (f.follow_sync.len > 0) {
            state.follow_watcher.setTarget(state.io, state.gpa, f.follow_sync.buf[0..f.follow_sync.len], f.follow_sync.sess, f.follow_sync.shown, self.follow_max_bytes, f.follow_sync.reload);
        } else if (f.follow_sync.want_clear) {
            state.follow_watcher.clearTarget(state.io, state.gpa);
        }
        if (f.hires.free_buf.len > 0) state.gpa.free(f.hires.free_buf);
        if (f.hires.launch) |req| spawnHiResWorker(state, req);
        if (f.fx_need_kick) file_explorer.kickWorkers(state);
        if (retired_to_free.items.len > 0) {
            gui_state_mod.freeRetiredDecoded(state.gpa, &retired_to_free);
            retired_to_free = .empty;
        }

        if (comptime native) {
            if (f.want_release_img_tex) self.releaseImageGpuTexture();
            if (f.mesh.active()) self.renderAndComposeMesh(&f);
            if (f.img_gpu.active) self.renderAndPresentImageGpu(&f);
        }

        if (f.did_compose) self.presentFrame(&f);
        if (f.want_hide_img_gpu and self.img_gpu_active) {
            // Il fotogramma CPU pieno è già stato consegnato (e preso dal thread
            // finestra): ora si può nascondere il piano dmabuf senza lampi.
            self.win.hideVideo();
            self.img_gpu_active = false;
            self.img_gpu_verified = false;
            self.img_gpu_parent_clean = false;
            if (comptime native) {
                if (f.want_release_img_tex) self.releaseImageGpuTexture();
            }
        }
        if (self.trace_on) self.recordAndPrintTrace(&f);

        const active_60 = f.mesh_moved or f.text_animating or self.present_pulse > 0 or f.now_loading or f.anim_running or f.hires.debouncing;
        self.waitEndOfIter(wake_snap, active_60);
    }

    /// Attesa a 20 Hz usata dai rami che saltano il fotogramma (finestra 0×0 o
    /// OOM del framebuffer). Chiamata SENZA `shared.mutex`.
    fn skipFrame20(self: *RenderWorker) void {
        // Clamp: alternando pacer_60/pacer_20 quello inattivo ha `last` vecchio e
        // restituisce un dt enorme al primo tick → il fade delle barre scatterebbe.
        self.frame_dt = @min(0.1, @as(f32, @floatCast(self.pacer_20.tick())));
        self.last_tick_ns = std.Io.Clock.awake.now(self.state.io).nanoseconds;
    }

    /// Ramo spinner di caricamento (oltre 120 ms): anima a 60 Hz finché `applyDecoded`
    /// non azzera `loading`. Chiamata con `shared.mutex` ACQUISITO e restituita con
    /// `shared.mutex` RILASCIATO (rilasciato prima del disegno quando non ci sono
    /// overlay aperti, o subito dopo `drawOverlaysLocked`). Non aggiorna `frame_dt`.
    fn runLoaderUnlocking(self: *RenderWorker, cur_w: u32, cur_h: u32) void {
        const state = self.state;
        print_mod.button.store(0, .monotonic);
        gui_state_mod.label_rect.store(0, .monotonic);
        gui_state_mod.trunc_badge_rect.clear();
        gui_state_mod.pdf_hud_rect.clear();
        // Fuori dal lock: lo spinner tocca solo il framebuffer del worker (che
        // ne è l'unico proprietario) e `presentRgba` COPIA subito il frame nel
        // mailbox di zrame (`chrome.stageFrame`, thread-safe) — nessuno stato
        // condiviso in gioco, i callback input non restano bloccati.
        //
        // Con un overlay aperto (esploratore, ricerca YouTube) il lock invece
        // si tiene: l'overlay va disegnato sopra lo spinner, e legge lo stato
        // condiviso. Prima qui non si disegnava: per tutto il caricamento
        // frecce e Invio agivano su una griglia che non si vedeva.
        const overlay_open = state.shared.fx.isActive() or state.shared.yt.isActive();
        if (!overlay_open) state.shared.mutex.unlock(state.io);
        if (!ensureFramebuffer(state.gpa, self.composited_rgba, cur_w, cur_h, "loader")) {
            self.loader_clean_w = 0;
            if (overlay_open) state.shared.mutex.unlock(state.io);
            self.skipFrame20();
            return;
        }
        const bbox_only = !overlay_open and self.loader_clean_w == cur_w and self.loader_clean_h == cur_h;
        drawLoader(self.composited_rgba.*, cur_w, cur_h, self.spin_frame, bbox_only, state.uiTheme());
        if (overlay_open) {
            self.loader_clean_w = 0;
            self.full_frame_w = 0;
            var ov_spin = self.spin_frame;
            drawOverlaysLocked(state, self.composited_rgba.*, cur_w, cur_h, &self.name_raster, &self.ui_body, &self.ui_small, &ov_spin, false, self.win.fullscreen, self.win.scaleFactor(), false);
            state.shared.mutex.unlock(state.io);
        } else {
            self.loader_clean_w = cur_w;
            self.loader_clean_h = cur_h;
            self.full_frame_w = 0;
        }
        self.win.presentRgba(cur_w, cur_h, self.composited_rgba.*);
        if (self.img_gpu_active) {
            _ = self.win.waitFrameTaken(50);
            self.win.hideVideo();
            self.img_gpu_active = false;
            self.img_gpu_verified = false;
            self.img_gpu_parent_clean = false;
        }
        self.spin_frame +%= 1;
        _ = self.pacer_60.tick();
        self.last_tick_ns = std.Io.Clock.awake.now(state.io).nanoseconds;
    }

    /// Ramo video e audio (solo con `has_video`): avanza la riproduzione, compone
    /// il frame e gli overlay, rilascia `shared.mutex` PRIMA di `presentRgbaRegion`
    /// e `waitFrame`, poi avanza `frame_dt` dal pacer a 120 Hz (attivo) o 20 Hz (pausa).
    /// Chiamata con `shared.mutex` ACQUISITO e restituita con `shared.mutex` RILASCIATO.
    fn runMediaUnlocking(self: *RenderWorker, cur_w: u32, cur_h: u32, label_alpha: f32, label_ch: bool) void {
        const state = self.state;
        const win = self.win;
        print_mod.button.store(0, .monotonic);
        gui_state_mod.label_rect.store(0, .monotonic);
        gui_state_mod.trunc_badge_rect.clear();
        gui_state_mod.pdf_hud_rect.clear();
        self.loader_clean_w = 0;
        self.full_frame_w = 0;
        const vs = &state.video;
        if (!ensureFramebuffer(state.gpa, self.composited_rgba, cur_w, cur_h, "video")) {
            state.shared.mutex.unlock(state.io);
            self.skipFrame20();
            return;
        }
        // Audio-only (mp3, wav…): nessun frame video da decodificare, il
        // "frame" è l'oscilloscopio disegnato più sotto direttamente nel buffer
        // finestra. `static_w/h` seguono la finestra così il fit-rect è pieno e
        // l'hit-test dei controlli (che usa le stesse dimensioni) resta corretto.
        if (!vs.audio_only) if (vs.decoder) |dec| {
            if (dec.engineLost()) nav.restartLostEngineLocked(state) else if (dec.takeStreamFailed()) |at| {
                if (!yt_backend.streamFailed(state, at)) nav.streamFailedLocked(state);
            }
        };
        const audio_only = vs.audio_only;
        // Taglia di presentazione al produttore: i prossimi frame arrivano
        // già alla dimensione del fit-rect (scalati con filtro di qualità nel
        // decoder / da mpv), niente ricampionamento nearest nel compose.
        if (!audio_only) {
            if (vs.decoder) |dec| {
                const tf = videomod.videoFitRect(cur_w, cur_h, state.shared.static_w, state.shared.static_h);
                dec.setTargetSize(tf.w, tf.h);
                // Video che riempie la finestra: i suoi angoli sono quelli della
                // finestra, da arrotondare come per ogni altro contenuto.
                const fills = tf.w + 1 >= cur_w and tf.h + 1 >= cur_h;
                dec.setCornerRadius(if (fills) win.contentCornerPx() else 0);
            }
        }
        videomod.applyPitch(vs, state.shared.audio_pitch);
        const new_frame = if (audio_only) blk: {
            const nf = videomod.advanceAudio(vs, self.frame_dt);
            state.shared.static_w = cur_w;
            state.shared.static_h = cur_h;
            break :blk nf;
        } else videomod.advanceVideo(.{
            .gpa = state.gpa,
            .rgba = &state.shared.static_rgba,
            .w = &state.shared.static_w,
            .h = &state.shared.static_h,
        }, vs, self.frame_dt);
        // Stream YouTube: qualità Auto che sale con la vista, coda a fine video.
        yt_backend.tickStream(state, cur_h, self.frame_dt);
        // Auto-hide: controlli visibili in pausa, durante lo scrubbing o entro
        // 2.5 s dall'ultimo movimento del mouse; poi sfumano (fade ~8/s).
        vs.idle_s += self.frame_dt;
        const want: f32 = if (!vs.playing or vs.scrubbing or vs.idle_s < 2.5) 1.0 else 0.0;
        vs.controls += (want - vs.controls) * @min(1.0, self.frame_dt * 8.0);
        // La coda dell'esponenziale (invisibile) costerebbe un present per tick.
        if (@abs(want - vs.controls) < 0.03) vs.controls = want;
        // Presenta solo se è cambiato qualcosa: nuovo frame, resize, oppure
        // l'alpha dei controlli si sta muovendo. In pausa a controlli fermi
        // non ricomponiamo (niente 60 Hz sprecati sullo stesso fotogramma).
        // L'overlay YouTube conta come cambiamento: digitazione/selezione
        // arrivano via `file_changed` (consumato qui: il ramo normale non
        // gira finché il video è attivo), lo spinner anima da sé.
        const size_ch = (cur_w != self.vid_pw or cur_h != self.vid_ph);
        const ctrl_ch = @abs(vs.controls - self.vid_prev_ctrl) > 0.002;
        const yt_active = state.shared.yt.isActive();
        const yt_anim = yt_active and (state.shared.yt.searching or state.shared.yt.opening);
        const yt_ch = state.shared.file_changed;
        state.shared.file_changed = false;
        const gpu_video = !audio_only and if (vs.decoder) |d| d.gpuPresenting() else false;
        const gpu_ch = gpu_video != self.vid_prev_gpu;
        self.vid_ovl_acc += self.frame_dt;
        // Si ricompone quando cambia ciò che i controlli mostrano (secondo o
        // pixel del cursore: avanzamento, o un seek anche in pausa), al più a
        // 8 Hz — su un video lungo il cursore si muove di rado.
        const ovl_key: u64 = if (vs.dur_s > 0) @as(u64, @intFromFloat(@max(0, vs.pos_s))) << 32 | @as(u64, @intFromFloat(@max(0, vs.pos_s / vs.dur_s) * @as(f64, @floatFromInt(cur_w)))) else 0;
        const ovl_tick = gpu_video and vs.controls > 0.01 and self.vid_ovl_acc >= 1.0 / 8.0 and ovl_key != self.vid_ovl_key;
        // Temporizzatore del micro-HUD sul video (tonalità, «Copiato», ecc.):
        // nessun ridisegno finché è fermo opaco; ridisegna solo nel fade e allo scadere.
        var vid_hud_ch = false;
        if (state.shared.hud_kind != .none) {
            state.shared.link_msg_s -= self.frame_dt;
            if (state.shared.link_msg_s <= 0) {
                gui_state_mod.clearLinkMsgLocked(state);
                vid_hud_ch = true;
            } else if (hud_mod.isFading(state.shared.link_msg_s)) {
                vid_hud_ch = true;
            }
        }
        const do_present = new_frame or size_ch or ctrl_ch or vs.scrubbing or yt_ch or yt_anim or label_ch or gpu_ch or ovl_tick or vid_hud_ch;
        const only_tick = ovl_tick and !(new_frame or size_ch or ctrl_ch or vs.scrubbing or yt_ch or yt_anim or label_ch or gpu_ch or vid_hud_ch);
        const band_only = only_tick and !yt_active and !state.shared.yt.subs_on and !state.shared.fx.isActive() and !state.shared.help and !state.shared.info;
        const only_label = label_ch and !(new_frame or size_ch or ctrl_ch or vs.scrubbing or yt_ch or yt_anim or gpu_ch or ovl_tick or vid_hud_ch);
        const label_only_vid = gpu_video and only_label and !yt_active and !state.shared.yt.subs_on and !state.shared.fx.isActive() and !state.shared.help and !state.shared.info and state.shared.print.phase == .none and state.shared.hud_kind == .none;
        var pres_dirty: ?zrame.Rect = null;
        if (do_present) self.last_label_alpha = label_alpha;
        var pres_w: u32 = 0;
        var pres_h: u32 = 0;
        const ovl_t0 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
        if (do_present) {
            const pres = self.composeMediaFrameLocked(cur_w, cur_h, audio_only, gpu_video, band_only, label_only_vid, label_alpha, ovl_key);
            pres_w = pres.w;
            pres_h = pres.h;
            pres_dirty = pres.dirty;
        }
        // Stato del pacer campionato ANCORA sotto lock (il worker lo rilegge
        // dopo l'unlock); il catch-up post-seek conta come "busy" così il
        // recupero prosegue a 120 Hz anche in pausa.
        const busy = vs.playing or vs.scrubbing or vs.settle_seek or ctrl_ch or yt_anim;
        state.shared.mutex.unlock(state.io);
        // Present FUORI dal lock: sul piano dmabuf (`gpu_video`) resta la copia
        // (`presentRgbaRegion`) così `band_only` e `label_only_vid` ritrovano il
        // loro buffer; su video via CPU e oscilloscopio il buffer è ridipinto
        // tutto e si scambia senza copia (`presentSwap`).
        if (do_present) {
            if (gpu_video) {
                win.presentRgbaRegion(pres_w, pres_h, self.composited_rgba.*, pres_dirty);
            } else {
                self.presentSwap(pres_w, pres_h, pres_dirty);
            }
        }
        if (self.img_gpu_active) {
            if (!gpu_video) {
                _ = win.waitFrameTaken(50);
                win.hideVideo();
            }
            self.img_gpu_active = false;
            self.img_gpu_verified = false;
            self.img_gpu_parent_clean = false;
        }
        if (comptime native) {
            if (self.img_gpu_has_tex or self.img_gpu_has_slots) self.releaseImageGpuTexture();
        }
        if (self.trace_on) {
            if (do_present) {
                if (pres_dirty != null) self.ovl_tr.band += 1 else self.ovl_tr.full += 1;
                self.ovl_tr.ns += @intCast(std.Io.Clock.awake.now(state.io).nanoseconds - ovl_t0);
            }
            self.ovl_tr.acc += self.frame_dt;
            if (self.ovl_tr.acc >= 1.0) {
                const n = self.ovl_tr.full + self.ovl_tr.band;
                std.debug.print("[trace] overlay video: piene={d} fascia={d} ms_totali={d:.1} ms_medi={d:.2}\n", .{ self.ovl_tr.full, self.ovl_tr.band, @as(f64, @floatFromInt(self.ovl_tr.ns)) / 1e6, if (n > 0) @as(f64, @floatFromInt(self.ovl_tr.ns)) / 1e6 / @as(f64, @floatFromInt(n)) else 0 });
                self.ovl_tr = .{};
            }
        }
        // Vsync: dopo un present in riproduzione, attendi il frame callback
        // del compositor (zrame.waitFrame) così la fase del loop si aggancia
        // al repaint reale — il frame appena committato viene mostrato al
        // refresh e il successivo parte da lì. Il pacer subito dopo NON
        // dorme oltre (fa resync senza burst) e fornisce solo il dt. Su
        // Win32/finestra occlusa waitFrame ritorna subito o a timeout e
        // resta il solo pacing software di prima.
        // Anche l'audio si aggancia al vsync via waitFrame: è LUI a dare la
        // cadenza fluida (~refresh dello schermo), il pacer sotto fornisce solo
        // il dt. Saltarlo (com'era) lasciava l'oscilloscopio al solo pacer
        // software → present non sincronizzati col compositor e scatti percepiti.
        if (do_present and busy) _ = win.waitFrame(20);
        // In riproduzione: clock a 120 Hz così, dopo il waitFrame (vsync), il
        // pacer NON dorme oltre e fornisce solo il dt. A riposo (pausa, controlli
        // fermi) 20 Hz. Video e audio condividono lo stesso percorso.
        self.frame_dt = @min(0.1, @as(f32, @floatCast(if (busy) self.pacer_vid.tick() else self.pacer_20.tick())));
        self.last_tick_ns = std.Io.Clock.awake.now(state.io).nanoseconds;
    }

    const MediaPresent = struct { w: u32, h: u32, dirty: ?zrame.Rect };

    /// Compone un fotogramma video/audio (o solo fascia controlli / etichetta su
    /// piano dmabuf) nel framebuffer. Chiamata e restituita con `shared.mutex`.
    fn composeMediaFrameLocked(
        self: *RenderWorker,
        cur_w: u32,
        cur_h: u32,
        audio_only: bool,
        gpu_video: bool,
        band_only: bool,
        label_only_vid: bool,
        label_alpha: f32,
        ovl_key: u64,
    ) MediaPresent {
        const state = self.state;
        const vs = &state.video;
        const composited_rgba = self.composited_rgba;
        const vid_clickable = state.shared.source == .file and state.shared.current_file_path.len > 0;
        const vid_label_hover = state.shared.label_hover;
        var pres_dirty: ?zrame.Rect = null;
        // Buffer STRETTO in aspect-fit: zrame lo centra nel vetro e ne arrotonda
        // gli angoli col solito content_radius — stesso frame di ogni altro tipo
        // di file (nessun percorso speciale per il video).
        const fr = videomod.videoFitRect(cur_w, cur_h, state.shared.static_w, state.shared.static_h);
        var label_only_done = false;
        if (label_only_vid and fr.w == self.vid_full_w and fr.h == self.vid_full_h) {
            if (self.name_raster) |*r| {
                const lname = gui_state_mod.labelName(state);
                if (filenameLabelRect(fr.w, fr.h, r, lname, false, false)) |lr| {
                    // Se il frame video è basso e il riquadro dell'etichetta
                    // invade la fascia dei controlli visibili, ridisegna il
                    // frame intero per non cancellare un pezzo dei controlli.
                    const ctrl_top = if (vs.controls > 0.01) fr.h -| videomod.controlsBandRows(fr.h) else fr.h;
                    if (lr.y + lr.h <= ctrl_top) {
                        clearRectRgba(composited_rgba.*, fr.w, lr);
                        drawFilenameLabel(composited_rgba.*, fr.w, fr.h, r, lname, label_alpha, null, vid_clickable, vid_label_hover, false, false, state.uiTheme(), true);
                        pres_dirty = lr;
                        label_only_done = true;
                    }
                }
            }
        }
        if (!label_only_done) {
            if (audio_only) {
                // Oscilloscopio disegnato a piena finestra (fr = cur_w×cur_h):
                // niente static_rgba/composeFrame, si dipinge diretto nel buffer.
                videomod.drawOscilloscope(composited_rgba.*, fr.w, fr.h, vs);
            } else if (gpu_video and band_only and fr.w == self.vid_full_w and fr.h == self.vid_full_h) {
                const rows = videomod.controlsBandRows(fr.h);
                @memset(composited_rgba.*[@as(usize, fr.w) * (fr.h - rows) * 4 .. @as(usize, fr.w) * fr.h * 4], 0);
                pres_dirty = .{ .x = 0, .y = fr.h - rows, .w = fr.w, .h = rows };
            } else if (gpu_video) {
                // Il frame è già a schermo (subsurface dmabuf, sotto la finestra):
                // qui solo trasparenza, su cui vanno controlli e overlay.
                @memset(composited_rgba.*[0 .. @as(usize, fr.w) * fr.h * 4], 0);
            } else {
                // composeFrame copre l'intero buffer fr.w×fr.h (interno + margini
                // azzerati riga per riga): nessun memset preventivo.
                compose.composeFrame(composited_rgba.*, fr.w, fr.h, state.shared.static_rgba, state.shared.static_w, state.shared.static_h, 0, 1.0, 0.0, 0.0, null, false, .checker);
            }
            const raster: ?*glyph.Raster = if (self.name_raster) |*r| r else null;
            // Sottotitoli YouTube (toggle `c`): cue corrente sopra i controlli,
            // sotto ogni overlay. Stato letto sotto lock (siamo dentro `mutex`).
            if (!audio_only and state.shared.yt.subs_on) {
                if (yt_backend.currentSubText(state, vs.pos_s)) |sub_txt| {
                    if (self.sub_raster) |*r| videomod.drawSubtitle(composited_rgba.*, fr.w, fr.h, r, sub_txt);
                }
            }
            // Fascia trasparente sotto i controlli: piano dmabuf e nessun sottotitolo
            // (disegnato prima, può cadere nelle righe dello scrim).
            videomod.drawVideoControls(composited_rgba.*, fr.w, fr.h, vs, raster, gpu_video and !state.shared.yt.subs_on);
            // Fuori dalla fascia dei controlli il buffer è già quello buono.
            if (pres_dirty == null) {
                if (self.name_raster) |*r| drawFilenameLabel(composited_rgba.*, fr.w, fr.h, r, gui_state_mod.labelName(state), label_alpha, null, vid_clickable, vid_label_hover, false, false, state.uiTheme(), true);
                self.vid_full_w = fr.w;
                self.vid_full_h = fr.h;
            }
            drawOverlaysLocked(state, composited_rgba.*, fr.w, fr.h, &self.name_raster, &self.ui_body, &self.ui_small, &self.spin_frame, true, self.win.fullscreen, self.win.scaleFactor(), true);
        }
        self.vid_pw = cur_w;
        self.vid_ph = cur_h;
        self.vid_prev_ctrl = vs.controls;
        self.vid_prev_gpu = gpu_video;
        self.vid_ovl_acc = 0;
        self.vid_ovl_key = ovl_key;
        return .{ .w = fr.w, .h = fr.h, .dirty = pres_dirty };
    }

    /// Valuta i trigger di ridisegno del giro normale (tema, taglia, camera mesh,
    /// pulse, spinner overlay, micro-HUD, dissolvenza etichetta) e aggiorna i
    /// contatori di traccia. Chiamata e restituita con `shared.mutex`.
    fn beginFrameLocked(self: *RenderWorker, cur_w: u32, cur_h: u32, label_alpha: f32, label_ch: bool, now_loading: bool) FrameState {
        const state = self.state;
        const cur_theme = state.themeMode();
        const theme_changed = cur_theme != self.last_theme_mode;
        if (theme_changed) self.last_theme_mode = cur_theme;
        const size_changed = (cur_w != self.last_w or cur_h != self.last_h);
        // La mesh va ridisegnata solo se la camera è cambiata (drag/zoom).
        const mesh_moved = state.shared.is_mesh and
            (state.shared.yaw != self.last_yaw or state.shared.pitch != self.last_pitch or state.shared.zoom != self.last_zoom);
        const mesh_dirty = state.shared.is_mesh and (mesh_moved or size_changed or state.shared.file_changed);
        // Lasciata la mesh (o in modalità voxel): niente render di assestamento.
        if (!state.shared.is_mesh) self.mesh_settle = false;
        var need_render = size_changed or state.shared.file_changed or mesh_moved or self.mesh_settle or theme_changed;
        // Un cambio contenuto arma qualche present di rinforzo (vedi present_pulse).
        if (state.shared.file_changed) self.present_pulse = 4;
        if (self.present_pulse > 0) need_render = true;
        // Spinner dell'overlay YouTube, dell'esploratore file o della barra di ricerca.
        if (state.shared.yt.isActive() and (state.shared.yt.searching or state.shared.yt.opening)) need_render = true;
        var text_animating = false;
        if (state.shared.fx.isActive() and (state.shared.fx.scanning or state.shared.fx.sorting)) {
            need_render = true;
            text_animating = true;
        }
        if (state.shared.home.isActive() and state.shared.home.checking and state.shared.home.items.len == 0) {
            need_render = true;
            text_animating = true;
        }
        if (state.shared.search.open and (state.shared.search.searching or state.shared.search.pending_restart)) {
            need_render = true;
            text_animating = true;
        }
        // Temporizzatore del micro-HUD (zoom, tonalità, «Copiato», pagina PDF,
        // avvisi): fermo opaco non ridisegna; anima solo nel fade finale (0.5 s)
        // e poi azzera in un solo frame → zero ridisegni a riposo (#89).
        if (state.shared.hud_kind != .none and !state.shared.page_jump_open) {
            state.shared.link_msg_s -= self.frame_dt;
            if (state.shared.link_msg_s <= 0) {
                gui_state_mod.clearLinkMsgLocked(state);
                need_render = true;
            } else if (hud_mod.isFading(state.shared.link_msg_s)) {
                need_render = true;
                text_animating = true;
            }
        }
        // Se il solo motivo del ridisegno è la dissolvenza dell'etichetta nome-file,
        // possiamo passare il suo riquadro come dirty-rect a `presentRgbaRegion`:
        // `stageFrameRegion` copia comunque il frame nel mailbox, ma il backend
        // finestra ricompone e danneggia solo quel rettangolo a 60 Hz.
        const non_label_render = need_render;
        // Dissolvenza dell'etichetta: ridisegna (a 60 Hz) finché l'alpha cambia.
        if (label_ch) {
            need_render = true;
            text_animating = true;
        }
        if (self.trace_on) {
            self.tr[0] += 1;
            if (size_changed) self.tr[2] += 1;
            if (state.shared.file_changed) self.tr[3] += 1;
            if (mesh_moved) self.tr[4] += 1;
            if (self.present_pulse > 0) self.tr[5] += 1;
        }
        return .{
            .w = cur_w,
            .h = cur_h,
            .label_alpha = label_alpha,
            .label_ch = label_ch,
            .theme_changed = theme_changed,
            .now_loading = now_loading,
            .mesh_moved = mesh_moved,
            .mesh_dirty = mesh_dirty,
            .need_render = need_render,
            .non_label_render = non_label_render,
            .text_animating = text_animating,
        };
    }

    /// Modalità follow (-f, #82): applica gli eventi già letti fuori dal lock dal
    /// thread dedicato (`follow_watcher`) e prepara l'eventuale riallineamento del
    /// watcher da eseguire dopo l'unlock. Chiamata e restituita con `shared.mutex`
    /// (`applyFollowEvent` può rilasciarlo temporaneamente per allocazioni/tagli).
    fn pollFollowLocked(
        self: *RenderWorker,
        f: *FrameState,
        follow_ev: *follow_mod.Event,
        retired_to_free: *std.ArrayList(decoder_mod.Decoded),
    ) void {
        const state = self.state;
        if (!state.follow or state.shared.loading) return;
        const path = state.shared.current_file_path;
        // Una voce d'archivio (`log.zip#a.txt`) non cresce: seguirne il contenitore
        // accoderebbe al testo i byte compressi.
        const followable = state.shared.is_text and state.shared.decoded == .text and
            state.shared.source == .file and path.len > 0 and path.len <= f.follow_sync.buf.len and
            decoder_mod.stripFragment(path).len == path.len;
        if (followable) {
            const session = state.shared.follow_session;
            if (self.follow_synced_session == session and state.follow_watcher.hasPending()) {
                follow_ev.* = state.follow_watcher.takeEvent(state.io);
                const fo = applyFollowEvent(state, follow_ev, f.h, self.follow_max_bytes, retired_to_free);
                if (fo.changed) {
                    f.need_render = true;
                    f.non_label_render = true;
                    f.follow_sync.pin_bottom = fo.pin_bottom;
                }
                if (fo.lost) {
                    f.follow_sync.reload = true;
                    self.follow_synced_session = 0;
                }
                // `applyFollowEvent` può rilasciare il lock: se intanto è cambiato file,
                // `path` è già stato liberato. Il giro dopo riparte dal file nuovo.
                if (state.shared.follow_session != session) return;
            }
            if (self.follow_synced_session != state.shared.follow_session and state.shared.decoded == .text) {
                @memcpy(f.follow_sync.buf[0..path.len], path);
                f.follow_sync.len = path.len;
                f.follow_sync.sess = state.shared.follow_session;
                f.follow_sync.shown = state.shared.decoded.text.len;
                self.follow_synced_session = state.shared.follow_session;
            }
        } else if (self.follow_synced_session != 0) {
            f.follow_sync.want_clear = true;
            self.follow_synced_session = 0;
        }
    }

    /// Aggiornamento del testo: debounce e relayout (`rasterizeText`, che rilascia
    /// e riprende `shared.mutex` col pin di `decoded`), geometria e tick delle
    /// scrollbar, pin al fondo di `-f`, salto ricerca/ancora/ripristino e hover
    /// sui link Markdown. Chiamata e restituita con `shared.mutex`.
    fn updateTextLocked(
        self: *RenderWorker,
        f: *FrameState,
        retired_to_free: *std.ArrayList(decoder_mod.Decoded),
    ) void {
        const state = self.state;
        const cur_w = f.w;
        const cur_h = f.h;
        // I blocchi del markdown (`MdParsed`) servono finché il markdown è sullo
        // schermo: lasciato per un'immagine o un video, si liberano subito.
        if (state.shared.decoded != .markdown) state.md_parsed.deinit();
        if (!state.shared.is_text) {
            if (state.shared.md_hover_link != null) state.shared.md_hover_link = null;
            if (state.shared.pending_post_load.stage == .committed and !state.shared.loading) {
                state.shared.pending_post_load.clear(state.gpa);
            }
            return;
        }
        // (Ri)compone il testo quando cambiano larghezza finestra, zoom o
        // file: un solo tentativo per cambio di parametri (evita di ripetere
        // il layout a 20 Hz se qualcosa fallisce in modo persistente).
        // Il layout/raster pesante avviene FUORI dal lock (rasterizeText
        // rilascia e riacquisisce `shared.mutex` col pin di `decoded`):
        // `last_seq` va catturato PRIMA — se il contenuto cambia durante la
        // finestra senza lock, il mismatch con load_seq rifà il raster.
        // Il raster ora avviene in pixel FISICI (cur_w = contentPx): il corpo va
        // moltiplicato per la scala della superficie o il testo rimpicciolirebbe
        // sugli output HiDPI (stessa dimensione visiva di prima, ma nitida).
        const tz = std.math.clamp(state.shared.zoom, text_zoom_min, text_zoom_max) * self.win.scaleFactor();
        const must_relayout = self.last_text_w == 0 or self.last_text_zoom != tz or self.last_seq != state.shared.load_seq or f.theme_changed;
        var do_relayout = must_relayout;
        if (!must_relayout and self.last_text_w != cur_w) {
            if (cur_w != self.pending_text_w) {
                self.pending_text_w = cur_w;
                self.resize_quiet_s = 0;
            } else {
                self.resize_quiet_s += self.frame_dt;
            }
            const dw: u32 = if (cur_w > self.last_text_w) cur_w - self.last_text_w else self.last_text_w - cur_w;
            // Evita di re-impaginare il documento a ogni pixel di drag: aggiorna
            // subito su salti grandi (≥ 48 px) o dopo ~120 ms di quiete; nel
            // frattempo il frame ridisegna il layout corrente senza scatti.
            if (dw >= 48 or self.resize_quiet_s >= 0.12) do_relayout = true;
        } else {
            self.pending_text_w = cur_w;
            self.resize_quiet_s = 0;
        }
        if (do_relayout) {
            const preserve_sel = f.theme_changed and self.last_text_w == cur_w and self.last_text_zoom == tz and self.last_seq == state.shared.load_seq;
            self.last_seq = state.shared.load_seq;
            var rast_retired = rasterizeText(state, cur_w, tz, preserve_sel);
            appendRetiredList(state.gpa, retired_to_free, &rast_retired);
            self.last_text_w = cur_w;
            self.last_text_zoom = tz;
            self.pending_text_w = cur_w;
            self.resize_quiet_s = 0;
            f.need_render = true;
            f.non_label_render = true;
        }
        // La scrollbar flottante egui possiede l'offset di scroll: la geometria
        // viene da viewport (finestra) e contenuto (testo rasterizzato); `tick`
        // applica rotella/tasti smussati + fade + kinetica di `dt` e clampa. Poi
        // rispecchiamo l'offset in scroll_y/scroll_x per compose/selezione/header.
        // Wheel/click/motion sono instradati alla primitiva dai callback (sotto lock).
        state.shared.sc.setViewport(.{ .x = 0, .y = 0, .w = @floatFromInt(cur_w), .h = @floatFromInt(cur_h) });
        const sc_content_w = compose.textScrollContentW(cur_w, state.shared.static_w, state.shared.text_layout_w);
        state.shared.sc.setContent(@floatFromInt(sc_content_w), @floatFromInt(state.shared.static_h));
        if (f.follow_sync.pin_bottom) {
            // tail -f: contenuto cresciuto mentre si era in fondo → resta in fondo.
            const max_off = @max(0.0, @as(f32, @floatFromInt(state.shared.static_h)) - @as(f32, @floatFromInt(cur_h)));
            state.shared.sc.offset[1] = max_off;
            state.shared.sc.vel[1] = 0;
            f.need_render = true;
            f.non_label_render = true;
        }
        if (state.shared.search.scroll_pending and search_bar.scrollToActiveLocked(state, cur_w, cur_h)) {
            f.need_render = true;
            f.non_label_render = true;
        }
        // Applica l'azione post-caricamento (ancora `#sezione` o ripristino
        // altezza di `Backspace`) SOLO quando il layout di QUESTO `load_seq`
        // è installato (`text_doc != null` e `text_doc_seq == load_seq`): se
        // `rasterizeText` è stato scartato per un cambio contenuto concorrente,
        // aspetta il giro successivo in cui il layout nuovo viene installato.
        if (state.shared.pending_post_load.stage == .committed) {
            const ppl = &state.shared.pending_post_load;
            if (ppl.load_seq != state.shared.load_seq) {
                ppl.clear(state.gpa);
            } else if (!state.shared.loading and state.shared.text_doc != null and state.shared.text_doc_seq == ppl.load_seq) {
                switch (ppl.action) {
                    .none => {},
                    .restore_scroll => |rs| {
                        const max_y = @max(0.0, @as(f32, @floatFromInt(state.shared.static_h)) - @as(f32, @floatFromInt(cur_h)));
                        const max_x = @max(0.0, @as(f32, @floatFromInt(sc_content_w)) - @as(f32, @floatFromInt(cur_w)));
                        state.shared.sc.offset[1] = std.math.clamp(rs.y, 0.0, max_y);
                        state.shared.sc.offset[0] = std.math.clamp(rs.x, 0.0, max_x);
                        state.shared.sc.vel = .{ 0, 0 };
                        state.shared.sc.unprocessed = .{ 0, 0 };
                    },
                    .anchor => |raw_anc| {
                        if (state.shared.text_doc) |*doc| {
                            if (doc.md) |*mdv| {
                                if (md_link.normalizeAnchorAlloc(state.gpa, raw_anc)) |norm| {
                                    defer state.gpa.free(norm);
                                    if (md_layout.findAnchorY(&mdv.doc, norm)) |ay| {
                                        const max_y = @max(0.0, @as(f32, @floatFromInt(state.shared.static_h)) - @as(f32, @floatFromInt(cur_h)));
                                        state.shared.sc.offset[1] = std.math.clamp(@max(0.0, ay - 16.0), 0.0, max_y);
                                        state.shared.sc.vel[1] = 0;
                                        state.shared.sc.unprocessed[1] = 0;
                                    } else {
                                        gui_state_mod.setLinkMsgLocked(state, "Sezione non trovata");
                                    }
                                } else |_| {}
                            }
                        }
                    },
                }
                ppl.clear(state.gpa);
                f.need_render = true;
                f.non_label_render = true;
            }
        }
        if (state.shared.sc.tick(self.frame_dt)) {
            f.need_render = true;
            f.non_label_render = true;
            f.text_animating = true;
            if (self.trace_on) self.tr[6] += 1;
        }
        state.shared.scroll_y = state.shared.sc.scrollY();
        state.shared.scroll_x = state.shared.sc.scrollX();
        if (recomputeMdHoverLocked(state, cur_w, cur_h)) {
            f.need_render = true;
            f.non_label_render = true;
        }
    }

    /// Pittura del testo (documento, Markdown, tabella), evidenziazione riga
    /// archivio, match di ricerca, selezione, scrollbar flottanti e barra linguette.
    /// Chiamata e restituita con `shared.mutex`.
    fn paintTextLocked(self: *RenderWorker, cur_w: u32, cur_h: u32) void {
        const state = self.state;
        const composited_rgba = self.composited_rgba;
        // Tabelle: àncora la banda header (top padding + riga intestazione)
        // in cima durante lo scroll verticale. Clampata all'altezza finestra.
        const header_band: u32 = if (state.shared.is_table) blk: {
            const m = state.shared.text_metrics;
            const hb = m.pad_y + m.line_h;
            break :blk if (hb > 0) @min(@as(u32, @intCast(hb)), cur_h) else 0;
        } else 0;
        const th = state.uiTheme();
        if (state.shared.text_doc) |*doc| {
            // Layout ritenuto: dipingi SOLO le righe visibili direttamente
            // nel frame (stessa geometria di selezione/hit-test). Le
            // tabelle hanno il loro pittore (fondo/zebra/griglia/celle +
            // header ancorato); documenti e markdown quello a griglia.
            const geom = compose.textBlitGeom(cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w);
            if (doc.table) |*tl| {
                const pt0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
                table_render.paintViewport(tl, doc.raster, doc.width, doc.height, composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, header_band, th) catch |e| {
                    std.debug.print("[gui] paintViewport tabella fallito: {s}\n", .{@errorName(e)});
                };
                if (self.trace_on) self.tr_paint_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pt0));
            } else if (doc.md != null) {
                const pt0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
                text_render.paintMdViewport(doc, composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, th) catch |e| {
                    std.debug.print("[gui] paintMdViewport fallito: {s}\n", .{@errorName(e)});
                };
                if (self.trace_on) self.tr_paint_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pt0));
                if (state.shared.md_hover_link) |hlink| {
                    text_render.drawMdLinkHover(doc, composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, hlink, th);
                }
            } else {
                if (self.trace_on) {
                    var doc_tr: text_render.PaintDocTrace = .{};
                    text_render.paintDocViewportTraced(doc, state.shared.decoded.textSlice() orelse "", composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, th, state.io, &doc_tr) catch |e| {
                        std.debug.print("[gui] paintDocViewport fallito: {s}\n", .{@errorName(e)});
                    };
                    self.tr_bg_ns += doc_tr.bg_ns;
                    self.tr_glyph_ns += doc_tr.glyph_ns;
                    self.tr_paint_ns += doc_tr.bg_ns + doc_tr.glyph_ns;
                    self.tr_doc_frames += 1;
                } else {
                    text_render.paintDocViewport(doc, state.shared.decoded.textSlice() orelse "", composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, th) catch |e| {
                        std.debug.print("[gui] paintDocViewport fallito: {s}\n", .{@errorName(e)});
                    };
                }
            }
        } else {
            // Nessun layout pronto (impaginazione fallita o scartata per
            // cambio contenuto): frame trasparente.
            @memset(composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
        }
        // Listato archivio: evidenzia la riga selezionata (overlay, nessuna
        // ri-rasterizzazione della tabella bitmap).
        if (state.shared.is_table and state.shared.table_sel_row >= 0) {
            compose.drawTableRowHighlight(composited_rgba.*, cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_metrics, state.shared.table_sel_row, header_band, th);
        }
        // Evidenziazione match di ricerca nel viewport (solo i visibili, O(log M + vis)).
        if (state.shared.search.open and state.shared.search.results.len() > 0) {
            if (state.shared.text_doc) |*doc| {
                const geom = compose.textBlitGeom(cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w);
                const act_idx: ?usize = if (state.shared.search.active_valid) state.shared.search.active else null;
                switch (state.shared.search.results) {
                    .none => {},
                    .text => |ms| if (state.shared.decoded.textSlice()) |txt| {
                        text_render.drawTextMatches(composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, state.shared.text_metrics, txt, doc.row_spans, ms, act_idx, th);
                    },
                    .markdown => |ms| if (doc.md != null) {
                        text_render.drawMdMatches(doc, composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, ms, act_idx, th);
                    },
                    .table => |ms| if (doc.table) |*tl| {
                        table_render.drawMatches(composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, header_band, tl, ms, act_idx, th);
                    },
                    .pdf => {},
                }
            }
        }
        const md_doc: ?*text_render.DocLayout = if (state.shared.text_doc) |*d| (if (d.md != null) d else null) else null;
        const tbl_doc: ?*const table_render.TableLayout = if (state.shared.text_doc) |*d| (if (d.table) |*tl| tl else null) else null;
        if (state.shared.sel_active and md_doc != null) {
            const geom = compose.textBlitGeom(cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w);
            text_render.drawMdSelection(md_doc.?, composited_rgba.*, cur_w, cur_h, geom.off_y, geom.x_src, geom.x_dst, state.shared.sel_a, state.shared.sel_b, th);
        } else if (state.shared.sel_active and tbl_doc != null) {
            compose.drawTableSelection(composited_rgba.*, cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_metrics, tbl_doc.?, state.shared.sel_a, state.shared.sel_b, th);
        } else if (state.shared.sel_active) {
            compose.drawTextSelection(composited_rgba.*, cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w, state.shared.text_metrics, state.shared.text_lines.items, state.shared.sel_a, state.shared.sel_b, th);
        }
        // Scrollbar flottanti egui, disegnate dal Canvas straight di zicro
        // direttamente sul frame RGBA8 (rilettura []u8 → []u32 aliasata).
        const buf = composited_rgba.*;
        const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
        var sc_canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, cur_w) * cur_h], cur_w, cur_h);
        state.shared.sc.draw(&sc_canvas);
        // Barra delle linguette in fondo (workbook multi-foglio), sopra tutto.
        compose.blitTabBar(composited_rgba.*, cur_w, cur_h, &state.shared.tab_bar);
    }

    /// Pittura dell'immagine o della pagina PDF (clamp pan, mip, `composeFrame` e
    /// match di ricerca PDF). Chiamata e restituita con `shared.mutex`.
    fn paintImageLocked(self: *RenderWorker, cur_w: u32, cur_h: u32) void {
        const state = self.state;
        const composited_rgba = self.composited_rgba;
        // Sorgente assente (es. win_kind video ma setupVideo fallito, o
        // alloc immagine fallita): frame vuoto — composeFrame con 0×0
        // dividerebbe per zero (NaN → panic su @intFromFloat). Né pixel
        // meno di w×h: dopo un init del renderer fallito, fra l'errore e il
        // messaggio sostitutivo, `decoded` è ancora la mesh con
        // `is_mesh` già falso e w/h sono quelle di un documento di testo
        // (pixel vuoti): leggerli andrebbe fuori memoria.
        if (state.shared.static_w == 0 or state.shared.static_h == 0 or
            state.shared.static_rgba.len < @as(usize, state.shared.static_w) * state.shared.static_h * 4)
        {
            @memset(composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
            return;
        }
        // PDF a schermo intero: la pagina riempie la larghezza (`input.viewZoom`).
        const pdf_fs = self.win.fullscreen and gui_state_mod.isPdfPath(state.shared.current_file_path);
        // Appena entrati a schermo intero su un PDF la lettura parte dalla cima.
        if (pdf_fs and !self.prev_pdf_fs) state.shared.pan_y = 1e9;
        self.prev_pdf_fs = pdf_fs;
        const dims = compose.rotatedDims(state.shared.static_w, state.shared.static_h, state.shared.rotation);
        const vz = input.viewZoom(state.shared.zoom, pdf_fs, cur_w, cur_h, dims[0], dims[1]);
        // Mantieni l'immagine sempre centrata / dentro i bordi (no re-center manuale).
        input.clampImagePan(&state.shared.pan_x, &state.shared.pan_y, vz, cur_w, cur_h, dims[0], dims[1]);
        if (state.shared.search.open and state.shared.search.results == .pdf and state.shared.search.scroll_pending) {
            search_bar.scrollToActivePdfLocked(state, cur_w, cur_h, vz);
        }
        // Catena mip nell'orientamento nativo (nessun rebuild su rotazione o cambio sfondo).
        state.shared.mips.ensure(state.gpa, state.shared.static_rgba, state.shared.static_w, state.shared.static_h, state.shared.static_serial, state.shared.static_has_alpha);
        if (!state.shared.static_has_alpha and !state.shared.anim_active and state.shared.decoded == .image) {
            if (self.img_gpu_seen_serial != state.shared.static_serial) {
                self.img_gpu_seen_serial = state.shared.static_serial;
                self.img_gpu_open_zoom = vz;
                self.img_gpu_open_pan = .{ state.shared.pan_x, state.shared.pan_y };
                self.img_gpu_open_rot = state.shared.rotation;
                self.img_gpu_open_w = cur_w;
                self.img_gpu_open_h = cur_h;
            }
        }
        const pt0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
        compose.composeFrame(composited_rgba.*, cur_w, cur_h, state.shared.static_rgba, state.shared.static_w, state.shared.static_h, state.shared.rotation, vz, state.shared.pan_x, state.shared.pan_y, &state.shared.mips, state.shared.static_has_alpha, state.shared.alpha_bg);
        if (self.trace_on) self.tr_paint_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pt0));
        if (state.shared.search.open and state.shared.search.results == .pdf and state.shared.search.results.pdf.matches.len > 0) {
            const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(state.shared.current_file_path).pageNumber());
            const act_idx: ?usize = if (state.shared.search.active_valid) state.shared.search.active else null;
            text_render.drawPdfMatches(composited_rgba.*, cur_w, cur_h, state.shared.static_w, state.shared.static_h, state.shared.rotation, vz, state.shared.pan_x, state.shared.pan_y, cur_page, state.shared.search.results.pdf, act_idx, state.uiTheme());
        }
    }

    /// Tenta di preparare il frame immagine sul percorso GPU 2D (#81).
    /// Ritorna false quando deve girare il percorso CPU (primo fotogramma di
    /// un'immagine nuova, alpha/animazione, overlay pieno, formato non supportato,
    /// immagine oltre i limiti, o `ZUER_IMAGE_GPU` spento). Con `shared.mutex`.
    fn trySampleImageGpuLocked(self: *RenderWorker, f: *FrameState, cur_w: u32, cur_h: u32, label_alpha: f32) bool {
        if (comptime !native or builtin.os.tag != .linux or builtin.abi == .android) return false;
        if (self.img_gpu_mode == .off) return false;
        const state = self.state;
        const sh = &state.shared;
        if (state.image_gpu_disabled or state.renderer_failed) return false;
        if (sh.decoded != .image or sh.static_has_alpha or sh.anim_active) return false;
        if (sh.static_w == 0 or sh.static_h == 0 or sh.static_rgba.len < @as(usize, sh.static_w) * sh.static_h * 4) return false;
        if (self.img_gpu_too_large_serial == sh.static_serial) return false;
        // Overlay a pieno schermo: meglio tornare su CPU così il backdrop opaco copre tutto pulito.
        if (sh.fx.isActive() or sh.yt.isActive() or sh.home.isActive()) return false;
        if (!self.win.dmabufAvailable() or !self.win.dmabufSupported(vk.DRM_FORMAT_ABGR8888, vk.DRM_FORMAT_MOD_LINEAR)) return false;

        // Calcolo vista identico a `paintImageLocked`.
        const pdf_fs = self.win.fullscreen and gui_state_mod.isPdfPath(sh.current_file_path);
        if (pdf_fs and !self.prev_pdf_fs) sh.pan_y = 1e9;
        self.prev_pdf_fs = pdf_fs;
        const dims = compose.rotatedDims(sh.static_w, sh.static_h, sh.rotation);
        const vz = input.viewZoom(sh.zoom, pdf_fs, cur_w, cur_h, dims[0], dims[1]);
        input.clampImagePan(&sh.pan_x, &sh.pan_y, vz, cur_w, cur_h, dims[0], dims[1]);
        if (sh.search.open and sh.search.results == .pdf and sh.search.scroll_pending) {
            search_bar.scrollToActivePdfLocked(state, cur_w, cur_h, vz);
        }

        // Apertura non più lenta: il primo fotogramma di un'immagine nuova va sempre
        // in CPU. La GPU parte solo quando l'utente interagisce (zoom/pan/rotazione
        // o resize) sopra soglia (`min_win_px` / `min_src_px`), oppure se il piano
        // GPU era già attivo.
        if (!self.img_gpu_active) {
            if (self.img_gpu_seen_serial != sh.static_serial) return false;
            if (self.img_gpu_mode == .auto and !image_gpu_mod.meetsThreshold(cur_w, cur_h, sh.static_w, sh.static_h)) return false;
            const view_changed = vz != self.img_gpu_open_zoom or
                sh.pan_x != self.img_gpu_open_pan[0] or sh.pan_y != self.img_gpu_open_pan[1] or
                sh.rotation != self.img_gpu_open_rot or cur_w != self.img_gpu_open_w or cur_h != self.img_gpu_open_h;
            if (!view_changed) return false;
        }

        sh.mips.ensure(state.gpa, sh.static_rgba, sh.static_w, sh.static_h, sh.static_serial, false);
        const snap = image_gpu_mod.MipSnapshot.fromMipChain(sh.static_rgba, sh.static_w, sh.static_h, sh.static_serial, &sh.mips);
        if (snap.totalBytes() > image_gpu_mod.max_tex_bytes) {
            self.img_gpu_too_large_serial = sh.static_serial;
            return false;
        }

        const th = state.windowTheme();
        const need_upload = !self.img_gpu_has_tex or !self.img_gpu_uploaded_key.eql(snap.key);
        if (need_upload) gui_state_mod.pinStaticLocked(state) catch return false;

        // Mantieni coerenti gli hit-rect atomici anche nei giri in cui il parent
        // non viene ridipinto (es. transizione `importVerified` o zoom continuo):
        // se l'HUD PDF cliccabile non è più attivo, azzera subito `pdf_hud_rect`.
        const pdf_hud_clickable = (sh.page_jump_open or (sh.hud_kind == .pdf_page and hud_mod.fadeAlpha(sh.link_msg_s) > 0.05)) and
            sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path);
        if (!pdf_hud_clickable) gui_state_mod.pdf_hud_rect.clear();
        if (sh.search.open or sh.help or sh.info or sh.print.phase != .none) {
            print_mod.button.store(0, .monotonic);
            gui_state_mod.label_rect.store(0, .monotonic);
            gui_state_mod.trunc_badge_rect.clear();
        }

        // Calcola se il buffer finestra (etichetta/HUD/match PDF/popup) deve cambiare.
        const has_pdf_matches = sh.search.open and sh.search.results == .pdf and sh.search.results.pdf.matches.len > 0;
        const lbl_key = computeLabelOverlayKeyLocked(state, cur_w, cur_h, label_alpha);
        const hud_key = computeHudOverlayKeyLocked(state, cur_w, cur_h);
        const pkey = computeParentOverlayKeyLocked(state, cur_w, cur_h, label_alpha, has_pdf_matches, vz);
        const size_same = self.img_gpu_parent_w == cur_w and self.img_gpu_parent_h == cur_h;
        const parent_dirty_needed = !self.img_gpu_parent_clean or !size_same or self.img_gpu_parent_key != pkey;

        var need_parent_present = false;
        var parent_dirty: ?zrame.Rect = null;
        if (self.img_gpu_verified and parent_dirty_needed) {
            const simple_overlays = !has_pdf_matches and !sh.search.open and !sh.help and !sh.info and sh.print.phase == .none;
            if (simple_overlays) {
                const buf_ptr = @intFromPtr(self.composited_rgba.ptr);
                const cidx = self.findCleanOverlayBuf(buf_ptr, cur_w, cur_h);
                const clickable = sh.source == .file and sh.current_file_path.len > 0;
                const print_hover: ?bool = if (print_mod.printable(state)) sh.print.hover else null;
                const lname = gui_state_mod.labelName(state);
                const trunc = sh.truncation_reason.len > 0;
                const new_lbl_rect: ?zrame.Rect = if (label_alpha > 0.01) (if (self.name_raster) |*r| filenameLabelRect(cur_w, cur_h, r, lname, print_hover != null, trunc) else null) else null;

                if (cidx) |ci| {
                    // Buffer già trasparente a questa taglia: aggiorna SOLO i
                    // rettangolini cambiati in QUESTO buffer (pochi KB, zero memset 33 MB).
                    const cb = &self.img_gpu_clean_bufs[ci];
                    if (cb.lbl_key != lbl_key) {
                        if (cb.lbl_rect) |r| clearRectRgba(self.composited_rgba.*, cur_w, r);
                        if (self.name_raster) |*r| {
                            drawFilenameLabel(self.composited_rgba.*, cur_w, cur_h, r, lname, label_alpha, print_hover, clickable, sh.label_hover, trunc, sh.trunc_hover, state.uiTheme(), true);
                        }
                        cb.lbl_rect = new_lbl_rect;
                        cb.lbl_key = lbl_key;
                    }
                    var drawn_hud: ?zrame.Rect = cb.hud_rect;
                    if (cb.hud_key != hud_key) {
                        if (cb.hud_rect) |r| clearRectRgba(self.composited_rgba.*, cur_w, r);
                        drawn_hud = if (self.ui_small) |*sm| drawLinkPillLocked(state, self.composited_rgba.*, cur_w, cur_h, sm, false) else null;
                        cb.hud_rect = drawn_hud;
                        cb.hud_key = hud_key;
                    }
                    var scr_dirty: ?zrame.Rect = null;
                    if (!self.img_gpu_parent_clean or !size_same) {
                        scr_dirty = null;
                    } else {
                        if (self.img_gpu_parent_lbl_key != lbl_key) {
                            scr_dirty = unionRectOpt(scr_dirty, unionRectOpt(self.img_gpu_parent_lbl_rect, new_lbl_rect));
                        }
                        if (self.img_gpu_parent_hud_key != hud_key) {
                            scr_dirty = unionRectOpt(scr_dirty, unionRectOpt(self.img_gpu_parent_hud_rect, drawn_hud));
                        }
                    }
                    parent_dirty = scr_dirty;
                    self.img_gpu_parent_lbl_rect = new_lbl_rect;
                    self.img_gpu_parent_hud_rect = drawn_hud;
                    need_parent_present = true;
                } else {
                    // Prima volta che QUESTO buffer (uno dei 3 dello swap) gira a W×H:
                    // azzera una volta sola e registralo in `img_gpu_clean_bufs`.
                    @memset(self.composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
                    if (self.name_raster) |*r| {
                        drawFilenameLabel(self.composited_rgba.*, cur_w, cur_h, r, lname, label_alpha, print_hover, clickable, sh.label_hover, trunc, sh.trunc_hover, state.uiTheme(), true);
                    }
                    const drawn_hud = if (self.ui_small) |*sm| drawLinkPillLocked(state, self.composited_rgba.*, cur_w, cur_h, sm, false) else null;
                    const slot = self.img_gpu_clean_next % self.img_gpu_clean_bufs.len;
                    self.img_gpu_clean_next +%= 1;
                    self.img_gpu_clean_bufs[slot] = .{
                        .ptr = buf_ptr,
                        .w = cur_w,
                        .h = cur_h,
                        .lbl_key = lbl_key,
                        .hud_key = hud_key,
                        .lbl_rect = new_lbl_rect,
                        .hud_rect = drawn_hud,
                    };
                    if (self.img_gpu_parent_clean and size_same) {
                        var scr_dirty: ?zrame.Rect = null;
                        if (self.img_gpu_parent_lbl_key != lbl_key) {
                            scr_dirty = unionRectOpt(scr_dirty, unionRectOpt(self.img_gpu_parent_lbl_rect, new_lbl_rect));
                        }
                        if (self.img_gpu_parent_hud_key != hud_key) {
                            scr_dirty = unionRectOpt(scr_dirty, unionRectOpt(self.img_gpu_parent_hud_rect, drawn_hud));
                        }
                        parent_dirty = scr_dirty;
                    } else {
                        parent_dirty = null;
                    }
                    self.img_gpu_parent_lbl_rect = new_lbl_rect;
                    self.img_gpu_parent_hud_rect = drawn_hud;
                    need_parent_present = true;
                }
            } else {
                // Popup, barra ricerca o match PDF: ridisegna l'overlay intero e
                // invalida i buffer puliti per quando l'overlay si chiuderà.
                self.invalidateImgGpuCleanBufs();
                @memset(self.composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
                if (has_pdf_matches) {
                    const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(sh.current_file_path).pageNumber());
                    const act_idx: ?usize = if (sh.search.active_valid) sh.search.active else null;
                    text_render.drawPdfMatches(self.composited_rgba.*, cur_w, cur_h, sh.static_w, sh.static_h, sh.rotation, vz, sh.pan_x, sh.pan_y, cur_page, sh.search.results.pdf, act_idx, state.uiTheme());
                }
                self.drawCpuLabelAndOverlaysLocked(cur_w, cur_h, label_alpha);
                self.img_gpu_parent_lbl_rect = null;
                self.img_gpu_parent_hud_rect = null;
                need_parent_present = true;
            }
            self.img_gpu_parent_clean = true;
            self.img_gpu_parent_w = cur_w;
            self.img_gpu_parent_h = cur_h;
            self.img_gpu_parent_key = pkey;
            self.img_gpu_parent_lbl_key = lbl_key;
            self.img_gpu_parent_hud_key = hud_key;
        }

        // Durante la pura dissolvenza dell'etichetta a piano già attivo non serve
        // ri-renderizzare la GPU: aggiorniamo solo il dirty-rect dell'etichetta.
        const need_draw = f.non_label_render or !self.img_gpu_active or !self.img_gpu_verified;
        f.img_gpu = .{
            .active = true,
            .need_draw = need_draw,
            .need_upload = need_upload,
            .pinned = need_upload,
            .snap = snap,
            .params = .{
                .win_w = cur_w,
                .win_h = cur_h,
                .src_w = sh.static_w,
                .src_h = sh.static_h,
                .rotation = sh.rotation,
                .view_zoom = vz,
                .pan_x = sh.pan_x,
                .pan_y = sh.pan_y,
                .corner_radius = self.win.contentCornerPx(),
                .glass_r = th.glass_tint.r,
                .glass_g = th.glass_tint.g,
                .glass_b = th.glass_tint.b,
                .glass_a = th.glass_tint.a,
                .sheen = th.glass_sheen,
            },
            .need_parent_present = need_parent_present,
            .parent_dirty = parent_dirty,
        };
        return true;
    }

    fn findCleanOverlayBuf(self: *const RenderWorker, ptr: usize, w: u32, h: u32) ?usize {
        for (self.img_gpu_clean_bufs, 0..) |cb, i| {
            if (cb.ptr == ptr and cb.w == w and cb.h == h) return i;
        }
        return null;
    }

    fn invalidateImgGpuCleanBufs(self: *RenderWorker) void {
        self.img_gpu_clean_bufs = @splat(.{});
    }

    fn computeLabelOverlayKeyLocked(state: *GuiAppState, w: u32, h: u32, label_alpha: f32) u64 {
        const sh = &state.shared;
        var hasher = std.hash.Wyhash.init(0x81_2d_10);
        hasher.update(std.mem.asBytes(&w));
        hasher.update(std.mem.asBytes(&h));
        const la_q: u16 = @intFromFloat(@round(label_alpha * 500.0));
        hasher.update(std.mem.asBytes(&la_q));
        hasher.update(gui_state_mod.labelName(state));
        const flags: u32 =
            (@as(u32, @intFromBool(sh.label_hover)) << 0) |
            (@as(u32, @intFromBool(sh.trunc_hover)) << 1) |
            (@as(u32, @intFromBool(sh.truncation_reason.len > 0)) << 2) |
            (@as(u32, @intFromBool(sh.print.hover)) << 3) |
            (@as(u32, @intFromBool(print_mod.printable(state))) << 4) |
            (@as(u32, @backingInt(state.themeMode())) << 5);
        hasher.update(std.mem.asBytes(&flags));
        return hasher.final();
    }

    fn computeHudOverlayKeyLocked(state: *const GuiAppState, w: u32, h: u32) u64 {
        const sh = &state.shared;
        var hasher = std.hash.Wyhash.init(0x81_2d_20);
        hasher.update(std.mem.asBytes(&w));
        hasher.update(std.mem.asBytes(&h));
        const flags: u32 =
            (@as(u32, @intFromBool(sh.page_jump_open)) << 0) |
            (@as(u32, @intFromBool(sh.pdf_hud_hover)) << 1) |
            (@as(u32, @intFromBool(sh.trunc_hover)) << 2) |
            (@as(u32, @backingInt(sh.hud_kind)) << 3);
        hasher.update(std.mem.asBytes(&flags));
        if (sh.hud_kind != .none) {
            const ha_q: u16 = @intFromFloat(@round(hud_mod.fadeAlpha(sh.link_msg_s) * 500.0));
            hasher.update(std.mem.asBytes(&ha_q));
            if (sh.link_msg) |m| hasher.update(m);
        }
        if (sh.page_jump_open) hasher.update(sh.page_jump_buf[0..sh.page_jump_len]);
        return hasher.final();
    }

    fn computeParentOverlayKeyLocked(state: *const GuiAppState, w: u32, h: u32, label_alpha: f32, has_pdf_matches: bool, vz: f32) u64 {
        const sh = &state.shared;
        var hasher = std.hash.Wyhash.init(0x81_2d_01);
        hasher.update(std.mem.asBytes(&w));
        hasher.update(std.mem.asBytes(&h));
        const la_q: u16 = @intFromFloat(@round(label_alpha * 500.0));
        hasher.update(std.mem.asBytes(&la_q));
        hasher.update(gui_state_mod.labelName(state));
        const flags: u32 =
            (@as(u32, @intFromBool(sh.label_hover)) << 0) |
            (@as(u32, @intFromBool(sh.trunc_hover)) << 1) |
            (@as(u32, @intFromBool(sh.truncation_reason.len > 0)) << 2) |
            (@as(u32, @intFromBool(sh.print.hover)) << 3) |
            (@as(u32, @intFromBool(sh.help)) << 4) |
            (@as(u32, @intFromBool(sh.info)) << 5) |
            (@as(u32, @intFromBool(sh.search.open)) << 6) |
            (@as(u32, @intFromBool(sh.page_jump_open)) << 7) |
            (@as(u32, @intFromBool(sh.pdf_hud_hover)) << 8) |
            (@as(u32, @backingInt(sh.print.phase)) << 9) |
            (@as(u32, @backingInt(sh.hud_kind)) << 13) |
            (@as(u32, @backingInt(state.themeMode())) << 16);
        hasher.update(std.mem.asBytes(&flags));
        if (sh.hud_kind != .none) {
            const ha_q: u16 = @intFromFloat(@round(hud_mod.fadeAlpha(sh.link_msg_s) * 500.0));
            hasher.update(std.mem.asBytes(&ha_q));
            if (sh.link_msg) |m| hasher.update(m);
        }
        if (sh.page_jump_open) hasher.update(sh.page_jump_buf[0..sh.page_jump_len]);
        if (sh.search.open) {
            const qtxt = sh.search.query.text();
            const qlen = qtxt.len;
            hasher.update(std.mem.asBytes(&qlen));
            hasher.update(qtxt);
            const rlen = sh.search.results.len();
            hasher.update(std.mem.asBytes(&rlen));
            hasher.update(std.mem.asBytes(&sh.search.active));
        }
        if (has_pdf_matches) {
            hasher.update(std.mem.asBytes(&vz));
            hasher.update(std.mem.asBytes(&sh.pan_x));
            hasher.update(std.mem.asBytes(&sh.pan_y));
            hasher.update(std.mem.asBytes(&sh.rotation));
        }
        return hasher.final();
    }

    /// Libera la texture sorgente e gli slot dmabuf già rilasciati dal compositor
    /// quando si lascia l'immagine. Fuori da `shared.mutex`.
    fn releaseImageGpuTexture(self: *RenderWorker) void {
        const state = self.state;
        var slots_live = false;
        state.renderer_mutex.lockUncancelable(state.io);
        if (state.renderer_ready and state.image_gpu.ready) {
            state.image_gpu.releaseTexture(&state.renderer);
            if (!self.img_gpu_active) {
                _ = state.image_gpu.releaseFreeSlots(&state.renderer, self.win);
            }
            slots_live = state.image_gpu.hasLiveSlots();
            if (!slots_live) self.img_gpu_last_slots_bytes = 0;
        }
        state.renderer_mutex.unlock(state.io);
        self.img_gpu_has_tex = false;
        self.img_gpu_has_slots = slots_live;
        self.img_gpu_uploaded_key = .{};
    }

    /// Esegue init pigra, upload texture, render GPU su slot libero 1..3 e
    /// `presentDmabuf*` FUORI da `shared.mutex`. Su errore ripiega silenziosamente
    /// sulla CPU senza spegnere il 3D.
    fn renderAndPresentImageGpu(self: *RenderWorker, f: *FrameState) void {
        const state = self.state;
        const win = self.win;
        const job = &f.img_gpu;

        var retired_static: std.ArrayList(gui_state_mod.RetiredStatic) = .empty;
        defer {
            if (job.pinned) {
                state.shared.mutex.lockUncancelable(state.io);
                retired_static = gui_state_mod.unpinStaticTakeRetiredLocked(state);
                state.shared.mutex.unlock(state.io);
                if (retired_static.items.len > 0) gui_state_mod.freeRetiredStatic(state.gpa, &retired_static);
            }
        }

        var fallback_cpu = false;
        var res_ready: ?@FieldType(image_gpu_mod.RenderResult, "ready") = null;

        state.renderer_mutex.lockUncancelable(state.io);
        gpu_blk: {
            if (!state.renderer_ready) {
                const init_t0 = std.Io.Clock.awake.now(state.io).nanoseconds;
                if (!gui_state_mod.ensureRendererLocked(state)) {
                    state.image_gpu_disabled = true;
                    fallback_cpu = true;
                    break :gpu_blk;
                }
                if (self.trace_on) {
                    const ms = @as(f64, @floatFromInt(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - init_t0))) / 1e6;
                    std.debug.print("[img-gpu] vulkan_init_ms={d:.2}\n", .{ms});
                }
            }
            if (!state.renderer.dmabuf_capable) {
                state.image_gpu_disabled = true;
                fallback_cpu = true;
                break :gpu_blk;
            }
            if (!state.image_gpu.ready) {
                const pipe_t0 = std.Io.Clock.awake.now(state.io).nanoseconds;
                state.image_gpu = image_gpu_mod.ImageGpu.init(&state.renderer) catch |e| {
                    if (self.trace_on) std.debug.print("[img-gpu] init fallita: {s}\n", .{@errorName(e)});
                    state.image_gpu_disabled = true;
                    fallback_cpu = true;
                    break :gpu_blk;
                };
                if (self.trace_on) {
                    const ms = @as(f64, @floatFromInt(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pipe_t0))) / 1e6;
                    std.debug.print("[img-gpu] pipeline_init_ms={d:.2}\n", .{ms});
                }
            }
            if (job.need_upload or !state.image_gpu.hasTexture(job.snap.key)) {
                state.image_gpu.uploadTexture(state.io, &state.renderer, &job.snap) catch |e| {
                    if (e == error.TooLarge) {
                        self.img_gpu_too_large_serial = job.snap.key.serial;
                    } else if (e == error.VulkanDeviceLost) {
                        gui_state_mod.imageGpuLostLocked(state);
                        self.img_gpu_has_tex = false;
                        self.img_gpu_uploaded_key = .{};
                    } else {
                        state.image_gpu_disabled = true;
                    }
                    if (self.trace_on) std.debug.print("[img-gpu] upload fallito: {s}\n", .{@errorName(e)});
                    fallback_cpu = true;
                    break :gpu_blk;
                };
                self.img_gpu_has_tex = true;
                self.img_gpu_uploaded_key = job.snap.key;
                if (self.trace_on) {
                    const up_ms = @as(f64, @floatFromInt(state.image_gpu.last_upload_ns)) / 1e6;
                    const tex_mb = @as(f64, @floatFromInt(state.image_gpu.tex_alloc_bytes)) / (1024.0 * 1024.0);
                    const slots_mb = @as(f64, @floatFromInt(state.image_gpu.slotsAllocBytes())) / (1024.0 * 1024.0);
                    std.debug.print("[img-gpu] upload_ms={d:.2} size={d}x{d} mips={d} tex_mb={d:.2} slots_mb={d:.2}\n", .{ up_ms, job.snap.key.w, job.snap.key.h, state.image_gpu.tex_mip_n, tex_mb, slots_mb });
                }
            }
            if (job.need_draw) {
                const rr = state.image_gpu.render(state.io, &state.renderer, win, job.params) catch |e| {
                    if (e == error.VulkanDeviceLost) {
                        gui_state_mod.imageGpuLostLocked(state);
                        self.img_gpu_has_tex = false;
                        self.img_gpu_uploaded_key = .{};
                    } else {
                        state.image_gpu_disabled = true;
                    }
                    if (self.trace_on) std.debug.print("[img-gpu] render fallito: {s}\n", .{@errorName(e)});
                    fallback_cpu = true;
                    break :gpu_blk;
                };
                switch (rr) {
                    .busy => {},
                    .ready => |rd| {
                        res_ready = rd;
                        self.img_gpu_has_slots = true;
                        if (self.trace_on) {
                            const sb = state.image_gpu.slotsAllocBytes();
                            if (sb != self.img_gpu_last_slots_bytes) {
                                self.img_gpu_last_slots_bytes = sb;
                                std.debug.print("[img-gpu] slots_mb={d:.2} tex_mb={d:.2} out={d}x{d}\n", .{
                                    @as(f64, @floatFromInt(sb)) / (1024.0 * 1024.0),
                                    @as(f64, @floatFromInt(state.image_gpu.tex_alloc_bytes)) / (1024.0 * 1024.0),
                                    rd.width,
                                    rd.height,
                                });
                            }
                        }
                    },
                }
            }
        }
        state.renderer_mutex.unlock(state.io);

        if (fallback_cpu) {
            state.shared.mutex.lockUncancelable(state.io);
            state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
            return;
        }

        if (res_ready) |rd| {
            const first_present = !self.img_gpu_active;
            if (first_present) {
                self.img_gpu_base_commits = win.videoFramesShown();
            }
            const ok = !vk_loader.testFailure("img_import") and
                win.presentDmabuf(rd.slot, rd.fd, rd.width, rd.height, rd.stride, rd.fourcc, rd.modifier);
            if (!ok) {
                state.renderer_mutex.lockUncancelable(state.io);
                state.image_gpu_disabled = true;
                state.renderer_mutex.unlock(state.io);
                state.shared.mutex.lockUncancelable(state.io);
                state.shared.file_changed = true;
                state.shared.mutex.unlock(state.io);
                return;
            }
            self.img_gpu_active = true;
            if (first_present) {
                self.img_gpu_verified = false;
                self.img_gpu_parent_clean = false;
                self.present_pulse = @max(self.present_pulse, 4);
            }
            f.did_gpu_present = true;
            if (self.trace_on) {
                self.tr_gpu_ns += rd.gpu_ns;
                self.tr_gpu_frames += 1;
            }
        }

        // Aggiorna il buffer della finestra SOLO quando etichetta/HUD/overlay/match
        // PDF sono cambiati (e il piano GPU è già confermato a schermo): scambio
        // senza copia con dirty-rect sui soli rettangoli cambiati.
        if (job.need_parent_present) {
            self.presentSwap(f.w, f.h, job.parent_dirty);
            self.full_frame_w = 0;
        }
        if (self.present_pulse > 0) self.present_pulse -= 1;
        self.last_label_alpha = f.label_alpha;
    }

    /// Disegna l'etichetta nome file e gli overlay comuni sul percorso CPU
    /// (testo e immagine). Chiamata e restituita con `shared.mutex`.
    fn drawCpuLabelAndOverlaysLocked(self: *RenderWorker, cur_w: u32, cur_h: u32, label_alpha: f32) void {
        const state = self.state;
        if (!state.shared.search.open) {
            if (self.name_raster) |*r| {
                const clickable = state.shared.source == .file and state.shared.current_file_path.len > 0;
                drawFilenameLabel(self.composited_rgba.*, cur_w, cur_h, r, gui_state_mod.labelName(state), label_alpha, if (print_mod.printable(state)) state.shared.print.hover else null, clickable, state.shared.label_hover, state.shared.truncation_reason.len > 0, state.shared.trunc_hover, state.uiTheme(), !state.shared.is_text);
            } else {
                print_mod.button.store(0, .monotonic);
                gui_state_mod.label_rect.store(0, .monotonic);
                gui_state_mod.trunc_badge_rect.clear();
            }
        } else {
            print_mod.button.store(0, .monotonic);
            gui_state_mod.label_rect.store(0, .monotonic);
            gui_state_mod.trunc_badge_rect.clear();
        }
        drawOverlaysLocked(state, self.composited_rgba.*, cur_w, cur_h, &self.name_raster, &self.ui_body, &self.ui_small, &self.spin_frame, true, self.win.fullscreen, self.win.scaleFactor(), false);
    }

    /// Campionamento del job mesh/voxel sotto `shared.mutex`: prepara push constants
    /// e copia il nome file (il path può essere liberato dopo l'unlock), così il
    /// render Vulkan gira fuori dal lock. Chiamata e restituita con `shared.mutex`.
    fn sampleMeshLocked(self: *RenderWorker, f: *FrameState) void {
        const state = self.state;
        // `hasVoxels` è coerente: `setVoxels` avviene sotto `shared.mutex`
        // (toggleVoxel), che qui stiamo tenendo.
        if (state.shared.voxel_mode and state.renderer_ready and state.renderer.hasVoxels()) {
            // Modalità voxel (tasto V): ray-march della griglia invece
            // della mesh triangolata.
            self.mesh_settle = false; // il voxel è sincrono: niente frame in ritardo
            f.mesh.voxel_push = gpu.buildVoxelPush(state.shared.mesh_center, state.shared.mesh_max_size / state.shared.zoom, state.shared.yaw, state.shared.pitch, f.w, f.h, state.shared.voxel_bbox_min, state.shared.voxel_bbox_size, state.shared.voxel_dim);
        } else if (!f.mesh_dirty and !self.mesh_settle and !self.last_mesh_dmabuf) {
            f.mesh.reuse = true;
        } else {
            f.mesh.push = gpu.buildPushConstants(state.shared.mesh_center, state.shared.mesh_max_size / state.shared.zoom, state.shared.yaw, state.shared.pitch, f.w, f.h, state.shared.mesh_material);
            f.mesh.vt_zoom = state.shared.zoom; // pilota il mip dinamico delle texture virtuali
            self.mesh_settle = f.mesh_dirty; // un render in più dopo l'ultimo cambio
        }
        const bn = gui_state_mod.labelName(state);
        f.mesh.name_len = @min(bn.len, f.mesh.name_buf.len);
        @memcpy(f.mesh.name_buf[0..f.mesh.name_len], bn[0..f.mesh.name_len]);
        f.mesh.clickable = state.shared.source == .file and state.shared.current_file_path.len > 0;
        f.mesh.label_hover = state.shared.label_hover;
        f.mesh.truncated = state.shared.truncation_reason.len > 0;
        f.mesh.trunc_hover = state.shared.trunc_hover;
        self.last_yaw = state.shared.yaw;
        self.last_pitch = state.shared.pitch;
        self.last_zoom = state.shared.zoom;
    }

    /// Render Vulkan e composizione della mesh FUORI da `shared.mutex` (input
    /// reattivo durante il drag), sotto `renderer_mutex` che serializza con
    /// setMesh/setMeshMaterials/setVoxels. Riacquisisce brevemente `shared.mutex`
    /// solo per `drawOverlaysLocked`, reload su `VulkanDeviceLost` o riarmo redraw.
    fn renderAndComposeMesh(self: *RenderWorker, f: *FrameState) void {
        const state = self.state;
        const win = self.win;
        const composited_rgba = self.composited_rgba;
        const cur_w = f.w;
        const cur_h = f.h;

        state.renderer_mutex.lockUncancelable(state.io);
        // Non-null solo per un render mesh (non voxel) riuscito con la color
        // image dmabuf-backed attiva (issue #11, opt-in ZUER_MESH_DMABUF):
        // letto SOTTO renderer_mutex, subito dopo render(), perché è quello
        // stesso render (via ensureTarget) a decidere se color_image è
        // esportabile per questa size — nessun'altra fonte di scrittura corre.
        var mesh_dmabuf: ?gpu.Renderer.DmabufInfo = null;
        var device_lost = false;
        const mesh_rgba: ?[]const u8 = blk: {
            // Difensivo: con push non-null il setMesh ha già inizializzato
            // il renderer; se l'init era fallita, salta il frame GPU.
            if (!state.renderer_ready) break :blk null;
            // Camera ferma: l'ultimo readback (null se non è più valido, e
            // allora il ramo sotto riarma un render vero).
            if (f.mesh.reuse) break :blk state.renderer.lastFrame(cur_w, cur_h);
            if (self.trace_on) self.tr[7] += 1;
            if (f.mesh.voxel_push) |*vpc| {
                break :blk state.renderer.renderVoxel(cur_w, cur_h, vpc) catch |e| {
                    // Errore Vulkan transitorio: non uccidere il worker (finestra
                    // congelata per sempre) — logga, riarma il redraw e riprova.
                    // Device perso: il renderer va rifatto (sotto).
                    std.debug.print("[gui] renderVoxel fallito: {s}\n", .{@errorName(e)});
                    if (e == error.VulkanDeviceLost) device_lost = true;
                    break :blk null;
                };
            }
            state.renderer.vt_zoom = f.mesh.vt_zoom;
            const r = state.renderer.render(cur_w, cur_h, &f.mesh.push.?) catch |e| {
                // Come sopra: salta il frame invece di terminare il loop.
                std.debug.print("[gui] render mesh fallito: {s}\n", .{@errorName(e)});
                if (e == error.VulkanDeviceLost) device_lost = true;
                break :blk null;
            };
            mesh_dmabuf = state.renderer.colorDmabuf();
            self.last_mesh_dmabuf = mesh_dmabuf != null;
            break :blk r;
        };
        // Device perso: geometria e texture sono andate con lui. Si distrugge
        // il renderer e si ricarica il file corrente (la mesh si ricarica su
        // un device nuovo, o — oltre i tentativi — mostra il messaggio di
        // renderer non disponibile invece di una finestra congelata).
        if (device_lost) _ = gui_state_mod.rendererLostLocked(state);
        state.renderer_mutex.unlock(state.io);
        if (device_lost) {
            state.shared.mutex.lockUncancelable(state.io);
            const reload = state.gpa.dupe(u8, state.shared.current_file_path) catch null;
            state.shared.mutex.unlock(state.io);
            if (reload) |p| {
                defer state.gpa.free(p);
                nav.enqueueLoad(state, p);
            }
        }
        if (mesh_rgba) |mr| {
            if (mesh_dmabuf) |d| {
                // Fast path zero-copy: color_image va presentata DIRETTAMENTE
                // via dmabuf (mr è deliberatamente stantio, vedi il commento
                // su Renderer.render — niente readback/composeFrame per lei).
                // L'area contenuto resta trasparente: il subsurface dmabuf
                // (piazzato SOTTO il parent da Zrame, vedi window_wayland.zig)
                // mostra la mesh, e qui sopra restano solo label/overlay.
                const pt0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
                @memset(composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
                if (self.trace_on) self.tr_paint_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pt0));
                if (!win.presentDmabuf(0, d.fd, d.width, d.height, d.stride, d.fourcc, d.modifier)) {
                    // Il compositor ha rifiutato il piano dmabuf (modifier o
                    // protocollo): disattiva il path dmabuf e forza il fallback
                    // readback CPU al frame successivo.
                    std.debug.print("[gui] presentDmabuf rifiutato dal compositor: fallback readback CPU\n", .{});
                    state.renderer_mutex.lockUncancelable(state.io);
                    if (state.renderer_ready) state.renderer.disableDmabuf();
                    state.renderer_mutex.unlock(state.io);
                    self.last_mesh_dmabuf = false;
                    self.mesh_settle = true;
                }
            } else {
                // Il readback appartiene al renderer (2 slot pipelined) e il
                // worker è l'unico a chiamare render: lo slot resta valido
                // fino al prossimo render, quindi comporre fuori dal lock è sicuro.
                const pt0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
                compose.composeFrame(composited_rgba.*, cur_w, cur_h, mr, cur_w, cur_h, 0, 1.0, 0.0, 0.0, null, false, .checker);
                if (self.trace_on) self.tr_paint_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pt0));
            }
            if (self.name_raster) |*r| {
                drawFilenameLabel(composited_rgba.*, cur_w, cur_h, r, f.mesh.name_buf[0..f.mesh.name_len], f.label_alpha, null, f.mesh.clickable, f.mesh.label_hover, f.mesh.truncated, f.mesh.trunc_hover, state.uiTheme(), true);
            } else {
                print_mod.button.store(0, .monotonic);
                gui_state_mod.label_rect.store(0, .monotonic);
                gui_state_mod.trunc_badge_rect.clear();
            }
            // Overlay (esploratore file + YouTube) anche sulle mesh: qui il frame
            // è composto fuori dal lock, quindi lo stato va riletto sotto mutex.
            state.shared.mutex.lockUncancelable(state.io);
            const ov_t0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
            drawOverlaysLocked(state, composited_rgba.*, cur_w, cur_h, &self.name_raster, &self.ui_body, &self.ui_small, &self.spin_frame, true, win.fullscreen, win.scaleFactor(), false);
            const mesh_fx_kick = state.shared.fx.need_kick;
            if (self.trace_on) f.iter_lock_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - ov_t0));
            state.shared.mutex.unlock(state.io);
            if (mesh_fx_kick) file_explorer.kickWorkers(state);
            f.did_compose = true;
        } else if (f.mesh.reuse) {
            // Readback non più valido: al prossimo giro un render vero (che
            // qui è sincrono: frame_index azzerato o target nuovo).
            self.mesh_settle = true;
        } else {
            // Riarma il redraw così il prossimo giro riprova il render.
            state.shared.mutex.lockUncancelable(state.io);
            state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
        }
    }

    /// Nitidezza allo zoom profondo (#73): gestita per PDF e immagini > 4096 px
    /// (mai su coarse, animazioni o errori). Rilascia subito tornando indietro;
    /// al salire oltre soglia attende `hires_mod.debounce_s` prima di restituire
    /// il job da lanciare FUORI da `shared.mutex`. Chiamata e restituita con `shared.mutex`.
    fn updateHiResLocked(self: *RenderWorker, cur_w: u32, cur_h: u32) HiResWork {
        const state = self.state;
        var out: HiResWork = .{};
        if (state.shared.is_text or state.shared.is_mesh or state.video.isActive() or
            state.shared.loading or state.shared.decoded_is_coarse or state.shared.anim_active or
            state.shared.decoded != .image or state.shared.source != .file or
            state.shared.static_w == 0 or state.shared.static_h == 0)
        {
            return out;
        }
        const sh = &state.shared;
        const is_pdf = gui_state_mod.isPdfPath(sh.current_file_path);
        const bw = if (sh.hires_active) sh.base_w else sh.static_w;
        const bh = if (sh.hires_active) sh.base_h else sh.static_h;
        const dims = compose.rotatedDims(bw, bh, sh.rotation);
        const pdf_fs = self.win.fullscreen and is_pdf;
        const vz = input.viewZoom(sh.zoom, pdf_fs, cur_w, cur_h, dims[0], dims[1]);
        const dec = hires_mod.decideTarget(.{
            .is_pdf = is_pdf,
            .base_w = bw,
            .base_h = bh,
            .orig_w = sh.orig_w,
            .orig_h = sh.orig_h,
            .cur_w = sh.static_w,
            .cur_h = sh.static_h,
            .win_w = cur_w,
            .win_h = cur_h,
            .rotation = sh.rotation,
            .view_zoom = vz,
            .hires_active = sh.hires_active,
            .hires_level = sh.hires_level,
        });
        switch (dec) {
            .release_to_base => {
                out.free_buf = nav.dropHiresLocked(state);
                sh.file_changed = true;
            },
            .keep => {
                sh.hires_debounce_s = 0;
            },
            .upgrade => |target_param| {
                if (!sh.hires_inflight and target_param != sh.hires_failed) {
                    if (sh.zoom != sh.hires_last_zoom or sh.hires_debounce_s <= 0) {
                        if (sh.zoom != sh.hires_last_zoom) {
                            sh.hires_last_zoom = sh.zoom;
                            sh.hires_debounce_s = hires_mod.debounce_s;
                            out.debouncing = true;
                        } else if (sh.hires_debounce_s == 0) {
                            sh.hires_debounce_s = hires_mod.debounce_s;
                            out.debouncing = true;
                        }
                    } else {
                        sh.hires_debounce_s -= self.frame_dt;
                        if (sh.hires_debounce_s > 0) {
                            out.debouncing = true;
                        } else {
                            sh.hires_debounce_s = 0;
                            if (state.gpa.dupe(u8, sh.current_file_path)) |p_copy| {
                                sh.hires_gen +%= 1;
                                sh.hires_inflight = true;
                                out.launch = .{
                                    .path = p_copy,
                                    .seq = sh.load_seq,
                                    .hires_gen = sh.hires_gen,
                                    .target_param = target_param,
                                };
                            } else |_| {}
                        }
                    }
                }
            },
        }
        return out;
    }

    /// Consegna senza copia tramite scambio di buffer col mailbox e azzera i
    /// tracciatori dei percorsi parziali (spinner e video dmabuf), così al primo
    /// giro sul buffer restituito ridipingono l'intero fotogramma.
    fn presentSwap(self: *RenderWorker, w: u32, h: u32, dirty: ?zrame.Rect) void {
        self.win.presentRgbaSwap(w, h, self.composited_rgba, dirty);
        self.loader_clean_w = 0;
        self.loader_clean_h = 0;
        self.vid_full_w = 0;
        self.vid_full_h = 0;
    }

    /// Consegna del fotogramma alla finestra FUORI da `shared.mutex`: scambio
    /// senza copia nel mailbox di zrame (`presentSwap`), cadenza delle immagini
    /// animate (o contropressione `waitFrameTaken`) e aggiornamento di
    /// `full_frame_w/h`, `present_pulse` e `last_label_alpha`.
    fn presentFrame(self: *RenderWorker, f: *const FrameState) void {
        const state = self.state;
        self.invalidateImgGpuCleanBufs();
        const pres_t0: i96 = if (self.trace_on) std.Io.Clock.awake.now(state.io).nanoseconds else 0;
        self.presentSwap(f.w, f.h, f.frame_dirty);
        if (self.trace_on) self.tr_present_ns += @intCast(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pres_t0));
        if (f.anim_running) {
            // Il worker prepara il fotogramma seguente solo dopo che questo è
            // passato alla finestra. Su Wayland una finestra nascosta non riceve
            // conferme dal compositor: dopo qualche mancanza di fila si scende a
            // un fotogramma al secondo, e la prima conferma riporta al passo
            // normale. Gli altri sistemi non danno conferme: niente attesa.
            if (comptime builtin.os.tag == .linux and builtin.abi != .android) {
                if (self.win.waitFrame(if (self.anim_misses < anim_hidden_after) 50 else 1000)) {
                    self.anim_misses = 0;
                } else if (self.anim_misses < anim_hidden_after) {
                    self.anim_misses += 1;
                }
            }
            state.anim.notePresented(state.io);
        } else {
            // Contropressione: non preparare il fotogramma successivo finché il
            // thread finestra non ha preso questo dal mailbox (scadenza 50 ms
            // così a finestra nascosta il worker non si blocca).
            _ = self.win.waitFrameTaken(50);
        }
        if (self.last_mesh_dmabuf) {
            self.full_frame_w = 0;
        } else if (f.frame_dirty == null) {
            self.full_frame_w = f.w;
            self.full_frame_h = f.h;
        }
        if (self.present_pulse > 0) self.present_pulse -= 1;
        self.last_label_alpha = f.label_alpha;
    }

    /// Accumula e stampa ogni secondo la riga `[trace]` (`ZUER_TRACE=1`).
    /// Chiamata SENZA `shared.mutex`.
    fn recordAndPrintTrace(self: *RenderWorker, f: *const FrameState) void {
        const state = self.state;
        if (f.did_compose or f.did_gpu_present) {
            self.tr[1] += 1;
            self.tr_lock_ns += f.iter_lock_ns;
        }
        self.tr_acc += self.frame_dt;
        if (self.tr_acc < 1.0) return;

        const now_taken = self.win.framesTaken();
        const mb_shown = now_taken -% self.tr_last_taken;
        self.tr_last_taken = now_taken;
        const now_vid = self.win.videoFramesShown();
        const vid_shown = now_vid -% self.tr_last_video_shown;
        self.tr_last_video_shown = now_vid;
        const shown = if (self.img_gpu_active or self.tr_gpu_frames > 0) vid_shown else mb_shown;
        const rn: f64 = if (self.tr[1] > 0) @floatFromInt(self.tr[1]) else 1.0;
        const lock_ms = if (self.tr[1] > 0) @as(f64, @floatFromInt(self.tr_lock_ns)) / 1e6 / rn else 0.0;
        const paint_ms = if (self.tr[1] > 0) @as(f64, @floatFromInt(self.tr_paint_ns)) / 1e6 / rn else 0.0;
        const present_ms = if (self.tr[1] > 0) @as(f64, @floatFromInt(self.tr_present_ns)) / 1e6 / rn else 0.0;
        var extra_buf: [96]u8 = undefined;
        const extra_part: []const u8 = if (self.tr_doc_frames > 0) blk: {
            const dn: f64 = @floatFromInt(self.tr_doc_frames);
            const bg_ms = @as(f64, @floatFromInt(self.tr_bg_ns)) / 1e6 / dn;
            const glyph_ms = @as(f64, @floatFromInt(self.tr_glyph_ns)) / 1e6 / dn;
            break :blk std.fmt.bufPrint(&extra_buf, " bg_ms={d:.2} glyph_ms={d:.2}", .{ bg_ms, glyph_ms }) catch "";
        } else if (self.tr_gpu_frames > 0) blk: {
            const gn: f64 = @floatFromInt(self.tr_gpu_frames);
            const gpu_ms = @as(f64, @floatFromInt(self.tr_gpu_ns)) / 1e6 / gn;
            break :blk std.fmt.bufPrint(&extra_buf, " gpu_ms={d:.2} img_gpu={d}", .{ gpu_ms, self.tr_gpu_frames }) catch "";
        } else "";
        std.debug.print("[trace] ticks={d} renders={d} shown={d} lock_ms={d:.2} paint_ms={d:.2} present_ms={d:.2}{s} mesh_gpu={d} size={d} file_changed={d} pulse={d} sc_tick={d} load_seq={d} nav_gen={d} win={d}x{d} static={d}x{d} zoom={d:.2} pan={d:.0},{d:.0} scroll_y={d:.1} file={s}\n", .{ self.tr[0], self.tr[1], shown, lock_ms, paint_ms, present_ms, extra_part, self.tr[7], self.tr[2], self.tr[3], self.tr[5], self.tr[6], state.shared.load_seq, state.nav.gen, f.w, f.h, state.shared.static_w, state.shared.static_h, state.shared.zoom, state.shared.pan_x, state.shared.pan_y, state.shared.sc.offset[1], gui_state_mod.labelName(state) });
        self.tr = @splat(0);
        self.tr_lock_ns = 0;
        self.tr_paint_ns = 0;
        self.tr_present_ns = 0;
        self.tr_bg_ns = 0;
        self.tr_glyph_ns = 0;
        self.tr_doc_frames = 0;
        self.tr_gpu_ns = 0;
        self.tr_gpu_frames = 0;
        self.tr_acc = 0;
    }

    /// Attesa di fine giro: 60 Hz durante animazioni/drag/caricamenti; a riposo su
    /// Linux dorme su `render_wake` con scadenza a 50 ms (#92) e tetto a 8 ms sulle
    /// raffiche del mouse; altrove resta `pacer_20`. Aggiorna `frame_dt` sull'orologio
    /// reale `awake`. Chiamata SENZA `shared.mutex`.
    fn waitEndOfIter(self: *RenderWorker, wake_snap: u32, active_60: bool) void {
        const state = self.state;
        if (active_60) {
            _ = self.pacer_60.tick();
        } else if (comptime builtin.os.tag == .linux) {
            state.render_wake.wait(wake_snap, 50 * std.time.ns_per_ms);
            // Un mouse da 1000 Hz notifica a ogni movimento: il primo evento passa
            // subito, i seguenti a raffica si raccolgono in un giro ogni 8 ms.
            const notified = state.render_wake.prepare() != wake_snap;
            const spent_ns = std.Io.Clock.awake.now(state.io).nanoseconds - self.last_tick_ns;
            if (notified and self.wake_burst and spent_ns < wake_burst_ns) {
                state.io.sleep(.fromNanoseconds(wake_burst_ns - spent_ns), .awake) catch {};
            }
            self.wake_burst = notified;
        } else {
            _ = self.pacer_20.tick();
        }
        const now_ns = std.Io.Clock.awake.now(state.io).nanoseconds;
        self.frame_dt = @min(0.1, @as(f32, @floatFromInt(@max(0, now_ns - self.last_tick_ns))) / 1e9);
        self.last_tick_ns = now_ns;
    }
};

pub fn renderWorker(
    win: *zrame.Window,
    state: *GuiAppState,
    composited_rgba: *[]align(4) u8,
) void {
    // Le chiamate a `scheduler.parallelForGlobal` durante la composizione
    // ereditano priorità `critical`, mentre loader (`interactive`) e prefetch
    // (`background`) mantengono ciascuno la propria.
    scheduler.setThreadPriority(.critical);
    var rw = RenderWorker.init(win, state, composited_rgba);
    defer rw.deinit();
    rw.run();
}

const HiResReq = struct {
    path: []u8,
    seq: u32,
    hires_gen: u64,
    target_param: u32,
};

fn spawnHiResWorker(state: *GuiAppState, req: HiResReq) void {
    const t = std.Thread.spawn(.{}, hiResWorkerMain, .{ state, req }) catch {
        state.gpa.free(req.path);
        state.shared.mutex.lockUncancelable(state.io);
        if (state.shared.hires_gen == req.hires_gen) state.shared.hires_inflight = false;
        state.shared.mutex.unlock(state.io);
        return;
    };
    t.detach();
}

fn hiResWorkerMain(state: *GuiAppState, req: HiResReq) void {
    defer state.gpa.free(req.path);
    var res_opt = decoder_mod.decodeHiRes(req.path, state.io, state.gpa, req.target_param);
    var to_free_rgba: []align(4) u8 = &.{};
    defer if (to_free_rgba.len > 0) state.gpa.free(to_free_rgba);
    defer if (res_opt) |*r| r.deinit(state.gpa);

    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const sh = &state.shared;
    if (sh.hires_gen == req.hires_gen) sh.hires_inflight = false;
    if (sh.load_seq != req.seq or sh.hires_gen != req.hires_gen or sh.decoded != .image) return;
    sh.hires_failed = req.target_param; // azzerato sotto se il buffer è migliore
    if (res_opt) |*dec| {
        if (dec.* == .image) {
            const img = &dec.image;
            const nw: u32 = @intCast(img.width);
            const nh: u32 = @intCast(img.height);
            if (nw > sh.static_w or nh > sh.static_h) {
                const new_rgba: []align(4) u8 = @constCast(img.pixels);
                img.pixels = &.{};
                if (!sh.hires_active) {
                    sh.base_rgba = sh.static_rgba;
                    sh.base_w = sh.static_w;
                    sh.base_h = sh.static_h;
                } else if (gui_state_mod.hasStaticPinLocked(state)) {
                    gui_state_mod.retireOrFreeStaticRgbaLocked(state, sh.static_rgba);
                } else {
                    to_free_rgba = sh.static_rgba;
                }
                sh.static_serial +%= 1;
                sh.static_rgba = new_rgba;
                sh.static_w = nw;
                sh.static_h = nh;
                sh.hires_active = true;
                sh.hires_level = req.target_param;
                sh.hires_failed = 0;
                sh.file_changed = true;
            }
        }
    }
}

/// I raster dei pannelli, se entrambi esistono.
fn uiFonts(body: *?glyph.Raster, small: *?glyph.Raster) ?overlay_ui.Fonts {
    const b = if (body.*) |*r| r else return null;
    const sm = if (small.*) |*r| r else return null;
    return .{ .body = b, .small = sm };
}
