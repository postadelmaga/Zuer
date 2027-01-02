//! Interfaccia e coordinamento dell'aggiornamento automatico (#90).
//!
//! - Pillola accanto al nome file (`pill_rect`), riga nella schermata iniziale
//!   (`home_rect`) e toggle «Controllo aggiornamenti: sì/no» nel popup di aiuto
//!   (`help_toggle_rect`).
//! - Scheda aggiornamento nello stile di `info_popup` / `help_popup`: versione
//!   attuale e nuova, «Aggiorna e riavvia» (su Linux o installazioni non
//!   auto-aggiornabili: «Apri la pagina»), «Novità», «Salta questa versione»,
//!   barra di avanzamento + «Annulla» in download, errore in una frase con
//!   ripiego «Apri la pagina», e «Chiudi le altre finestre di Zuer» + «Riprova».
//! - Thread di controllo ritardato (~10 s) e thread di download/applicazione,
//!   entrambi annullabili e con zero risvegli a riposo.

const std = @import("std");
const i18n = @import("i18n.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const zicro = @import("zicro");
const paint = zicro.paint;
const zrame = @import("zrame");
const glyph = @import("glyph.zig");
const ui_theme = @import("ui_theme.zig");
const overlay_ui = @import("overlay_ui.zig");
const hud_mod = @import("hud.zig");
const info_fmt = @import("info_format.zig");
const crash_report = @import("crash_report.zig");
const updater = @import("updater.zig");
const updater_net = @import("updater_net.zig");
const updater_apply = @import("updater_apply.zig");
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

pub const Phase = enum(u8) {
    idle,
    checking,
    available,
    downloading,
    verifying,
    blocked_instances,
    applying,
    restarting,
    failed,
};

pub const BtnId = enum(u8) {
    none = 0,
    primary_update,
    open_page,
    release_notes,
    skip_version,
    cancel_download,
    retry_apply,
};

pub const BtnSlot = struct {
    id: BtnId = .none,
    rect: [4]i32 = .{ 0, 0, 0, 0 },
};

/// Stato protetto da `GuiAppState.Shared.mutex`.
pub const Ui = struct {
    phase: Phase = .idle,
    card_open: bool = false,
    auto_enabled: bool = true,
    env_disabled: bool = false,
    can_self_update: bool = false,
    info: ?updater.UpdateInfo = null,
    pill_hover: bool = false,
    home_hover: bool = false,
    help_toggle_hover: bool = false,
    hover_btn: i8 = -1,
    card_rect: [4]i32 = .{ 0, 0, 0, 0 },
    btns: [3]BtnSlot = .{ .{}, .{}, .{} },
    n_btns: u8 = 0,
    err_buf: [192]u8 = @splat(0),
    err_len: u8 = 0,
    check_in_flight: bool = false,

    pub fn errMsg(self: *const Ui) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    pub fn setErr(self: *Ui, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = @intCast(n);
    }

    /// Vero se c'è una notifica di aggiornamento da mostrare nella pillola / Home.
    pub fn hasNotice(self: *const Ui) bool {
        if (self.env_disabled or !self.auto_enabled) return false;
        if (self.info == null) return false;
        return self.phase != .idle and self.phase != .checking;
    }

    pub fn canCloseCard(self: *const Ui) bool {
        return self.phase != .applying and self.phase != .restarting;
    }
};

/// Stato fuori lock su `GuiAppState` (lock di istanza, cancellazione, progresso).
pub const Runtime = struct {
    elig: updater_apply.Eligibility = .{},
    inst_lock: updater_apply.InstanceLock = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    progress_bytes: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    test_auto_apply: bool = false,
};

/// Rettangoli cliccabili scritti dal render worker e letti dal thread finestra.
pub var pill_rect: hud_mod.RectAtom = .{};
pub var home_rect: hud_mod.RectAtom = .{};
pub var help_toggle_rect: hud_mod.RectAtom = .{};

fn envCheckDisabled() bool {
    if (!updater.isCompiledEnabled()) return true;
    if (getenv("ZUER_NO_UPDATE_CHECK")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0 and !std.mem.eql(u8, s, "0")) return true;
    }
    return false;
}

