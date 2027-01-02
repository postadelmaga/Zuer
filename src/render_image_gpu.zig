//! Percorso immagini GPU 2D nel render worker (#81, Linux/Wayland).
//!
//! Gestisce attivazione pigra, stato degli overlay leggeri (etichetta e pillola
//! micro-HUD tramite strutture di valori `LabelOverlaySpec`/`HudOverlaySpec`
//! usate sia per confrontare sia per disegnare), i buffer trasparenti del parent
//! (`CleanOverlayBuf[3]`) e l'invio su slot dmabuf 1..3.
//!
//! Separato da `render_worker.zig` per mantenerne contenute dimensioni e responsabilità.

const std = @import("std");
const builtin = @import("builtin");
const zicro = @import("zicro");
const paint = zicro.paint;
const zrame = @import("zrame");
const build_options = @import("build_options");
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const compose = @import("compose.zig");
const glyph = @import("glyph.zig");
const input = @import("input.zig");
const ui_theme = @import("ui_theme.zig");
const print_mod = @import("print.zig");
const overlay_ui = @import("overlay_ui.zig");
const search_bar = @import("search_bar.zig");
const hud_mod = @import("hud.zig");
const update_popup = @import("update_popup.zig");
const md_link = @import("md_link.zig");
const decoder_mod = @import("decoder.zig");
const image_gpu_mod = @import("image_gpu.zig");
const gpu = @import("gpu_renderer.zig");
const wake_mod = @import("wake.zig");
const vk = @import("renderer/vk.zig");
const vk_loader = @import("renderer/vk_loader.zig");
const render_worker = @import("render_worker.zig");

const native = build_options.gpu;

fn getenv(name: [*:0]const u8) ?[*:0]const u8 {
    return std.c.getenv(name);
}

/// Valori completi dell'etichetta nome file (+ eventuale badge «incompleto» e
/// pulsante stampa): un'unica struct usata SIA per confrontare due fotogrammi
/// SIA per disegnare, così nessun campo dimenticato può lasciare scritte vecchie.
pub const LabelOverlaySpec = struct {
    w: u32 = 0,
    h: u32 = 0,
    alpha_q: u16 = 0,
    name_buf: [512]u8 = @splat(0),
    name_len: u16 = 0,
    clickable: bool = false,
    label_hover: bool = false,
    has_print_btn: bool = false,
    print_hover: bool = false,
    truncated: bool = false,
    trunc_hover: bool = false,
    update_badge: bool = false,
    update_hover: bool = false,
    theme_mode: ui_theme.Mode = .dark,
    on_media: bool = true,

    pub fn captureLocked(state: *GuiAppState, w: u32, h: u32, label_alpha: f32) LabelOverlaySpec {
        const sh = &state.shared;
        var s = LabelOverlaySpec{
            .w = w,
            .h = h,
            .alpha_q = @intFromFloat(@round(std.math.clamp(label_alpha, 0.0, 1.0) * 500.0)),
            .clickable = sh.source == .file and sh.current_file_path.len > 0,
            .label_hover = sh.label_hover,
            .has_print_btn = print_mod.printable(state),
            .print_hover = sh.print.hover,
            .truncated = sh.truncation_reason.len > 0,
            .trunc_hover = sh.trunc_hover,
            .update_badge = sh.update.hasNotice(),
            .update_hover = sh.update.pill_hover,
            .theme_mode = state.themeMode(),
            .on_media = !sh.is_text,
        };
        const lname = gui_state_mod.labelName(state);
        const n: usize = @min(lname.len, s.name_buf.len);
        @memcpy(s.name_buf[0..n], lname[0..n]);
        s.name_len = @intCast(n);
        return s;
    }

    pub fn name(self: *const LabelOverlaySpec) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn alpha(self: *const LabelOverlaySpec) f32 {
        return @as(f32, @floatFromInt(self.alpha_q)) / 500.0;
    }

    pub fn eql(a: *const LabelOverlaySpec, b: *const LabelOverlaySpec) bool {
        return a.w == b.w and a.h == b.h and a.alpha_q == b.alpha_q and
            a.name_len == b.name_len and
            a.clickable == b.clickable and a.label_hover == b.label_hover and
            a.has_print_btn == b.has_print_btn and a.print_hover == b.print_hover and
            a.truncated == b.truncated and a.trunc_hover == b.trunc_hover and
            a.update_badge == b.update_badge and a.update_hover == b.update_hover and
            a.theme_mode == b.theme_mode and a.on_media == b.on_media and
            std.mem.eql(u8, a.name(), b.name());
    }

    pub fn rect(self: *const LabelOverlaySpec, raster: *glyph.Raster) ?zrame.Rect {
        if (self.alpha() <= 0.01) return null;
        return render_worker.filenameLabelRect(self.w, self.h, raster, self.name(), self.has_print_btn, self.truncated, self.update_badge);
    }

    pub fn draw(self: *const LabelOverlaySpec, buf: []u8, raster: *glyph.Raster) void {
        render_worker.drawFilenameLabel(
            buf,
            self.w,
            self.h,
            raster,
            self.name(),
            self.alpha(),
            if (self.has_print_btn) self.print_hover else null,
            self.clickable,
            self.label_hover,
            self.truncated,
            self.trunc_hover,
            self.update_badge,
            self.update_hover,
            ui_theme.get(self.theme_mode),
            self.on_media,
        );
    }
};

/// Valori completi della pillola micro-HUD (#89): un'unica struct usata SIA per
/// confrontare due fotogrammi SIA per disegnare la pillola (condivisa fra CPU e GPU).
pub const HudOverlaySpec = struct {
    w: u32 = 0,
    h: u32 = 0,
    alpha_q: u16 = 0,
    msg_buf: [512]u8 = @splat(0),
    msg_len: u16 = 0,
    caret_prefix_len: u16 = 0,
    has_caret: bool = false,
    fg_warn: bool = false,
    hi_border: bool = false,
    is_pdf_clickable: bool = false,
    is_jump_input: bool = false,
    in_video: bool = false,
    on_media: bool = true,
    theme_mode: ui_theme.Mode = .dark,
    tab_h: u32 = 0,

    pub fn captureLocked(state: *GuiAppState, w: u32, h: u32, in_video: bool) HudOverlaySpec {
        var s = HudOverlaySpec{
            .w = w,
            .h = h,
            .in_video = in_video,
            .theme_mode = state.themeMode(),
        };
        if (w < 120 or h < 60) return s;
        const sh = &state.shared;
        s.on_media = in_video or !sh.is_text;
        s.tab_h = if (!in_video and sh.is_text and sh.tab_bar.count > 0) sh.tab_bar.h else 0;

        var disp_buf: [512]u8 = undefined;
        var msg_txt: []const u8 = "";
        var alpha_f: f32 = 1.0;

        if (sh.page_jump_open and sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path)) {
            const digits = sh.page_jump_buf[0..sh.page_jump_len];
            msg_txt = hud_mod.formatPdfJump(&disp_buf, digits, sh.decoded.image.total_pages);
            s.has_caret = true;
            s.caret_prefix_len = @intCast(@min("Pag. ".len + digits.len, msg_txt.len));
            s.is_pdf_clickable = true;
            s.is_jump_input = true;
            alpha_f = 1.0;
        } else if (sh.hud_kind == .status and sh.link_msg_s > 0) {
            if (sh.link_msg) |m| {
                msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, m);
                s.fg_warn = sh.link_msg_warn;
                alpha_f = hud_mod.fadeAlpha(sh.link_msg_s);
            }
        } else if (sh.hud_kind == .pdf_page and sh.link_msg_s > 0 and
            sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path))
        {
            const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(sh.current_file_path).pageNumber());
            msg_txt = hud_mod.formatPdfPage(&disp_buf, cur_page, sh.decoded.image.total_pages);
            alpha_f = hud_mod.fadeAlpha(sh.link_msg_s);
            s.is_pdf_clickable = alpha_f > 0.05;
        } else if (sh.trunc_hover and sh.truncation_reason.len > 0) {
            msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, sh.truncation_reason);
            s.fg_warn = true;
        }
        if (msg_txt.len == 0) {
            if (sh.md_hover_link) |hover| {
                if (sh.text_doc) |*doc| {
                    if (doc.md) |*mdv| {
                        if (hover < mdv.doc.links.len) {
                            msg_txt = md_link.sanitizeDisplayUrl(&disp_buf, mdv.doc.links[hover].url);
                        }
                    }
                }
            }
        }
        if (msg_txt.len == 0 or alpha_f <= 0.01) return s;

        const n: usize = @min(msg_txt.len, s.msg_buf.len);
        @memcpy(s.msg_buf[0..n], msg_txt[0..n]);
        s.msg_len = @intCast(n);
        s.alpha_q = @intFromFloat(@round(std.math.clamp(alpha_f, 0.0, 1.0) * 500.0));
        s.hi_border = s.is_jump_input or (s.is_pdf_clickable and sh.pdf_hud_hover);
        return s;
    }

    pub fn msg(self: *const HudOverlaySpec) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    pub fn alpha(self: *const HudOverlaySpec) f32 {
        return @as(f32, @floatFromInt(self.alpha_q)) / 500.0;
    }

    pub fn eql(a: *const HudOverlaySpec, b: *const HudOverlaySpec) bool {
        return a.w == b.w and a.h == b.h and a.alpha_q == b.alpha_q and
            a.msg_len == b.msg_len and
            a.caret_prefix_len == b.caret_prefix_len and a.has_caret == b.has_caret and
            a.fg_warn == b.fg_warn and a.hi_border == b.hi_border and
            a.is_pdf_clickable == b.is_pdf_clickable and a.is_jump_input == b.is_jump_input and
            a.in_video == b.in_video and a.on_media == b.on_media and
            a.theme_mode == b.theme_mode and a.tab_h == b.tab_h and
            std.mem.eql(u8, a.msg(), b.msg());
    }

    pub fn draw(self: *const HudOverlaySpec, buf: []u8, small: *glyph.Raster) ?zrame.Rect {
        gui_state_mod.pdf_hud_rect.clear();
        const msg_txt = self.msg();
        const a = self.alpha();
        if (self.w < 120 or self.h < 60 or msg_txt.len == 0 or a <= 0.01) return null;

        const th = if (self.on_media) &ui_theme.dark else ui_theme.get(self.theme_mode);
        const fg_rgb = if (self.fg_warn) th.warn else th.fg;

        const margin: i32 = 10;
        const pad_x: i32 = 10;
        const pad_y: i32 = 5;
        const lh = overlay_ui.Fonts.lineH(small);
        const pill_h = lh + pad_y * 2;
        const max_pill_w = @min(@as(i32, @intCast(self.w)) - margin * 2, 680);
        if (max_pill_w <= pad_x * 2 + 12) return null;
        const max_text_w = max_pill_w - pad_x * 2;
        const tw = @min(overlay_ui.measure(small, .regular, msg_txt), max_text_w);
        const pill_w = @min(max_pill_w, tw + pad_x * 2 + (if (self.is_jump_input) @as(i32, 4) else 0));
        const px: i32 = if (self.in_video) 12 else margin;
        const py: i32 = if (self.in_video) 12 else @as(i32, @intCast(self.h)) - margin - pill_h - @as(i32, @intCast(self.tab_h));
        if (py < 0) return null;

        if (self.is_pdf_clickable) {
            gui_state_mod.pdf_hud_rect.store(px, py, pill_w, pill_h);
        }

        const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
        var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, self.w) * self.h], self.w, self.h);
        const border_base = if (self.hi_border) th.bar_border_hi else th.bar_border;
        const bg_base = if (self.hi_border) th.bar_bg_hi else th.bar_bg;
        const border_col = zicro.theme.alpha(border_base, border_base.a * a);
        const bg_col = zicro.theme.alpha(bg_base, bg_base.a * a);
        canvas.fillRoundedRect(@floatFromInt(px - 1), @floatFromInt(py - 1), @floatFromInt(pill_w + 2), @floatFromInt(pill_h + 2), 8.0, border_col);
        canvas.fillRoundedRect(@floatFromInt(px), @floatFromInt(py), @floatFromInt(pill_w), @floatFromInt(pill_h), 7.0, bg_col);
        const base = py + pad_y + small.ascent;
        _ = overlay_ui.text(buf, self.w, self.h, small, px + pad_x, base, msg_txt, fg_rgb, .{ .max_w = max_text_w, .alpha = a });
        if (self.has_caret) {
            const pref = msg_txt[0..@min(self.caret_prefix_len, msg_txt.len)];
            const cx = px + pad_x + overlay_ui.measure(small, .regular, pref) + 1;
            canvas.fillRoundedRect(@floatFromInt(cx), @floatFromInt(py + pad_y + 1), 1.5, @floatFromInt(@max(lh - 2, 8)), 0.5, zicro.theme.alpha(th.accent, 0.95));
        }
        const wi: i32 = @intCast(self.w);
        const hi: i32 = @intCast(self.h);
        const rx0: u32 = @intCast(@max(0, px - 2));
        const ry0: u32 = @intCast(@max(0, py - 2));
        const rx1: u32 = @intCast(@min(wi, px + pill_w + 2));
        const ry1: u32 = @intCast(@min(hi, py + pill_h + 2));
        if (rx1 <= rx0 or ry1 <= ry0) return null;
        return .{ .x = rx0, .y = ry0, .w = rx1 - rx0, .h = ry1 - ry0 };
    }
};