/// Inizializza stato, lock di istanza, pulizia residui e controllo ritardato.
/// Da chiamare una volta all'avvio dopo la creazione della finestra.
pub fn initStartup(state: *GuiAppState, test_auto_apply: bool) void {
    const disabled = envCheckDisabled();
    const elig = updater_apply.detectEligibility(state.gpa);
    var inst_lock = updater_apply.InstanceLock.acquireShared(state.gpa, elig.install_root);
    const alone = inst_lock.checkSingleInstance(false);

    var auto_en = true;
    if (updater.defaultStatePath(state.gpa)) |sp| {
        defer state.gpa.free(sp);
        auto_en = updater.loadStateFromPath(state.gpa, sp).enabled;
    }

    state.update_rt.elig = elig;
    state.update_rt.inst_lock = inst_lock;
    state.update_rt.test_auto_apply = if (comptime build_options.update_test_hooks) test_auto_apply else false;

    state.shared.mutex.lockUncancelable(state.io);
    state.shared.update.env_disabled = disabled;
    state.shared.update.auto_enabled = auto_en;
    state.shared.update.can_self_update = elig.can_self_update;
    state.shared.mutex.unlock(state.io);

    // Pulizia asincrona di residui di aggiornamenti precedenti (staging/backup/tmp).
    // Solo se è l'unica finestra: vedi `cleanupLeftovers`. Il percorso è una copia
    // del thread, che può finire dopo `deinit`.
    if (alone) {
        const root: ?[]u8 = if (elig.install_root) |r| (state.gpa.dupe(u8, r) catch null) else null;
        if (std.Thread.spawn(.{}, cleanupWorker, .{ state.io, state.gpa, root })) |t| t.detach() else |_| {
            if (root) |r| state.gpa.free(r);
        }
    }

    if (disabled or !auto_en) return;
    if (std.Thread.spawn(.{}, startupCheckWorker, .{state})) |t| t.detach() else |_| {}
}

pub fn deinit(state: *GuiAppState) void {
    state.update_rt.stop.store(true, .release);
    state.update_rt.cancel.store(true, .release);
    state.update_rt.inst_lock.release();
    state.update_rt.elig.deinit(state.gpa);
}

fn cleanupWorker(io: std.Io, gpa: std.mem.Allocator, install_root: ?[]u8) void {
    defer if (install_root) |r| gpa.free(r);
    updater_apply.cleanupLeftovers(io, gpa, install_root);
}

fn startupDelayMs() u32 {
    if (comptime build_options.update_test_hooks) {
        if (getenv("ZUER_TEST_UPDATE_DELAY_MS")) |v| {
            if (std.fmt.parseInt(u32, std.mem.span(v), 10)) |ms| return ms else |_| {}
        }
    }
    return 10_000;
}

fn startupCheckWorker(state: *GuiAppState) void {
    const delay_ms = startupDelayMs();
    var slept: u32 = 0;
    while (slept < delay_ms) {
        if (state.update_rt.stop.load(.acquire)) return;
        const step = @min(@as(u32, 100), delay_ms - slept);
        state.io.sleep(.fromMilliseconds(step), .awake) catch {};
        slept += step;
    }
    if (state.update_rt.stop.load(.acquire)) return;
    runCheckWorker(state, false);
}

fn runCheckWorker(state: *GuiAppState, force: bool) void {
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const u = &state.shared.update;
        if (u.env_disabled or !u.auto_enabled or u.check_in_flight) return;
        u.check_in_flight = true;
        if (u.phase == .idle) u.phase = .checking;
    }

    const res = updater_net.runCheckOnce(state.io, state.gpa, force, &state.update_rt.stop);
    var auto_apply = false;

    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const u = &state.shared.update;
        u.check_in_flight = false;
        switch (res) {
            .available => |info| {
                u.info = info;
                u.phase = .available;
                // Mostra brevemente etichetta + pillola, che poi svaniscono insieme.
                state.shared.ui_idle_s = 0;
                state.shared.file_changed = true;
                if (comptime build_options.update_test_hooks) {
                    std.debug.print("[update-test] available version={s} self={d}\n", .{ info.version(), @intFromBool(u.can_self_update) });
                    if (state.update_rt.test_auto_apply) auto_apply = true;
                }
            },
            .up_to_date, .skipped_check, .network_error, .curl_missing => {
                if (u.phase == .checking) u.phase = .idle;
                if (comptime build_options.update_test_hooks) {
                    std.debug.print("[update-test] check={s}\n", .{@tagName(res)});
                }
            },
        }
    }
    state.render_wake.notify();

    if (comptime build_options.update_test_hooks) {
        if (auto_apply) startApply(state);
    }
}

/// Attiva o disattiva il controllo automatico dal popup di aiuto e salva su disco.
pub fn toggleAutoCheck(state: *GuiAppState) void {
    var next_en = false;
    var trigger_check = false;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const u = &state.shared.update;
        if (u.env_disabled) return;
        u.auto_enabled = !u.auto_enabled;
        next_en = u.auto_enabled;
        if (!next_en and !u.card_open) {
            u.pill_hover = false;
            u.home_hover = false;
        }
        if (next_en and u.info == null and !u.check_in_flight) {
            trigger_check = true;
        }
        state.shared.file_changed = true;
    }

    if (updater.defaultStatePath(state.gpa)) |sp| {
        defer state.gpa.free(sp);
        var st = updater.loadStateFromPath(state.gpa, sp);
        st.enabled = next_en;
        _ = updater.saveStateToPath(state.gpa, sp, st);
    }

    if (trigger_check) {
        if (std.Thread.spawn(.{}, runCheckWorker, .{ state, false })) |t| t.detach() else |_| {}
    }
    state.render_wake.notify();
}

pub fn openCard(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const sh = &state.shared;
    if (sh.update.info == null) return;
    sh.help = false;
    sh.info = false;
    sh.update.card_open = true;
    sh.update.hover_btn = -1;
    sh.file_changed = true;
    state.render_wake.notify();
}

pub fn handleEsc(state: *GuiAppState) bool {
    var do_cancel = false;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const u = &state.shared.update;
        if (!u.card_open) return false;
        if (!u.canCloseCard()) return true; // non interrompe durante swap/riavvio
        if (u.phase == .downloading) do_cancel = true;
        u.card_open = false;
        u.hover_btn = -1;
        state.shared.file_changed = true;
    }
    if (do_cancel) state.update_rt.cancel.store(true, .release);
    state.render_wake.notify();
    return true;
}

fn skipVersion(state: *GuiAppState) void {
    var ver_buf: [64]u8 = undefined;
    var ver_len: usize = 0;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const u = &state.shared.update;
        if (u.info) |info| {
            const v = info.version();
            @memcpy(ver_buf[0..v.len], v);
            ver_len = v.len;
        }
        u.card_open = false;
        u.info = null;
        u.phase = .idle;
        u.pill_hover = false;
        u.home_hover = false;
        u.hover_btn = -1;
        state.shared.file_changed = true;
    }
    if (ver_len > 0) {
        if (updater.defaultStatePath(state.gpa)) |sp| {
            defer state.gpa.free(sp);
            var st = updater.loadStateFromPath(state.gpa, sp);
            st.setSkippedVersion(ver_buf[0..ver_len]);
            _ = updater.saveStateToPath(state.gpa, sp, st);
        }
    }
    state.render_wake.notify();
}

fn openReleasePage(state: *GuiAppState) void {
    var url_buf: [256]u8 = undefined;
    var url_len: usize = 0;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        var tmp: [256]u8 = undefined;
        const s = if (state.shared.update.info) |info|
            (info.releasePageUrl(&tmp) catch updater.prod_releases_latest_url)
        else
            updater.prod_releases_latest_url;
        @memcpy(url_buf[0..s.len], s);
        url_len = s.len;
    }
    const dup = state.gpa.dupe(u8, url_buf[0..url_len]) catch return;
    const Ctx = struct {
        gpa: std.mem.Allocator,
        url: []u8,
        fn run(c: @This()) void {
            defer c.gpa.free(c.url);
            _ = crash_report.openBrowser(c.gpa, c.url);
        }
    };
    if (std.Thread.spawn(.{}, Ctx.run, .{Ctx{ .gpa = state.gpa, .url = dup }})) |t| t.detach() else |_| state.gpa.free(dup);
}