const CleanOverlayBuf = struct {
    ptr: usize = 0,
    w: u32 = 0,
    h: u32 = 0,
    lbl: LabelOverlaySpec = .{},
    hud: HudOverlaySpec = .{},
    lbl_rect: ?zrame.Rect = null,
    hud_rect: ?zrame.Rect = null,
};

pub const Job = struct {
    active: bool = false,
    need_draw: bool = false,
    snap_key: image_gpu_mod.TexKey = .{},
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

/// Thread di sfondo per init Vulkan (`Renderer.init` senza `renderer_mutex`),
/// creazione pipeline (`ImageGpu.init`) e upload texture (`prepareUpload` senza
/// `renderer_mutex`, `commitUpload` breve sotto `renderer_mutex`).
///
/// Ordine di lock aciclico:
/// - `shared.mutex` → `prep.mutex` (solo dal render worker in `trySampleLocked`);
/// - il thread di sfondo NON tiene mai `prep.mutex` mentre prende `shared.mutex`
///   o `renderer_mutex`, né tiene `renderer_mutex` durante `Renderer.init` o
///   `prepareUpload`;
/// - `r.cmd_pool` e `r.queue` vengono toccati ESCLUSIVAMENTE sotto `renderer_mutex`
///   (`ImageGpu.init`, `commitUpload`, `ImageGpu.render` e `Renderer.*` per le mesh).
const ImageGpuPrep = struct {
    const Req = struct {
        snap: image_gpu_mod.MipSnapshot,
        cancel_snap: u64,
    };

    mutex: std.Io.Mutex = .init,
    wake: wake_mod.Wake = .{},
    thread: ?std.Thread = null,
    stop: bool = false,
    trace_on: bool = false,
    pending: ?Req = null,
    stale_unpins: u32 = 0,
    in_flight_key: image_gpu_mod.TexKey = .{},
    ready_key: image_gpu_mod.TexKey = .{},
    too_large_serial: u32 = 0,
    failed_fatal: bool = false,

    fn deinit(self: *ImageGpuPrep, state: *GuiAppState) void {
        _ = state.renderer_prep_cancel.fetchAdd(1, .release);
        self.mutex.lockUncancelable(state.io);
        self.stop = true;
        self.mutex.unlock(state.io);
        self.wake.notify();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        // Drena eventuali pin residui (es. se il thread non era mai partito).
        var unpins: u32 = 0;
        self.mutex.lockUncancelable(state.io);
        if (self.pending != null) {
            self.pending = null;
            unpins += 1;
        }
        unpins += self.stale_unpins;
        self.stale_unpins = 0;
        self.mutex.unlock(state.io);
        unpinCount(state, unpins);
    }

    fn cancel(self: *ImageGpuPrep, state: *GuiAppState, clear_ready: bool) void {
        _ = state.renderer_prep_cancel.fetchAdd(1, .release);
        self.mutex.lockUncancelable(state.io);
        if (self.pending != null) {
            self.pending = null;
            self.stale_unpins += 1;
            self.wake.notify();
        }
        if (clear_ready) self.ready_key = .{};
        self.mutex.unlock(state.io);
    }

    fn clearReady(self: *ImageGpuPrep, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.ready_key = .{};
        self.mutex.unlock(io);
    }

    /// Una texture pronta, in corso o in coda che non è dell'immagine `serial`
    /// (null = nessuna immagine opaca a schermo).
    fn hasOther(self: *ImageGpuPrep, io: std.Io, serial: ?u32) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const pending_key = if (self.pending) |p| p.snap.key else image_gpu_mod.TexKey{};
        const keys = [_]image_gpu_mod.TexKey{ self.ready_key, self.in_flight_key, pending_key };
        const cur = serial orelse {
            for (keys) |k| if (k.w > 0) return true;
            return false;
        };
        // Quella corrente è già in arrivo: accodarla ha annullato la precedente e il
        // suo `commitUpload` ne libera la texture. Rilasciare qui annullerebbe lei.
        for (keys[1..]) |k| if (k.w > 0 and k.serial == cur) return false;
        for (keys) |k| if (k.w > 0 and k.serial != cur) return true;
        return false;
    }

    /// Interroga lo stato del thread di sfondo (chiamabile anche con `shared.mutex`).
    fn queryStatus(self: *ImageGpuPrep, io: std.Io, key: image_gpu_mod.TexKey) enum { ready, busy, too_large, fatal, need_start } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.failed_fatal) return .fatal;
        if (self.too_large_serial == key.serial and key.serial != 0) return .too_large;
        if (self.ready_key.eql(key) and key.w > 0) return .ready;
        if (self.in_flight_key.eql(key) and key.w > 0) return .busy;
        if (self.pending) |p| {
            if (p.snap.key.eql(key)) return .busy;
        }
        return .need_start;
    }

    /// Accoda un job di preparazione in sfondo per `snap`. Chiamato con `shared.mutex`.
    fn enqueueLocked(self: *ImageGpuPrep, state: *GuiAppState, snap: image_gpu_mod.MipSnapshot) void {
        gui_state_mod.pinStaticLocked(state) catch return;

        // Avvio pigro del thread alla prima necessità.
        if (self.thread == null) {
            self.thread = std.Thread.spawn(.{}, threadMain, .{ self, state }) catch {
                var ret = gui_state_mod.unpinStaticTakeRetiredLocked(state);
                if (ret.items.len > 0) gui_state_mod.freeRetiredStatic(state.gpa, &ret);
                self.mutex.lockUncancelable(state.io);
                self.failed_fatal = true;
                self.mutex.unlock(state.io);
                return;
            };
        }

        const csnap = state.renderer_prep_cancel.fetchAdd(1, .acq_rel) +% 1;
        self.mutex.lockUncancelable(state.io);
        if (self.pending != null) self.stale_unpins += 1;
        self.pending = .{ .snap = snap, .cancel_snap = csnap };
        self.mutex.unlock(state.io);
        self.wake.notify();
    }

    fn unpinCount(state: *GuiAppState, n: u32) void {
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            state.shared.mutex.lockUncancelable(state.io);
            var ret = gui_state_mod.unpinStaticTakeRetiredLocked(state);
            state.shared.mutex.unlock(state.io);
            if (ret.items.len > 0) gui_state_mod.freeRetiredStatic(state.gpa, &ret);
        }
    }

    fn isStopped(self: *ImageGpuPrep, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stop;
    }

    fn threadMain(self: *ImageGpuPrep, state: *GuiAppState) void {
        while (true) {
            const wake_snap = self.wake.prepare();
            self.mutex.lockUncancelable(state.io);
            const stale = self.stale_unpins;
            self.stale_unpins = 0;
            const stopping = self.stop;
            const req_opt = self.pending;
            self.pending = null;
            if (!stopping) {
                if (req_opt) |rq| self.in_flight_key = rq.snap.key;
            }
            self.mutex.unlock(state.io);

            if (stale > 0) unpinCount(state, stale);
            if (stopping) {
                if (req_opt != null) unpinCount(state, 1);
                return;
            }
            if (req_opt) |rq| {
                self.runOne(state, rq);
                unpinCount(state, 1);
                self.mutex.lockUncancelable(state.io);
                self.in_flight_key = .{};
                self.mutex.unlock(state.io);
                continue;
            }
            self.wake.wait(wake_snap, 500 * std.time.ns_per_ms);
        }
    }

    fn runOne(self: *ImageGpuPrep, state: *GuiAppState, rq: Req) void {
        if (state.renderer_prep_cancel.load(.acquire) != rq.cancel_snap or self.isStopped(state.io)) return;

        // 1) Init Vulkan FUORI da `renderer_mutex` (400-500 ms a freddo): non blocca
        //    né il render worker (che intanto disegna in CPU) né `nav.commitInstall`.
        state.renderer_mutex.lockUncancelable(state.io);
        const need_renderer = !state.renderer_ready and !state.renderer_failed and !state.image_gpu_disabled;
        const already_disabled = state.renderer_failed or state.image_gpu_disabled;
        state.renderer_mutex.unlock(state.io);
        if (already_disabled) {
            self.mutex.lockUncancelable(state.io);
            self.failed_fatal = true;
            self.mutex.unlock(state.io);
            return;
        }
        if (need_renderer) {
            const init_t0 = std.Io.Clock.awake.now(state.io).nanoseconds;
            var new_r = gpu.Renderer.init(state.gpa, .{}) catch |e| {
                if (self.trace_on) std.debug.print("[img-gpu] vulkan_init fallita: {s}\n", .{@errorName(e)});
                state.renderer_mutex.lockUncancelable(state.io);
                state.image_gpu_disabled = true;
                state.renderer_mutex.unlock(state.io);
                self.mutex.lockUncancelable(state.io);
                self.failed_fatal = true;
                self.mutex.unlock(state.io);
                return;
            };
            var discard = false;
            state.renderer_mutex.lockUncancelable(state.io);
            if (state.renderer_ready or state.renderer_failed or state.image_gpu_disabled or self.isStopped(state.io)) {
                // Una mesh ha creato il renderer intanto, oppure siamo in chiusura:
                // butta il nostro fuori dal lock.
                discard = true;
            } else {
                state.renderer = new_r;
                state.renderer_ready = true;
                state.renderer_gen +%= 1;
            }
            state.renderer_mutex.unlock(state.io);
            if (discard) {
                new_r.deinit();
            } else if (self.trace_on) {
                const ms = @as(f64, @floatFromInt(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - init_t0))) / 1e6;
                std.debug.print("[img-gpu] vulkan_init_ms={d:.2}\n", .{ms});
            }
        }

        if (state.renderer_prep_cancel.load(.acquire) != rq.cancel_snap or self.isStopped(state.io)) return;

        // 2) Init pipeline 2D (breve, usa `r.cmd_pool` sotto `renderer_mutex`) e
        //    acquisizione pin su `r.device` (`renderer_device_users += 1`) per lo
        //    staging fuori lock.
        var dev: vk.VkDevice = null;
        var mem_props: vk.VkPhysicalDeviceMemoryProperties = undefined;
        var max_dim: u32 = 0;
        var gen: u64 = 0;
        var already_has = false;

        state.renderer_mutex.lockUncancelable(state.io);
        prep_blk: {
            if (!state.renderer_ready or state.renderer_failed or state.image_gpu_disabled) {
                break :prep_blk;
            }
            if (!state.renderer.dmabuf_capable) {
                state.image_gpu_disabled = true;
                break :prep_blk;
            }
            if (!state.image_gpu.ready) {
                const pipe_t0 = std.Io.Clock.awake.now(state.io).nanoseconds;
                state.image_gpu = image_gpu_mod.ImageGpu.init(&state.renderer) catch |e| {
                    if (self.trace_on) std.debug.print("[img-gpu] init fallita: {s}\n", .{@errorName(e)});
                    state.image_gpu_disabled = true;
                    break :prep_blk;
                };
                if (self.trace_on) {
                    const ms = @as(f64, @floatFromInt(@max(0, std.Io.Clock.awake.now(state.io).nanoseconds - pipe_t0))) / 1e6;
                    std.debug.print("[img-gpu] pipeline_init_ms={d:.2}\n", .{ms});
                }
            }
            if (state.image_gpu.hasTexture(rq.snap.key)) {
                already_has = true;
                break :prep_blk;
            }
            dev = state.renderer.device;
            mem_props = state.renderer.mem_props;
            max_dim = state.renderer.max_image_dim_2d;
            gen = state.renderer_gen;
            _ = state.renderer_device_users.fetchAdd(1, .acq_rel);
        }
        const disabled_now = state.image_gpu_disabled or state.renderer_failed;
        state.renderer_mutex.unlock(state.io);

        if (disabled_now) {
            self.mutex.lockUncancelable(state.io);
            self.failed_fatal = true;
            self.mutex.unlock(state.io);
            return;
        }
        if (already_has) {
            self.notifyReady(state, rq.snap.key);
            return;
        }
        if (dev == null) return;

        // 3) Staging + `@memcpy` mip FUORI da `renderer_mutex` (controlla cancel ogni 2 MiB).
        var lost_device = false;
        var uploaded_ok = false;
        var up_ns: u64 = 0;
        var mip_n: u8 = 0;
        var tex_bytes: u64 = 0;
        var slots_bytes: u64 = 0;
        {
            defer _ = state.renderer_device_users.fetchSub(1, .release);

            var staged = image_gpu_mod.prepareUpload(
                state.io,
                dev,
                &mem_props,
                max_dim,
                &rq.snap,
                &state.renderer_prep_cancel,
                rq.cancel_snap,
            ) catch |e| {
                if (e == error.Canceled) return;
                if (e == error.TooLarge) {
                    self.mutex.lockUncancelable(state.io);
                    self.too_large_serial = rq.snap.key.serial;
                    self.mutex.unlock(state.io);
                    return;
                }
                if (e == error.VulkanDeviceLost) {
                    lost_device = true;
                } else {
                    state.renderer_mutex.lockUncancelable(state.io);
                    state.image_gpu_disabled = true;
                    state.renderer_mutex.unlock(state.io);
                    self.mutex.lockUncancelable(state.io);
                    self.failed_fatal = true;
                    self.mutex.unlock(state.io);
                }
                if (self.trace_on) std.debug.print("[img-gpu] prepareUpload fallito: {s}\n", .{@errorName(e)});
                return;
            };

            // 4) Commit GPU breve (`r.cmd_pool` + `r.queue`) sotto `renderer_mutex`.
            state.renderer_mutex.lockUncancelable(state.io);
            const still_valid = state.renderer_ready and state.renderer_gen == gen and
                state.image_gpu.ready and !state.image_gpu_disabled and
                state.renderer_prep_cancel.load(.acquire) == rq.cancel_snap and !self.isStopped(state.io);
            if (still_valid) {
                state.image_gpu.commitUpload(state.io, &state.renderer, &staged) catch |e| {
                    if (e == error.VulkanDeviceLost) {
                        lost_device = true;
                    } else {
                        state.image_gpu_disabled = true;
                        self.mutex.lockUncancelable(state.io);
                        self.failed_fatal = true;
                        self.mutex.unlock(state.io);
                    }
                    if (self.trace_on) std.debug.print("[img-gpu] commitUpload fallito: {s}\n", .{@errorName(e)});
                };
                if (!lost_device and !state.image_gpu_disabled) {
                    uploaded_ok = true;
                    up_ns = state.image_gpu.last_upload_ns;
                    mip_n = state.image_gpu.tex_mip_n;
                    tex_bytes = state.image_gpu.tex_alloc_bytes;
                    slots_bytes = state.image_gpu.slotsAllocBytes();
                }
            } else {
                // Annullato o device perso durante lo staging: `dev` è ancora vivo
                // finché teniamo `renderer_device_users > 0`.
                staged.destroy(dev);
            }
            state.renderer_mutex.unlock(state.io);
        }

        // Gestione device perso DOPO aver rilasciato `renderer_device_users`, così
        // `destroyRendererOnLossLocked` non attende se stesso.
        if (lost_device) {
            state.renderer_mutex.lockUncancelable(state.io);
            if (state.renderer_ready and state.renderer_gen == gen) {
                gui_state_mod.imageGpuLostLocked(state);
            }
            state.renderer_mutex.unlock(state.io);
            self.clearReady(state.io);
            return;
        }

        if (uploaded_ok) {
            if (self.trace_on) {
                const up_ms = @as(f64, @floatFromInt(up_ns)) / 1e6;
                const tex_mb = @as(f64, @floatFromInt(tex_bytes)) / (1024.0 * 1024.0);
                const slots_mb = @as(f64, @floatFromInt(slots_bytes)) / (1024.0 * 1024.0);
                std.debug.print("[img-gpu] upload_ms={d:.2} size={d}x{d} mips={d} tex_mb={d:.2} slots_mb={d:.2}\n", .{ up_ms, rq.snap.key.w, rq.snap.key.h, mip_n, tex_mb, slots_mb });
            }
            self.notifyReady(state, rq.snap.key);
        }
    }

    fn notifyReady(self: *ImageGpuPrep, state: *GuiAppState, key: image_gpu_mod.TexKey) void {
        self.mutex.lockUncancelable(state.io);
        self.ready_key = key;
        self.mutex.unlock(state.io);
        state.shared.mutex.lockUncancelable(state.io);
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
        state.render_wake.notify();
    }
};