pub fn startApply(state: *GuiAppState) void {
    var info_copy: updater.UpdateInfo = undefined;
    var reopen_copy: ?[]u8 = null;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const sh = &state.shared;
        const u = &sh.update;
        const info = u.info orelse return;
        if (u.phase == .downloading or u.phase == .verifying or u.phase == .applying or u.phase == .restarting) return;
        if (!u.can_self_update) {
            // Installazione non auto-aggiornabile: apre la pagina della release.
            sh.mutex.unlock(state.io);
            openReleasePage(state);
            sh.mutex.lockUncancelable(state.io);
            return;
        }
        info_copy = info;
        if (sh.source == .file and sh.current_file_path.len > 0) {
            reopen_copy = state.gpa.dupe(u8, sh.current_file_path) catch null;
        }
        u.phase = .downloading;
        u.err_len = 0;
        u.hover_btn = -1;
        sh.file_changed = true;
    }
    state.update_rt.cancel.store(false, .release);
    state.update_rt.progress_bytes.store(0, .release);
    state.render_wake.notify();

    const Job = struct {
        state: *GuiAppState,
        info: updater.UpdateInfo,
        reopen: ?[]u8,

        fn onStage(raw: *anyopaque, stage: updater_apply.ApplyStage) void {
            const st: *GuiAppState = @ptrCast(@alignCast(raw));
            st.shared.mutex.lockUncancelable(st.io);
            st.shared.update.phase = switch (stage) {
                .verifying => .verifying,
                .applying => .applying,
            };
            st.shared.file_changed = true;
            st.shared.mutex.unlock(st.io);
            st.render_wake.notify();
        }

        fn run(j: @This()) void {
            defer if (j.reopen) |p| j.state.gpa.free(p);
            const res = updater_apply.downloadAndApply(
                j.state.gpa,
                &j.info,
                &j.state.update_rt.elig,
                &j.state.update_rt.inst_lock,
                j.reopen,
                &j.state.update_rt.cancel,
                &j.state.update_rt.progress_bytes,
                j.state,
                onStage,
            );

            var close_win = false;
            {
                j.state.shared.mutex.lockUncancelable(j.state.io);
                defer j.state.shared.mutex.unlock(j.state.io);
                const u = &j.state.shared.update;
                switch (res) {
                    .restarting => {
                        u.phase = .restarting;
                        close_win = true;
                        if (comptime build_options.update_test_hooks) {
                            std.debug.print("[update-test] result=restarting\n", .{});
                        }
                    },
                    .blocked_instances => {
                        u.phase = .blocked_instances;
                        u.setErr(i18n.tr().upd_close_others);
                        if (comptime build_options.update_test_hooks) {
                            std.debug.print("[update-test] result=blocked_instances\n", .{});
                        }
                    },
                    .canceled => {
                        u.phase = .available;
                        u.err_len = 0;
                        if (comptime build_options.update_test_hooks) {
                            std.debug.print("[update-test] result=canceled\n", .{});
                        }
                    },
                    .failed => |f| {
                        u.phase = .failed;
                        u.setErr(f.slice());
                        if (comptime build_options.update_test_hooks) {
                            std.debug.print("[update-test] result=failed msg={s}\n", .{f.slice()});
                        }
                    },
                }
                u.hover_btn = -1;
                j.state.shared.file_changed = true;
            }
            j.state.render_wake.notify();
            if (close_win) {
                if (j.state.win) |w| w.requestClose();
            }
        }
    };

    if (std.Thread.spawn(.{}, Job.run, .{Job{ .state = state, .info = info_copy, .reopen = reopen_copy }})) |t| {
        t.detach();
    } else |_| {
        if (reopen_copy) |p| state.gpa.free(p);
        state.shared.mutex.lockUncancelable(state.io);
        state.shared.update.phase = .failed;
        state.shared.update.setErr(i18n.tr().upd_start_failed);
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
        state.render_wake.notify();
    }
}

// ── Input mouse per scheda aggiornamento e toggle nel popup di aiuto ────────

fn rectHit(rc: [4]i32, x: f32, y: f32) bool {
    return rc[2] > 0 and rc[3] > 0 and
        x >= @as(f32, @floatFromInt(rc[0])) and x < @as(f32, @floatFromInt(rc[0] + rc[2])) and
        y >= @as(f32, @floatFromInt(rc[1])) and y < @as(f32, @floatFromInt(rc[1] + rc[3]));
}

/// Gestisce mouse per la scheda aggiornamento (se aperta) e per il toggle
/// cliccabile nel popup di aiuto (`help`). Ritorna true se consumato.
pub fn handleMouse(state: *GuiAppState, event: zrame.MouseEvent) bool {
    var action: BtnId = .none;
    var do_toggle_help = false;
    var consumed = false;

    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const sh = &state.shared;
        const u = &sh.update;

        // 1. Scheda aggiornamento aperta: modale finché non viene chiusa.
        if (u.card_open) {
            switch (event.kind) {
                .motion => {
                    state.last_x = event.x;
                    state.last_y = event.y;
                    var hov: i8 = -1;
                    for (0..u.n_btns) |i| {
                        if (rectHit(u.btns[i].rect, event.x, event.y)) {
                            hov = @intCast(i);
                            break;
                        }
                    }
                    if (hov != u.hover_btn) {
                        u.hover_btn = hov;
                        sh.file_changed = true;
                    }
                    consumed = true;
                },
                .press => {
                    consumed = true;
                    if (event.button == 0x110) {
                        const mx = state.last_x;
                        const my = state.last_y;
                        for (0..u.n_btns) |i| {
                            if (rectHit(u.btns[i].rect, mx, my)) {
                                action = u.btns[i].id;
                                break;
                            }
                        }
                        if (action == .none and !rectHit(u.card_rect, mx, my) and u.canCloseCard()) {
                            if (u.phase == .downloading) state.update_rt.cancel.store(true, .release);
                            u.card_open = false;
                            u.hover_btn = -1;
                            sh.file_changed = true;
                        }
                    }
                },
                .release => consumed = true,
                .leave => {
                    if (u.hover_btn != -1) {
                        u.hover_btn = -1;
                        sh.file_changed = true;
                    }
                },
                .scroll => consumed = true,
            }
        } else if (sh.help) {
            // 2. Popup di aiuto aperto: toggle cliccabile «Controllo aggiornamenti: sì/no».
            switch (event.kind) {
                .motion => {
                    state.last_x = event.x;
                    state.last_y = event.y;
                    const hov = !u.env_disabled and help_toggle_rect.hit(event.x, event.y);
                    if (hov != u.help_toggle_hover) {
                        u.help_toggle_hover = hov;
                        sh.file_changed = true;
                    }
                    consumed = hov;
                },
                .press => {
                    if (event.button == 0x110 and !u.env_disabled and help_toggle_rect.hit(state.last_x, state.last_y)) {
                        do_toggle_help = true;
                        consumed = true;
                    }
                },
                .leave => {
                    if (u.help_toggle_hover) {
                        u.help_toggle_hover = false;
                        sh.file_changed = true;
                    }
                },
                else => {},
            }
        }
    }

    if (do_toggle_help) {
        toggleAutoCheck(state);
        return true;
    }
    switch (action) {
        .none => {},
        .primary_update, .retry_apply => startApply(state),
        .open_page, .release_notes => openReleasePage(state),
        .skip_version => skipVersion(state),
        .cancel_download => state.update_rt.cancel.store(true, .release),
    }
    return consumed;
}

// ── Disegno scheda aggiornamento ────────────────────────────────────────────