pub const ImageGpuWorker = struct {
    /// Numero di tentativi `.busy` consecutivi a 60 Hz (~66 ms) prima di
    /// considerare la finestra nascosta/occlusa e scendere al riposo a 20 Hz.
    const busy_hidden_after: u32 = 4;

    mode: enum { off, auto, force } = .off,
    trace_on: bool = false,
    seen_serial: u32 = 0,
    open_zoom: f32 = 0,
    open_pan: [2]f32 = .{ 0, 0 },
    open_rot: u2 = 0,
    open_w: u32 = 0,
    open_h: u32 = 0,
    active: bool = false,
    verified: bool = false,
    base_commits: u32 = 0,
    busy_retry: bool = false,
    busy_misses: u32 = 0,
    parent_clean: bool = false,
    parent_w: u32 = 0,
    parent_h: u32 = 0,
    parent_had_complex: bool = false,
    parent_lbl: LabelOverlaySpec = .{},
    parent_hud: HudOverlaySpec = .{},
    parent_lbl_rect: ?zrame.Rect = null,
    parent_hud_rect: ?zrame.Rect = null,
    /// Stato per puntatore dei 3 buffer nel giro di `presentRgbaSwap`: permette di
    /// aggiornare etichetta e pillola HUD con `clearRectRgba` + dirty-rect senza
    /// mai azzerare né copiare i 33 MB a 4K durante zoom e pan.
    clean_bufs: [3]CleanOverlayBuf = @splat(.{}),
    clean_next: usize = 0,
    too_large_serial: u32 = 0,
    has_tex: bool = false,
    has_slots: bool = false,
    last_slots_bytes: u64 = 0,
    prep: ImageGpuPrep = .{},

    pub fn init(trace_on: bool) ImageGpuWorker {
        return .{
            .trace_on = trace_on,
            .prep = .{ .trace_on = trace_on },
            .mode = blk: {
                if (comptime !native or builtin.os.tag != .linux or builtin.abi == .android) break :blk .off;
                if (getenv("ZUER_IMAGE_GPU")) |raw| {
                    const s = std.mem.sliceTo(raw, 0);
                    if (std.mem.eql(u8, s, "0")) break :blk .off;
                    if (std.mem.eql(u8, s, "1")) break :blk .force;
                }
                break :blk .auto;
            },
        };
    }

    pub fn deinit(self: *ImageGpuWorker, state: *GuiAppState) void {
        self.prep.deinit(state);
    }

    pub fn recordCpuFirstFrame(self: *ImageGpuWorker, serial: u32, vz: f32, pan_x: f32, pan_y: f32, rot: u2, w: u32, h: u32) void {
        if (self.seen_serial != serial) {
            self.seen_serial = serial;
            self.open_zoom = vz;
            self.open_pan = .{ pan_x, pan_y };
            self.open_rot = rot;
            self.open_w = w;
            self.open_h = h;
        }
    }

    /// Vero se il primo commit dmabuf è appena stato confermato dal compositor:
    /// serve un giro per svuotare il buffer parent senza lampi.
    pub fn checkImportVerified(self: *ImageGpuWorker, win: *const zrame.Window) bool {
        if (self.active and !self.verified and win.videoFramesShown() != self.base_commits) {
            self.verified = true;
            self.parent_clean = false;
            return true;
        }
        return false;
    }

    fn anySlotFree(win: *zrame.Window) bool {
        var i: usize = 0;
        while (i < image_gpu_mod.slot_count) : (i += 1) {
            if (win.videoSlotFree(@intCast(image_gpu_mod.slot_base + i))) return true;
        }
        return false;
    }

    /// Vero quando l'ultimo frame GPU ha trovato tutti gli slot occupati (`.busy`)
    /// e va ritentato per non perdere l'ultima vista. Se uno slot si è liberato
    /// ritenta subito; se tutti restano occupati oltre `busy_hidden_after` giri
    /// (finestra nascosta) smette di ridisegnare finché non torna libero uno slot.
    pub fn shouldRetryBusy(self: *const ImageGpuWorker, win: *zrame.Window) bool {
        if (!self.busy_retry) return false;
        if (anySlotFree(win)) return true;
        return self.busy_misses < busy_hidden_after;
    }

    /// Tiene il loop a 60 Hz solo durante i primi tentativi `.busy` su finestra
    /// visibile; a finestra nascosta torna al riposo da 50 ms (20 risvegli/s).
    pub fn wantActive60(self: *const ImageGpuWorker) bool {
        return self.busy_retry and self.busy_misses < busy_hidden_after;
    }

    /// Vero se texture o slot vanno liberati: non c'è più un'immagine opaca a schermo
    /// (`serial` null) oppure è un'altra. Chiede anche al thread di sfondo, che può
    /// aver finito un caricamento dopo il cambio file.
    pub fn wantRelease(self: *ImageGpuWorker, io: std.Io, serial: ?u32) bool {
        if (self.mode == .off) return false;
        if (self.prep.hasOther(io, serial)) return true;
        return serial == null and (self.has_tex or (self.has_slots and !self.active));
    }

    pub fn invalidateCleanBufs(self: *ImageGpuWorker) void {
        self.clean_bufs = @splat(.{});
    }

    fn findCleanBuf(self: *const ImageGpuWorker, ptr: usize, w: u32, h: u32) ?usize {
        for (self.clean_bufs, 0..) |cb, i| {
            if (cb.ptr == ptr and cb.w == w and cb.h == h) return i;
        }
        return null;
    }

    /// Tenta di preparare il frame immagine sul percorso GPU 2D (#81).
    /// Ritorna false quando deve girare il percorso CPU. Con `shared.mutex`.
    pub fn trySampleLocked(
        self: *ImageGpuWorker,
        state: *GuiAppState,
        win: *zrame.Window,
        composited_rgba: *[]align(4) u8,
        name_raster: *?glyph.Raster,
        ui_body: *?glyph.Raster,
        ui_small: *?glyph.Raster,
        spin_frame: *u32,
        prev_pdf_fs: *bool,
        cur_w: u32,
        cur_h: u32,
        label_alpha: f32,
        non_label_render: bool,
        out_job: *Job,
    ) bool {
        if (comptime !native or builtin.os.tag != .linux or builtin.abi == .android) return false;
        if (self.mode == .off) return false;
        const sh = &state.shared;
        if (state.image_gpu_disabled or state.renderer_failed) return false;
        if (sh.decoded != .image or sh.static_has_alpha or sh.anim_active) return false;
        if (sh.static_w == 0 or sh.static_h == 0 or sh.static_rgba.len < @as(usize, sh.static_w) * sh.static_h * 4) return false;
        if (self.too_large_serial == sh.static_serial) return false;
        if (sh.fx.isActive() or sh.yt.isActive() or sh.home.isActive()) return false;
        // Ricerca aperta (es. PDF con match evidenziati): ridipingere l'intero
        // overlay parent a ogni passo di zoom a 4K porta i mostrati sotto la CPU
        // (25,1 vs 26,2 fps misurati); finché la ricerca è aperta si resta su CPU.
        if (sh.search.open) return false;
        if (!win.dmabufAvailable() or !win.dmabufSupported(vk.DRM_FORMAT_ABGR8888, vk.DRM_FORMAT_MOD_LINEAR)) return false;

        // Calcolo vista identico a `paintImageLocked`.
        const pdf_fs = win.fullscreen and gui_state_mod.isPdfPath(sh.current_file_path);
        if (pdf_fs and !prev_pdf_fs.*) sh.pan_y = 1e9;
        prev_pdf_fs.* = pdf_fs;
        const dims = compose.rotatedDims(sh.static_w, sh.static_h, sh.rotation);
        const vz = input.viewZoom(sh.zoom, pdf_fs, cur_w, cur_h, dims[0], dims[1]);
        input.clampImagePan(&sh.pan_x, &sh.pan_y, vz, cur_w, cur_h, dims[0], dims[1]);
        if (sh.search.open and sh.search.results == .pdf and sh.search.scroll_pending) {
            search_bar.scrollToActivePdfLocked(state, cur_w, cur_h, vz);
        }

        // Apertura non più lenta e cambio immagine senza lampi (#81): il primo
        // fotogramma di ogni immagine nuova va sempre in CPU (così al passaggio
        // immagine→immagine il piano precedente si nasconde solo dopo il nuovo
        // frame CPU e non si carica nessuna texture se l'utente sfoglia soltanto).
        if (self.seen_serial != sh.static_serial) return false;
        if (!self.active) {
            if (self.mode == .auto and !image_gpu_mod.meetsThreshold(cur_w, cur_h, sh.static_w, sh.static_h)) return false;
            const view_changed = vz != self.open_zoom or
                sh.pan_x != self.open_pan[0] or sh.pan_y != self.open_pan[1] or
                sh.rotation != self.open_rot or cur_w != self.open_w or cur_h != self.open_h;
            if (!view_changed) return false;
        }

        gui_state_mod.ensureMipsLocked(state);
        const snap = image_gpu_mod.MipSnapshot.fromMipChain(sh.static_rgba, sh.static_w, sh.static_h, sh.static_serial, &sh.mips);
        if (snap.totalBytes() > image_gpu_mod.max_tex_bytes) {
            self.too_large_serial = sh.static_serial;
            return false;
        }

        // Preparazione asincrona in sfondo (#81): finché Vulkan e la texture
        // non sono pronti, torniamo false così il render worker continua a
        // dipingere in CPU senza bloccarsi al primo zoom.
        switch (self.prep.queryStatus(state.io, snap.key)) {
            .ready => {
                self.has_tex = true;
            },
            .busy => return false,
            .too_large => {
                self.too_large_serial = sh.static_serial;
                return false;
            },
            .fatal => return false,
            .need_start => {
                self.prep.enqueueLocked(state, snap);
                return false;
            },
        }

        const th = state.windowTheme();

        // Mantieni coerenti gli hit-rect atomici anche nei giri in cui il parent
        // non viene ridipinto.
        const pdf_hud_clickable = (sh.page_jump_open or (sh.hud_kind == .pdf_page and hud_mod.fadeAlpha(sh.link_msg_s) > 0.05)) and
            sh.decoded == .image and sh.decoded.image.total_pages > 1 and gui_state_mod.isPdfPath(sh.current_file_path);
        if (!pdf_hud_clickable) gui_state_mod.pdf_hud_rect.clear();
        if (sh.search.open or sh.help or sh.info or sh.menu.open or sh.update.card_open or sh.print.phase != .none) {
            print_mod.button.store(0, .monotonic);
            gui_state_mod.label_rect.store(0, .monotonic);
            gui_state_mod.trunc_badge_rect.clear();
            update_popup.pill_rect.clear();
        }

        const simple_overlays = !sh.help and !sh.info and !sh.menu.open and !sh.update.card_open and sh.print.phase == .none;
        const size_same = self.parent_w == cur_w and self.parent_h == cur_h;

        var need_parent_present = false;
        var parent_dirty: ?zrame.Rect = null;

        if (self.verified) {
            if (simple_overlays) {
                const lbl_spec = LabelOverlaySpec.captureLocked(state, cur_w, cur_h, label_alpha);
                const hud_spec = HudOverlaySpec.captureLocked(state, cur_w, cur_h, false);
                const lbl_changed = !self.parent_lbl.eql(&lbl_spec);
                const hud_changed = !self.parent_hud.eql(&hud_spec);
                const need_parent = !self.parent_clean or !size_same or self.parent_had_complex or lbl_changed or hud_changed;
                if (need_parent) {
                    if (self.parent_had_complex) self.invalidateCleanBufs();
                    const buf_ptr = @intFromPtr(composited_rgba.ptr);
                    const cidx = self.findCleanBuf(buf_ptr, cur_w, cur_h);
                    const new_lbl_rect: ?zrame.Rect = if (name_raster.*) |*r| lbl_spec.rect(r) else null;

                    if (cidx) |ci| {
                        // Buffer già trasparente a questa taglia: aggiorna SOLO i
                        // rettangolini cambiati in QUESTO buffer (pochi KB, zero memset 33 MB).
                        const cb = &self.clean_bufs[ci];
                        if (!cb.lbl.eql(&lbl_spec)) {
                            if (cb.lbl_rect) |r| render_worker.clearRectRgba(composited_rgba.*, cur_w, r);
                            if (name_raster.*) |*r| lbl_spec.draw(composited_rgba.*, r);
                            cb.lbl_rect = new_lbl_rect;
                            cb.lbl = lbl_spec;
                        }
                        var drawn_hud: ?zrame.Rect = cb.hud_rect;
                        if (!cb.hud.eql(&hud_spec)) {
                            if (cb.hud_rect) |r| render_worker.clearRectRgba(composited_rgba.*, cur_w, r);
                            drawn_hud = if (ui_small.*) |*sm| hud_spec.draw(composited_rgba.*, sm) else null;
                            cb.hud_rect = drawn_hud;
                            cb.hud = hud_spec;
                        }
                        if (!self.parent_clean or !size_same or self.parent_had_complex) {
                            parent_dirty = null;
                        } else {
                            var scr_dirty: ?zrame.Rect = null;
                            if (lbl_changed) scr_dirty = render_worker.unionRectOpt(scr_dirty, render_worker.unionRectOpt(self.parent_lbl_rect, new_lbl_rect));
                            if (hud_changed) scr_dirty = render_worker.unionRectOpt(scr_dirty, render_worker.unionRectOpt(self.parent_hud_rect, drawn_hud));
                            parent_dirty = scr_dirty;
                        }
                        self.parent_lbl_rect = new_lbl_rect;
                        self.parent_hud_rect = drawn_hud;
                        need_parent_present = true;
                    } else {
                        // Prima volta che QUESTO buffer dello swap gira a W×H:
                        // azzera una volta sola e registralo in `clean_bufs`.
                        @memset(composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
                        if (name_raster.*) |*r| lbl_spec.draw(composited_rgba.*, r);
                        const drawn_hud = if (ui_small.*) |*sm| hud_spec.draw(composited_rgba.*, sm) else null;
                        const slot = self.clean_next % self.clean_bufs.len;
                        self.clean_next +%= 1;
                        self.clean_bufs[slot] = .{
                            .ptr = buf_ptr,
                            .w = cur_w,
                            .h = cur_h,
                            .lbl = lbl_spec,
                            .hud = hud_spec,
                            .lbl_rect = new_lbl_rect,
                            .hud_rect = drawn_hud,
                        };
                        if (self.parent_clean and size_same and !self.parent_had_complex) {
                            var scr_dirty: ?zrame.Rect = null;
                            if (lbl_changed) scr_dirty = render_worker.unionRectOpt(scr_dirty, render_worker.unionRectOpt(self.parent_lbl_rect, new_lbl_rect));
                            if (hud_changed) scr_dirty = render_worker.unionRectOpt(scr_dirty, render_worker.unionRectOpt(self.parent_hud_rect, drawn_hud));
                            parent_dirty = scr_dirty;
                        } else {
                            parent_dirty = null;
                        }
                        self.parent_lbl_rect = new_lbl_rect;
                        self.parent_hud_rect = drawn_hud;
                        need_parent_present = true;
                    }
                    self.parent_clean = true;
                    self.parent_w = cur_w;
                    self.parent_h = cur_h;
                    self.parent_had_complex = false;
                    self.parent_lbl = lbl_spec;
                    self.parent_hud = hud_spec;
                }
            } else {
                // Popup (aiuto, info, stampa): ridisegna sempre l'overlay intero
                // e invalida i buffer puliti (nessun hash a mano).
                self.invalidateCleanBufs();
                @memset(composited_rgba.*[0 .. @as(usize, cur_w) * cur_h * 4], 0);
                if (name_raster.*) |*r| {
                    LabelOverlaySpec.captureLocked(state, cur_w, cur_h, label_alpha).draw(composited_rgba.*, r);
                } else {
                    print_mod.button.store(0, .monotonic);
                    gui_state_mod.label_rect.store(0, .monotonic);
                    gui_state_mod.trunc_badge_rect.clear();
                }
                render_worker.drawOverlaysLocked(state, composited_rgba.*, cur_w, cur_h, name_raster, ui_body, ui_small, spin_frame, true, win.fullscreen, win.scaleFactor(), false);
                self.parent_clean = true;
                self.parent_w = cur_w;
                self.parent_h = cur_h;
                self.parent_had_complex = true;
                self.parent_lbl_rect = null;
                self.parent_hud_rect = null;
                need_parent_present = true;
                parent_dirty = null;
            }
        }

        const need_draw = non_label_render or !self.active or !self.verified;
        out_job.* = .{
            .active = true,
            .need_draw = need_draw,
            .snap_key = snap.key,
            .params = .{
                .win_w = cur_w,
                .win_h = cur_h,
                .src_w = sh.static_w,
                .src_h = sh.static_h,
                .rotation = sh.rotation,
                .view_zoom = vz,
                .pan_x = sh.pan_x,
                .pan_y = sh.pan_y,
                .corner_radius = win.contentCornerPx(),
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

    /// Libera la texture sorgente e gli slot dmabuf già rilasciati dal compositor
    /// quando si lascia l'immagine. Fuori da `shared.mutex`.
    pub fn releaseTexture(self: *ImageGpuWorker, state: *GuiAppState, win: *zrame.Window) void {
        self.prep.cancel(state, true);
        var slots_live = false;
        state.renderer_mutex.lockUncancelable(state.io);
        if (state.renderer_ready and state.image_gpu.ready) {
            state.image_gpu.releaseTexture(&state.renderer);
            if (!self.active) {
                _ = state.image_gpu.releaseFreeSlots(&state.renderer, win);
            }
            slots_live = state.image_gpu.hasLiveSlots();
            if (!slots_live) self.last_slots_bytes = 0;
        }
        state.renderer_mutex.unlock(state.io);
        self.has_tex = false;
        self.has_slots = slots_live;
    }

    /// Nasconde il piano GPU dopo che un frame CPU pieno è stato presentato.
    /// Chiede anche a Zicro di distruggere i `wl_buffer` degli slot 1..3 sul
    /// thread finestra, così il compositor rilascia subito i dmabuf (Shmem).
    pub fn hideAfterCpuPresent(self: *ImageGpuWorker, state: *GuiAppState, win: *zrame.Window, release_tex: bool) void {
        if (!self.active) return;
        win.hideVideo();
        win.releaseVideoSlots(image_gpu_mod.slot_mask);
        self.active = false;
        self.verified = false;
        self.parent_clean = false;
        self.busy_retry = false;
        self.busy_misses = 0;
        if (comptime native) {
            if (release_tex) self.releaseTexture(state, win);
        }
    }

    /// Nasconde il piano GPU dai rami loader/video (solo se `hide_plane` è vero;
    /// su `gpu_video` mpv sta già usando il piano sui suoi slot 4..7, mentre
    /// `releaseVideoSlots(slot_mask)` distrugge solo i `wl_buffer` degli slot 1..3).
    pub fn hideFromOtherBranch(self: *ImageGpuWorker, state: *GuiAppState, win: *zrame.Window, hide_plane: bool, wait_taken: bool) void {
        if (self.active) {
            if (hide_plane) {
                if (wait_taken) _ = win.waitFrameTaken(50);
                win.hideVideo();
            }
            win.releaseVideoSlots(image_gpu_mod.slot_mask);
            self.active = false;
            self.verified = false;
            self.parent_clean = false;
            self.busy_retry = false;
            self.busy_misses = 0;
        }
        if (comptime native) {
            if (self.has_tex or self.has_slots) {
                if (self.has_slots) win.releaseVideoSlots(image_gpu_mod.slot_mask);
                self.releaseTexture(state, win);
            }
        }
    }

    /// Esegue il render GPU su slot libero 1..3 e `presentDmabuf` FUORI da
    /// `shared.mutex` (init Vulkan e upload texture girano già in `ImageGpuPrep`).
    /// Su errore ripiega silenziosamente sulla CPU senza spegnere il 3D.
    /// Ritorna true se è stato presentato un frame GPU.
    pub fn renderAndPresent(
        self: *ImageGpuWorker,
        state: *GuiAppState,
        win: *zrame.Window,
        composited_rgba: *[]align(4) u8,
        job: *const Job,
        f_w: u32,
        f_h: u32,
        f_label_alpha: f32,
        present_pulse: *u32,
        last_label_alpha: *f32,
        full_frame_w: *u32,
        loader_clean_w: *u32,
        loader_clean_h: *u32,
        vid_full_w: *u32,
        vid_full_h: *u32,
        tr_gpu_ns: *u64,
        tr_gpu_frames: *u32,
    ) bool {
        var fallback_cpu = false;
        var was_busy = false;
        var res_ready: ?@FieldType(image_gpu_mod.RenderResult, "ready") = null;

        state.renderer_mutex.lockUncancelable(state.io);
        gpu_blk: {
            if (!state.renderer_ready or !state.image_gpu.ready or !state.image_gpu.hasTexture(job.snap_key)) {
                self.prep.clearReady(state.io);
                self.has_tex = false;
                fallback_cpu = true;
                break :gpu_blk;
            }
            if (job.need_draw) {
                const rr = state.image_gpu.render(state.io, &state.renderer, win, job.params) catch |e| {
                    if (e == error.VulkanDeviceLost) {
                        gui_state_mod.imageGpuLostLocked(state);
                        self.prep.clearReady(state.io);
                        self.has_tex = false;
                    } else {
                        state.image_gpu_disabled = true;
                    }
                    if (self.trace_on) std.debug.print("[img-gpu] render fallito: {s}\n", .{@errorName(e)});
                    fallback_cpu = true;
                    break :gpu_blk;
                };
                switch (rr) {
                    .busy => {
                        was_busy = true;
                    },
                    .ready => |rd| {
                        res_ready = rd;
                        self.has_slots = true;
                        if (self.trace_on) {
                            const sb = state.image_gpu.slotsAllocBytes();
                            if (sb != self.last_slots_bytes) {
                                self.last_slots_bytes = sb;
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
            self.busy_retry = false;
            self.busy_misses = 0;
            state.shared.mutex.lockUncancelable(state.io);
            state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
            return false;
        }

        if (was_busy) {
            self.busy_retry = true;
            if (self.busy_misses < busy_hidden_after) self.busy_misses += 1;
        }

        var did_present = false;
        if (res_ready) |rd| {
            self.busy_retry = false;
            self.busy_misses = 0;
            const first_present = !self.active;
            if (first_present) {
                self.base_commits = win.videoFramesShown();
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
                return false;
            }
            self.active = true;
            if (first_present) {
                self.verified = false;
                self.parent_clean = false;
                present_pulse.* = @max(present_pulse.*, 4);
            }
            did_present = true;
            if (self.trace_on) {
                tr_gpu_ns.* += rd.gpu_ns;
                tr_gpu_frames.* += 1;
            }
        }

        if (job.need_parent_present) {
            win.presentRgbaSwap(f_w, f_h, composited_rgba, job.parent_dirty);
            loader_clean_w.* = 0;
            loader_clean_h.* = 0;
            vid_full_w.* = 0;
            vid_full_h.* = 0;
            full_frame_w.* = 0;
        }
        if (!was_busy and present_pulse.* > 0) present_pulse.* -= 1;
        last_label_alpha.* = f_label_alpha;
        return did_present;
    }
};