/// Disegna la scheda aggiornamento al centro del frame `W × H`. Sotto `shared.mutex`.
pub fn drawCard(state: *GuiAppState, buf: []u8, W: u32, H: u32, raster: *glyph.Raster, th: *const ui_theme.Theme) void {
    const u = &state.shared.update;
    u.n_btns = 0;
    u.card_rect = .{ 0, 0, 0, 0 };
    if (!u.card_open or W < 240 or H < 180) return;
    const adv = raster.advance;
    if (adv <= 0) return;
    const line_h = raster.ascent - raster.descent + 4;
    const pad: i32 = 18;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);

    // Calcola prima i pulsanti così la larghezza della scheda li contiene sempre tutti.
    const BtnDef = struct { id: BtnId, label: []const u8, primary: bool };
    var defs: [3]BtnDef = undefined;
    var n_defs: usize = 0;
    switch (u.phase) {
        .available => {
            if (u.can_self_update) {
                defs[n_defs] = .{ .id = .primary_update, .label = i18n.tr().upd_btn_update, .primary = true };
                n_defs += 1;
            } else {
                defs[n_defs] = .{ .id = .open_page, .label = i18n.tr().upd_btn_page, .primary = true };
                n_defs += 1;
            }
            defs[n_defs] = .{ .id = .release_notes, .label = i18n.tr().upd_btn_notes, .primary = false };
            n_defs += 1;
            defs[n_defs] = .{ .id = .skip_version, .label = i18n.tr().upd_btn_skip, .primary = false };
            n_defs += 1;
        },
        .downloading => {
            defs[n_defs] = .{ .id = .cancel_download, .label = i18n.tr().upd_btn_cancel, .primary = false };
            n_defs += 1;
        },
        .blocked_instances => {
            defs[n_defs] = .{ .id = .retry_apply, .label = i18n.tr().upd_btn_retry, .primary = true };
            n_defs += 1;
            defs[n_defs] = .{ .id = .open_page, .label = i18n.tr().upd_btn_page, .primary = false };
            n_defs += 1;
        },
        .failed => {
            defs[n_defs] = .{ .id = .open_page, .label = i18n.tr().upd_btn_page, .primary = true };
            n_defs += 1;
            if (u.can_self_update) {
                defs[n_defs] = .{ .id = .retry_apply, .label = i18n.tr().upd_btn_retry, .primary = false };
                n_defs += 1;
            }
        },
        else => {},
    }

    var btns_total_w: i32 = 0;
    for (0..n_defs) |i| {
        const cp_count: i32 = @intCast(std.unicode.utf8CountCodepoints(defs[i].label) catch defs[i].label.len);
        if (i > 0) btns_total_w += 10;
        btns_total_w += cp_count * adv + 20;
    }

    const pw: i32 = @min(wi - 32, @max(@max(btns_total_w, 54 * adv) + 2 * pad, 420));
    const btn_h: i32 = line_h + 10;
    const extra_h: i32 = switch (u.phase) {
        .downloading => line_h + 22,
        .blocked_instances, .failed => line_h * 2 + 6,
        .verifying, .applying, .restarting => line_h + 8,
        else => 6,
    };
    const ph: i32 = @min(hi - 32, pad * 2 + line_h * 5 + extra_h + btn_h + 26);
    const px: i32 = @divTrunc(wi - pw, 2);
    const py: i32 = @divTrunc(hi - ph, 2);
    u.card_rect = .{ px, py, pw, ph };

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    canvas.fillRoundedRect(@floatFromInt(px - 1), @floatFromInt(py - 1), @floatFromInt(pw + 2), @floatFromInt(ph + 2), 15.0, th.panel_border);
    canvas.fillRoundedRect(@floatFromInt(px), @floatFromInt(py), @floatFromInt(pw), @floatFromInt(ph), 14.0, th.panel_bg);

    const x = px + pad;
    const inner_w = pw - 2 * pad;
    var y = py + pad;

    const title = switch (u.phase) {
        .downloading, .verifying, .applying, .restarting => i18n.tr().upd_title,
        .blocked_instances => i18n.tr().upd_title_waiting,
        .failed => i18n.tr().upd_title_failed,
        else => i18n.tr().upd_title_available,
    };
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, title, th.fg, inner_w);
    y += line_h + @divTrunc(line_h, 2);

    const label_w = 18 * adv;
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_current_version, th.accent_rgb, label_w - adv);
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x + label_w, y + raster.ascent, build_options.version, th.value_fg, inner_w - label_w);
    y += line_h;

    const new_ver = if (u.info) |info| info.version() else "-";
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_new_version, th.accent_rgb, label_w - adv);
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x + label_w, y + raster.ascent, new_ver, th.value_fg, inner_w - label_w);
    y += line_h + 8;

    // Stato / barra di avanzamento / errore.
    switch (u.phase) {
        .downloading => {
            const total: u64 = if (u.info) |info| info.size else 0;
            const done: u64 = state.update_rt.progress_bytes.load(.acquire);
            var sb1: [32]u8 = undefined;
            var sb2: [32]u8 = undefined;
            var line_buf: [96]u8 = undefined;
            const pct: u32 = if (total > 0) @intCast(@min(@as(u64, 100), (done * 100) / total)) else 0;
            const txt = i18n.bufPrint(&line_buf, .upd_downloading, .{
                .done = info_fmt.humanSize(&sb1, done),
                .total = info_fmt.humanSize(&sb2, total),
                .pct = pct,
            }) catch i18n.tr().upd_downloading_short;
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, txt, th.dim, inner_w);
            y += line_h + 4;
            const bar_h: i32 = 6;
            canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(inner_w), @floatFromInt(bar_h), 3.0, th.surface_hi);
            const fill_w: i32 = if (total > 0) @intCast(@min(@as(u64, @intCast(inner_w)), (@as(u64, @intCast(inner_w)) * done) / total)) else 0;
            if (fill_w > 0) {
                canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(fill_w), @floatFromInt(bar_h), 3.0, th.accent);
            }
            y += bar_h + 12;
        },
        .verifying => {
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_verifying, th.dim, inner_w);
            y += line_h + 8;
        },
        .applying => {
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_installing, th.dim, inner_w);
            y += line_h + 8;
        },
        .restarting => {
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_restarting, th.dim, inner_w);
            y += line_h + 8;
        },
        .blocked_instances => {
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, i18n.tr().upd_close_others, th.warn, inner_w);
            y += line_h + 10;
        },
        .failed => {
            const msg = if (u.err_len > 0) u.errMsg() else i18n.tr().upd_failed_generic;
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, msg, th.warn, inner_w);
            y += line_h + 10;
        },
        else => {
            y += 6;
        },
    }

    const btn_y = py + ph - pad - line_h - btn_h - 10;
    var bx = x;
    for (0..n_defs) |i| {
        const d = defs[i];
        const cp_count: i32 = @intCast(std.unicode.utf8CountCodepoints(d.label) catch d.label.len);
        const bw: i32 = @min(inner_w, cp_count * adv + 20);
        if (bx + bw > x + inner_w) break;
        const hov = u.hover_btn == @as(i8, @intCast(i));
        u.btns[i] = .{ .id = d.id, .rect = .{ bx, btn_y, bw, btn_h } };
        u.n_btns = @intCast(i + 1);
        const bg = if (d.primary)
            (if (hov) th.accent else zicro.theme.alpha(th.accent, 0.85))
        else
            (if (hov) th.surface_hi else th.surface);
        const border = if (d.primary or hov) th.accent else th.divider;
        const fg = if (d.primary) th.on_accent else th.fg;
        canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(btn_y), @floatFromInt(bw), @floatFromInt(btn_h), 7.0, bg);
        canvas.strokeRoundedRect(@floatFromInt(bx), @floatFromInt(btn_y), @floatFromInt(bw), @floatFromInt(btn_h), 7.0, 1.0, border);
        _ = overlay_ui.drawMonoText(buf, W, H, raster, bx + 10, btn_y + @divTrunc(btn_h - (raster.ascent - raster.descent), 2) + raster.ascent, d.label, fg, bw - 16);
        bx += bw + 10;
    }

    const hint_y = py + ph - pad - line_h + 2;
    const hint = if (u.canCloseCard()) i18n.tr().upd_hint_close else i18n.tr().upd_hint_wait;
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x, hint_y + raster.ascent, hint, th.faint, inner_w);
}
