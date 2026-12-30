//! Schermata iniziale di zuer-gui (#88): mostrata all'avvio senza argomenti
//! (sia con sia senza player video) e quando si chiudono esploratore o YouTube
//! senza alcun file aperto sotto.
//!
//! Disegnata con gli elementi di `overlay_ui`, `card_grid` e `ui_theme`:
//! intestazione, tre azioni con il loro tasto (`Esplora file e`, `Cerca su
//! YouTube y` se compilato con il video, `Guida h`), invito al trascinamento ed
//! elenco dei file/cartelle recenti (fino a 12). Il controllo «esiste ancora?»
//! gira in background fuori da `shared.mutex` e fuori dal thread finestra; una
//! voce irraggiungibile viene nascosta in RAM senza toccare il file `recenti`.

const std = @import("std");
const builtin = @import("builtin");
const recent = @import("recent.zig");
const Kind = @import("file_kind.zig").KindFor(@import("formats.zig"));
const ui = @import("overlay_ui.zig");
const ui_theme = @import("ui_theme.zig");
const card_grid = @import("card_grid.zig");
const scheduler = @import("scheduler.zig");
const nav = @import("nav.zig");
const file_explorer = @import("file_explorer.zig");
const yt_search = @import("yt_search.zig");
const decoder_mod = @import("decoder.zig");
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const zrame = @import("zrame");
const zicro = @import("zicro");
const paint = zicro.paint;
const build_options = @import("build_options");
const has_video = build_options.video;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const KEY_ESC: u32 = 1;
const KEY_E: u32 = 18;
const KEY_Y: u32 = 21;
const KEY_ENTER: u32 = 28;
const KEY_H: u32 = 35;
const KEY_KPENTER: u32 = 96;
const KEY_UP: u32 = 103;
const KEY_PGUP: u32 = 104;
const KEY_LEFT: u32 = 105;
const KEY_RIGHT: u32 = 106;
const KEY_DOWN: u32 = 108;
const KEY_PGDOWN: u32 = 109;
const KEY_DELETE: u32 = 111;

pub const ActionId = enum { explore, youtube, help };

pub const ActionDef = struct {
    id: ActionId,
    label: []const u8,
    key: []const u8,
};

const actions_with_video = [_]ActionDef{
    .{ .id = .explore, .label = "Esplora file", .key = "e" },
    .{ .id = .youtube, .label = "Cerca su YouTube", .key = "y" },
    .{ .id = .help, .label = "Guida", .key = "h" },
};

const actions_no_video = [_]ActionDef{
    .{ .id = .explore, .label = "Esplora file", .key = "e" },
    .{ .id = .help, .label = "Guida", .key = "h" },
};

pub fn actionDefs(comptime with_video: bool) []const ActionDef {
    return if (with_video) &actions_with_video else &actions_no_video;
}

/// Stato della schermata iniziale dentro `GuiAppState.Shared` (protetto da
/// `shared.mutex`, tranne `active` atomico per il controllo rapido negli input).
pub const State = struct {
    active: std.atomic.Value(bool) = .init(false),
    gen: u32 = 0,
    checking: bool = false,
    items: []recent.Entry = &.{},
    sel: i32 = -1,
    hover_action: i8 = -1,
    hover_remove: i32 = -1,
    follow_sel: bool = false,
    grid_cols: i32 = card_grid.min_cols,
    last_grid_w: u32 = 0,
    last_grid_cols: i32 = 0,
    scroll: card_grid.GridScroll = .{},
    err: ?[]u8 = null,
    /// Centro della prima card recente visibile (per `[state]` di gui-check).
    first_card_center: [2]i32 = .{ -1, -1 },

    pub fn isActive(self: *const State) bool {
        return self.active.load(.acquire);
    }

    pub fn setActive(self: *State, v: bool) void {
        self.active.store(v, .release);
    }

    pub fn bumpGeneration(self: *State) u32 {
        self.gen +%= 1;
        return self.gen;
    }
};

/// Libera tutto lo stato posseduto (chiamata al deinit della GUI).
pub fn deinit(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const h = &state.shared.home;
    _ = h.bumpGeneration();
    h.setActive(false);
    recent.freeEntries(state.gpa, h.items);
    h.items = &.{};
    if (h.err) |e| state.gpa.free(e);
    h.err = null;
}

fn setErrLocked(state: *GuiAppState, msg: []const u8) void {
    const h = &state.shared.home;
    if (h.err) |e| state.gpa.free(e);
    h.err = state.gpa.dupe(u8, msg) catch null;
}

/// Chiude la schermata iniziale (sotto `shared.mutex`).
pub fn closeLocked(state: *GuiAppState) void {
    const h = &state.shared.home;
    if (!h.isActive()) return;
    h.setActive(false);
    _ = h.bumpGeneration();
    h.checking = false;
    h.hover_action = -1;
    h.hover_remove = -1;
    h.first_card_center = .{ -1, -1 };
    _ = h.scroll.onRelease();
    if (h.err) |e| {
        state.gpa.free(e);
        h.err = null;
    }
    state.shared.file_changed = true;
}

/// Attiva la schermata iniziale sotto `shared.mutex` e ritorna la generazione
/// da passare a `submitRefresh` DOPO aver rilasciato il lock.
pub fn openLocked(state: *GuiAppState) u32 {
    const h = &state.shared.home;
    const gen = h.bumpGeneration();
    h.setActive(true);
    h.checking = true;
    h.hover_action = -1;
    h.hover_remove = -1;
    h.last_grid_w = 0;
    h.last_grid_cols = 0;
    h.scroll.reset();
    if (h.err) |e| {
        state.gpa.free(e);
        h.err = null;
    }
    state.shared.file_changed = true;
    return gen;
}

/// Apre la schermata iniziale e avvia il controllo asincrono dei recenti.
pub fn open(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    const gen = openLocked(state);
    state.shared.mutex.unlock(state.io);
    submitRefresh(state, gen);
}

// ── Controllo asincrono esistenza recenti & scritture fuori thread finestra ──

const RefreshJob = struct {
    task: scheduler.Task = .{ .run_fn = run, .on_done = done, .priority = .interactive },
    state: *GuiAppState,
    gen: u32,

    fn run(t: *scheduler.Task) void {
        const j: *RefreshJob = @fieldParentPtr("task", t);
        runRefresh(j.state, j.gen);
    }

    fn done(t: *scheduler.Task) void {
        const j: *RefreshJob = @fieldParentPtr("task", t);
        j.state.gpa.destroy(j);
    }
};

fn genStillCurrent(state: *GuiAppState, gen: u32) bool {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    return state.shared.home.isActive() and state.shared.home.gen == gen;
}

fn pathExists(io: std.Io, path: []const u8, expect_dir: bool) bool {
    if (path.len == 0) return false;
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| {
        return if (expect_dir) st.kind == .directory else st.kind == .file;
    } else |_| {}
    if (expect_dir) {
        if (std.Io.Dir.cwd().openDir(io, path, .{})) |d0| {
            var d = d0;
            d.close(io);
            return true;
        } else |_| {}
    }
    return false;
}

fn runRefresh(state: *GuiAppState, gen: u32) void {
    const raw = recent.loadDefault(state.io, state.gpa);
    defer recent.freeEntries(state.gpa, raw);

    var shown: std.ArrayList(recent.Entry) = .empty;
    defer shown.deinit(state.gpa); // le voci sono di `raw`

    for (raw) |e| {
        if (!genStillCurrent(state, gen)) return;
        // Un percorso mancante o su disco non montato si nasconde in RAM, ma
        // NON si rimuove dal file `recenti`.
        if (!pathExists(state.io, e.path, e.is_dir)) continue;
        shown.append(state.gpa, e) catch break;
        // Via via che si trovano: un disco di rete che non risponde ferma il
        // controllo (non l'interfaccia), e non deve nascondere le altre voci.
        if (!publish(state, gen, shown.items, false)) return;
    }
    _ = publish(state, gen, shown.items, true);
}

/// Installa una copia di `found` fra i recenti mostrati. Prima della fine
/// (`final`) solo se sono più di quelli già a schermo: riaprendo la schermata non
/// si svuota l'elenco per poi riempirlo. Ritorna false se la richiesta è superata.
fn publish(state: *GuiAppState, gen: u32, found: []const recent.Entry, final: bool) bool {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const h = &state.shared.home;
    if (!h.isActive() or h.gen != gen) return false;
    if (final) h.checking = false;
    state.shared.file_changed = true;
    if (!final and found.len <= h.items.len) return true;
    const copy = recent.dupeEntries(state.gpa, found) catch return true;
    recent.freeEntries(state.gpa, h.items);
    h.items = copy;
    const n: i32 = @intCast(copy.len);
    if (n == 0) h.sel = -1 else if (h.sel < 0 or h.sel >= n) h.sel = 0;
    return true;
}

/// Avvia fuori lock e fuori dal thread finestra la verifica dei recenti.
pub fn submitRefresh(state: *GuiAppState, gen: u32) void {
    if (scheduler.get()) |s| {
        const j = state.gpa.create(RefreshJob) catch {
            spawnRefreshFallback(state, gen);
            return;
        };
        j.* = .{ .state = state, .gen = gen };
        s.submit(&j.task) catch {
            state.gpa.destroy(j);
            spawnRefreshFallback(state, gen);
        };
        return;
    }
    spawnRefreshFallback(state, gen);
}

fn spawnRefreshFallback(state: *GuiAppState, gen: u32) void {
    const t = std.Thread.spawn(.{}, runRefresh, .{ state, gen }) catch {
        state.shared.mutex.lockUncancelable(state.io);
        if (state.shared.home.gen == gen) {
            state.shared.home.checking = false;
            state.shared.file_changed = true;
        }
        state.shared.mutex.unlock(state.io);
        return;
    };
    t.detach();
}

const RecordJob = struct {
    task: scheduler.Task = .{ .run_fn = run, .on_done = done, .priority = .background },
    state: *GuiAppState,
    path: []u8,
    is_dir: bool,
    remove: bool,

    fn run(t: *scheduler.Task) void {
        const j: *RecordJob = @fieldParentPtr("task", t);
        if (j.remove) {
            recent.removeDefault(j.state.io, j.state.gpa, j.path);
        } else {
            recent.recordDefault(j.state.io, j.state.gpa, j.path, j.is_dir);
        }
    }

    fn done(t: *scheduler.Task) void {
        const j: *RecordJob = @fieldParentPtr("task", t);
        j.state.gpa.free(j.path);
        j.state.gpa.destroy(j);
    }
};

fn submitPersistJob(state: *GuiAppState, path: []const u8, is_dir: bool, remove: bool) void {
    if (path.len == 0 or recent.isUrl(path)) return;
    const dup = state.gpa.dupe(u8, path) catch return;
    if (scheduler.get()) |s| {
        const j = state.gpa.create(RecordJob) catch {
            state.gpa.free(dup);
            return;
        };
        j.* = .{ .state = state, .path = dup, .is_dir = is_dir, .remove = remove };
        s.submit(&j.task) catch {
            state.gpa.free(dup);
            state.gpa.destroy(j);
        };
        return;
    }
    const runner = struct {
        fn go(st: *GuiAppState, p: []u8, d: bool, rm: bool) void {
            defer st.gpa.free(p);
            if (rm) recent.removeDefault(st.io, st.gpa, p) else recent.recordDefault(st.io, st.gpa, p, d);
        }
    }.go;
    const t = std.Thread.spawn(.{}, runner, .{ state, dup, is_dir, remove }) catch {
        state.gpa.free(dup);
        return;
    };
    t.detach();
}

/// Registra un file o una cartella tra i recenti in background (non blocca mai
/// l'avvio né il thread finestra).
pub fn recordAsync(state: *GuiAppState, path: []const u8, is_dir: bool) void {
    submitPersistJob(state, path, is_dir, false);
}

fn removeAsync(state: *GuiAppState, path: []const u8) void {
    submitPersistJob(state, path, false, true);
}

// ── Azioni della schermata iniziale ──────────────────────────────────────────

fn openRecent(state: *GuiAppState, path: []const u8, is_dir: bool) void {
    if (is_dir) {
        const first = nav.resolveInitialFile(state.io, state.gpa, path) catch {
            state.shared.mutex.lockUncancelable(state.io);
            const gen = openLocked(state);
            setErrLocked(state, "cartella non più disponibile");
            state.shared.mutex.unlock(state.io);
            submitRefresh(state, gen);
            return;
        };
        if (first) |f| {
            defer state.gpa.free(f);
            state.shared.mutex.lockUncancelable(state.io);
            closeLocked(state);
            state.shared.opened_as_dir = true;
            state.shared.mutex.unlock(state.io);
            recordAsync(state, path, true);
            nav.openFileInDir(state, f, .none, true);
            return;
        }
        // Cartella vuota: aprila nell'esploratore interno.
        state.shared.mutex.lockUncancelable(state.io);
        closeLocked(state);
        state.shared.mutex.unlock(state.io);
        recordAsync(state, path, true);
        if (!file_explorer.openDir(state, path)) {
            state.shared.mutex.lockUncancelable(state.io);
            const gen = openLocked(state);
            setErrLocked(state, "cartella non accessibile");
            state.shared.mutex.unlock(state.io);
            submitRefresh(state, gen);
        }
        return;
    }

    if (!pathExists(state.io, path, false)) {
        state.shared.mutex.lockUncancelable(state.io);
        const gen = openLocked(state);
        setErrLocked(state, "file non più disponibile");
        state.shared.mutex.unlock(state.io);
        submitRefresh(state, gen);
        return;
    }
    state.shared.mutex.lockUncancelable(state.io);
    closeLocked(state);
    state.shared.opened_as_dir = false;
    state.shared.mutex.unlock(state.io);
    recordAsync(state, path, false);
    nav.openFileInDir(state, path, .none, true);
}

fn removeAtIndexLocked(state: *GuiAppState, idx: usize) ?[]u8 {
    const h = &state.shared.home;
    if (idx >= h.items.len) return null;
    const removed_path = h.items[idx].path;
    const new_len = h.items.len - 1;
    const next_slice: []recent.Entry = if (new_len == 0)
        &.{}
    else blk: {
        const s = state.gpa.alloc(recent.Entry, new_len) catch return null;
        @memcpy(s[0..idx], h.items[0..idx]);
        @memcpy(s[idx..], h.items[idx + 1 ..]);
        break :blk s;
    };
    state.gpa.free(h.items);
    h.items = next_slice;
    if (new_len == 0) {
        h.sel = -1;
    } else if (h.sel >= @as(i32, @intCast(new_len))) {
        h.sel = @intCast(new_len - 1);
    }
    h.hover_remove = -1;
    state.shared.file_changed = true;
    return removed_path;
}

fn runAction(state: *GuiAppState, id: ActionId) void {
    switch (id) {
        .explore => {
            state.shared.mutex.lockUncancelable(state.io);
            closeLocked(state);
            state.shared.mutex.unlock(state.io);
            file_explorer.openDefault(state);
        },
        .youtube => {
            if (comptime !has_video) return;
            state.shared.mutex.lockUncancelable(state.io);
            closeLocked(state);
            const yt = &state.shared.yt;
            yt.setActive(true);
            yt.prewarm_sel = -2;
            yt_search.populateDemoIfEnabledLocked(state);
            yt_search.ensureQueueLoaded(state);
            _ = yt.scroll.onRelease();
            state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
        },
        .help => {
            state.shared.mutex.lockUncancelable(state.io);
            state.shared.help = !state.shared.help;
            state.shared.info = false;
            state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
        },
    }
}

// ── Tastiera ─────────────────────────────────────────────────────────────────

/// Gestisce la tastiera quando la schermata iniziale è attiva.
/// Ritorna true se il tasto è stato consumato.
/// Lascia passare `h` (popup Guida) e `Ctrl+*` al chiamante.
pub fn handleKey(state: *GuiAppState, win: *zrame.Window, key: u32) bool {
    if (!state.shared.home.isActive()) return false;
    if (state.ctrl_down) return false;
    if (key == KEY_H) return false;

    var open_path: ?[]u8 = null;
    var open_is_dir = false;
    var remove_path: ?[]u8 = null;
    var action_to_run: ?ActionId = null;
    var close_win = false;

    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const h = &state.shared.home;
        if (!h.isActive()) return false;
        const n: i32 = @intCast(h.items.len);
        const cols: i32 = @max(h.grid_cols, card_grid.min_cols);

        switch (key) {
            KEY_ESC => close_win = true,
            KEY_E => action_to_run = .explore,
            KEY_Y => {
                if (comptime has_video) {
                    closeLocked(state);
                    const yt = &state.shared.yt;
                    yt.setActive(true);
                    yt.prewarm_sel = -2;
                    yt_search.populateDemoIfEnabledLocked(state);
                    yt_search.ensureQueueLoaded(state);
                    yt.swallow_text = true;
                    _ = yt.scroll.onRelease();
                    state.shared.file_changed = true;
                }
            },
            KEY_LEFT, KEY_RIGHT, KEY_UP, KEY_DOWN => {
                if (n > 0) {
                    if (h.sel < 0) {
                        h.sel = 0;
                    } else {
                        const step: i32 = switch (key) {
                            KEY_LEFT => -1,
                            KEY_RIGHT => 1,
                            KEY_UP => -cols,
                            else => cols,
                        };
                        h.sel = std.math.clamp(h.sel + step, 0, n - 1);
                    }
                    h.follow_sel = true;
                    state.shared.file_changed = true;
                }
            },
            KEY_PGUP, KEY_PGDOWN => {
                if (n > 0) {
                    const step: i32 = 3 * cols;
                    const base = if (h.sel < 0) 0 else h.sel;
                    h.sel = std.math.clamp(base + (if (key == KEY_PGDOWN) step else -step), 0, n - 1);
                    h.follow_sel = true;
                    state.shared.file_changed = true;
                }
            },
            KEY_ENTER, KEY_KPENTER => {
                if (h.sel >= 0 and h.sel < n) {
                    const e = h.items[@intCast(h.sel)];
                    open_path = state.gpa.dupe(u8, e.path) catch null;
                    open_is_dir = e.is_dir;
                }
            },
            KEY_DELETE => {
                if (h.sel >= 0 and h.sel < n) {
                    remove_path = removeAtIndexLocked(state, @intCast(h.sel));
                }
            },
            else => return false,
        }
    }

    if (close_win) {
        if (win.fullscreen) win.toggleFullscreen() else win.close();
        return true;
    }
    if (action_to_run) |a| {
        runAction(state, a);
        return true;
    }
    if (remove_path) |p| {
        defer state.gpa.free(p);
        removeAsync(state, p);
        return true;
    }
    if (open_path) |p| {
        defer state.gpa.free(p);
        openRecent(state, p, open_is_dir);
        return true;
    }
    return true;
}

// ── Geometria ────────────────────────────────────────────────────────────────

const gap: i32 = 14;
const header_h: i32 = 58;
const btn_h: i32 = 40;
const btn_gap: i32 = 12;
const section_h: i32 = 32;
const status_h: i32 = 24;
const card_h: i32 = 72;
const panel_top: i32 = 20;

pub const Layout = struct {
    xp: i32,
    yp: i32,
    wp: i32,
    side: i32,
    cols: i32,
    n_actions: usize,
    action_rects: [3][4]i32,
    actions_bottom: i32,
    section_y: i32,
    status_y: i32,
    grid_x: i32,
    grid_y: i32,
    card_w: i32,
    total_rows: i32,
    vis_rows: i32,
};

pub fn layoutFor(W: u32, H: u32, scale: f32, n_items: usize, n_actions: usize, has_status: bool) Layout {
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const side = card_grid.sideMarginPx(W, scale);
    const max_wp: i32 = @min(wi - 2 * side, 1120);
    const wp: i32 = @max(max_wp, 240);
    const xp = @divTrunc(wi - wp, 2);

    // Colonne dei recenti: 1 su finestre molto strette, 2..4 su desktop.
    const cols_raw = card_grid.colsForFrame(@intCast(@max(wp + 2 * side, 240)), scale);
    const cols: i32 = if (wp < 460) 1 else std.math.clamp(cols_raw, 2, 4);

    // Pulsanti azione: una riga se c'è spazio (>= 440 px), altrimenti impilati.
    const na: usize = @min(n_actions, 3);
    const actions_y = panel_top + header_h + 14;
    var action_rects: [3][4]i32 = .{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } };
    var actions_bottom: i32 = actions_y;
    if (na > 0) {
        const na_i: i32 = @intCast(na);
        const stacked = wp < na_i * 150 + (na_i - 1) * btn_gap;
        if (stacked) {
            for (0..na) |i| {
                const y = actions_y + @as(i32, @intCast(i)) * (btn_h + 8);
                action_rects[i] = .{ xp, y, wp, btn_h };
            }
            actions_bottom = actions_y + na_i * btn_h + (na_i - 1) * 8;
        } else {
            const bw = @divTrunc(wp - btn_gap * (na_i - 1), na_i);
            for (0..na) |i| {
                const x = xp + @as(i32, @intCast(i)) * (bw + btn_gap);
                const w = if (i + 1 == na) (xp + wp - x) else bw;
                action_rects[i] = .{ x, actions_y, w, btn_h };
            }
            actions_bottom = actions_y + btn_h;
        }
    }

    const section_y = actions_bottom + 20;
    const st_h: i32 = if (has_status) status_h else 0;
    const status_y = section_y + section_h;
    const grid_y = status_y + st_h + 6;
    const card_w = @max(120, @divTrunc(wp - gap * (cols - 1), cols));
    const cols_u: usize = @intCast(cols);
    const total_rows: i32 = @intCast((n_items + cols_u - 1) / cols_u);
    const avail = @max(card_h, hi - grid_y - 20);
    var vis = @max(@as(i32, 1), @divTrunc(avail + gap, card_h + gap));
    vis = @min(vis, @max(total_rows, 1));

    return .{
        .xp = xp,
        .yp = panel_top,
        .wp = wp,
        .side = side,
        .cols = cols,
        .n_actions = na,
        .action_rects = action_rects,
        .actions_bottom = actions_bottom,
        .section_y = section_y,
        .status_y = status_y,
        .grid_x = xp,
        .grid_y = grid_y,
        .card_w = card_w,
        .total_rows = total_rows,
        .vis_rows = vis,
    };
}

fn geom(lay: Layout) card_grid.Geom {
    return .{
        .grid_x = lay.grid_x,
        .grid_y = lay.grid_y,
        .right = lay.xp + lay.wp + @divTrunc(lay.side, 2) + 3,
        .card_h = card_h,
        .gap = gap,
        .total_rows = lay.total_rows,
        .vis_rows = lay.vis_rows,
    };
}

fn rectHit(rc: [4]i32, x: f32, y: f32) bool {
    return x >= @as(f32, @floatFromInt(rc[0])) and x < @as(f32, @floatFromInt(rc[0] + rc[2])) and
        y >= @as(f32, @floatFromInt(rc[1])) and y < @as(f32, @floatFromInt(rc[1] + rc[3]));
}

pub fn cardRect(lay: Layout, scroll: f32, i: usize) ?[4]i32 {
    const idx: i32 = @intCast(i);
    const row = @divTrunc(idx, lay.cols);
    const col = @mod(idx, lay.cols);
    const y = geom(lay).rowY(scroll, row) orelse return null;
    return .{ lay.grid_x + col * (lay.card_w + gap), y, lay.card_w, card_h };
}

fn removeBtnRect(rc: [4]i32) [4]i32 {
    const s: i32 = 22;
    return .{ rc[0] + rc[2] - s - 6, rc[1] + 6, s, s };
}

fn cardHit(lay: Layout, scroll: f32, i: usize, x: f32, y: f32) bool {
    const rc = cardRect(lay, scroll, i) orelse return false;
    return geom(lay).inBand(y) and rectHit(rc, x, y);
}

// ── Input mouse ──────────────────────────────────────────────────────────────

pub fn handleWheel(state: *GuiAppState, axis: u32, value: f32) bool {
    if (!state.shared.home.isActive()) return false;
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const h = &state.shared.home;
    if (!h.isActive()) return false;
    if (axis != 0 or value == 0) return true;
    h.scroll.sc.wheel(.vertical, value);
    state.shared.file_changed = true;
    return true;
}

pub fn handleMouse(state: *GuiAppState, win: *zrame.Window, event: zrame.MouseEvent) bool {
    if (!state.shared.home.isActive()) return false;
    var act_run: ?ActionId = null;
    var open_path: ?[]u8 = null;
    var open_is_dir = false;
    var remove_path: ?[]u8 = null;
    var consumed = true;

    const defs = actionDefs(has_video);
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const h = &state.shared.home;
        if (!h.isActive()) return false;
        const cpx = win.contentPx();
        const lay = layoutFor(cpx.w, cpx.h, win.scaleFactor(), h.items.len, defs.len, h.err != null);
        h.grid_cols = lay.cols;

        switch (event.kind) {
            .motion => {
                state.last_x = event.x;
                state.last_y = event.y;
                const m = h.scroll.onMotion(geom(lay), event.x, event.y);
                if (m.redraw) state.shared.file_changed = true;
                var new_ha: i8 = -1;
                var new_hr: i32 = -1;
                if (!m.consumed) {
                    for (0..lay.n_actions) |ai| {
                        if (rectHit(lay.action_rects[ai], event.x, event.y)) {
                            new_ha = @intCast(ai);
                            break;
                        }
                    }
                    if (new_ha < 0) {
                        for (0..h.items.len) |i| {
                            if (cardHit(lay, h.scroll.pos(), i, event.x, event.y)) {
                                if (h.sel != @as(i32, @intCast(i))) {
                                    h.sel = @intCast(i);
                                    state.shared.file_changed = true;
                                }
                                if (cardRect(lay, h.scroll.pos(), i)) |rc| {
                                    if (rectHit(removeBtnRect(rc), event.x, event.y)) {
                                        new_hr = @intCast(i);
                                    }
                                }
                                break;
                            }
                        }
                    }
                }
                if (new_ha != h.hover_action or new_hr != h.hover_remove) {
                    h.hover_action = new_ha;
                    h.hover_remove = new_hr;
                    state.shared.file_changed = true;
                }
            },
            .press, .release => {
                if (event.button == 0x111) {
                    // Tasto destro: sposta la finestra, come altrove.
                    if (event.kind == .press) win.beginMove();
                    return true;
                }
                if (event.button != 0x110) return true;
                if (event.kind != .press) {
                    if (h.scroll.onRelease()) state.shared.file_changed = true;
                } else hit: {
                    const mx = state.last_x;
                    const my = state.last_y;
                    if (h.scroll.onPress(geom(lay), mx, my)) {
                        state.shared.file_changed = true;
                        break :hit;
                    }
                    for (0..lay.n_actions) |ai| {
                        if (rectHit(lay.action_rects[ai], mx, my)) {
                            act_run = defs[ai].id;
                            break :hit;
                        }
                    }
                    for (0..h.items.len) |i| {
                        if (cardHit(lay, h.scroll.pos(), i, mx, my)) {
                            if (cardRect(lay, h.scroll.pos(), i)) |rc| {
                                if (rectHit(removeBtnRect(rc), mx, my)) {
                                    remove_path = removeAtIndexLocked(state, i);
                                    break :hit;
                                }
                            }
                            h.sel = @intCast(i);
                            open_path = state.gpa.dupe(u8, h.items[i].path) catch null;
                            open_is_dir = h.items[i].is_dir;
                            break :hit;
                        }
                    }
                }
            },
            .leave => {
                h.scroll.sc.onLeave();
                h.hover_action = -1;
                h.hover_remove = -1;
                state.shared.file_changed = true;
                consumed = false;
            },
            .scroll => consumed = false,
        }
    }

    if (act_run) |a| {
        runAction(state, a);
    } else if (remove_path) |p| {
        defer state.gpa.free(p);
        removeAsync(state, p);
    } else if (open_path) |p| {
        defer state.gpa.free(p);
        openRecent(state, p, open_is_dir);
    }
    return consumed;
}

// ── Formattazione etichette ──────────────────────────────────────────────────

/// Abbrevia la cartella genitore sostituendo `$HOME` con `~`.
pub fn formatParentDir(buf: []u8, full_path: []const u8, home_dir: ?[]const u8) []const u8 {
    const dir = std.fs.path.dirname(full_path) orelse return "";
    if (home_dir) |hd| {
        if (hd.len > 1 and std.mem.startsWith(u8, dir, hd)) {
            const rest = dir[hd.len..];
            if (rest.len == 0) return std.fmt.bufPrint(buf, "~", .{}) catch "~";
            if (rest[0] == '/' or rest[0] == '\\') {
                return std.fmt.bufPrint(buf, "~{s}", .{rest}) catch dir;
            }
        }
    }
    return dir;
}

fn displayName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) return path;
    const base = std.fs.path.basename(trimmed);
    return if (base.len > 0) base else trimmed;
}

fn extUpper(buf: []u8, name: []const u8) []const u8 {
    const ext = decoder_mod.getExtension(name);
    var n: usize = 0;
    while (n < ext.len and n < buf.len) : (n += 1) buf[n] = std.ascii.toUpper(ext[n]);
    return if (n > 0) buf[0..n] else "FILE";
}

// ── Disegno ──────────────────────────────────────────────────────────────────

/// Disegna la schermata iniziale sul frame `W`×`H`. Con `shared.mutex` acquisito.
pub fn drawOverlay(buf: []u8, W: u32, H: u32, scale: f32, state: *GuiAppState, fonts: ui.Fonts, spin_phase: f32) void {
    if (W < 160 or H < 160) return;
    const h = &state.shared.home;
    const defs = actionDefs(has_video);
    const lay = layoutFor(W, H, scale, h.items.len, defs.len, h.err != null);
    const resized = h.last_grid_w != 0 and (h.last_grid_w != W or h.last_grid_cols != lay.cols);
    h.last_grid_w = W;
    h.last_grid_cols = lay.cols;
    h.grid_cols = lay.cols;

    if ((h.follow_sel or resized) and h.sel >= 0 and h.sel < @as(i32, @intCast(h.items.len))) {
        h.scroll.revealRow(geom(lay), @divTrunc(h.sel, lay.cols));
    }
    h.follow_sel = false;
    if (h.scroll.tick(geom(lay), zicro.widget.nowMs())) state.shared.file_changed = true;

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const th = state.uiTheme();
    const body = fonts.body;
    const small = fonts.small;
    const body_lh = ui.Fonts.lineH(body);
    const small_lh = ui.Fonts.lineH(small);

    ui.fillBackdrop(&canvas, W, H, th);

    // ── Intestazione ──────────────────────────────────────────────────────
    const title_y = lay.yp + 4 + body.ascent;
    _ = ui.text(buf, W, H, body, lay.xp, title_y, "Zuer", th.fg, .{ .style = .bold });
    const sub_y = lay.yp + 4 + body_lh + 6 + small.ascent;
    _ = ui.text(buf, W, H, small, lay.xp, sub_y, "Trascina qui un file o scegli da dove iniziare", th.dim, .{ .max_w = lay.wp });
    canvas.fillRoundedRect(@floatFromInt(lay.xp), @floatFromInt(lay.yp + header_h - 1), @floatFromInt(lay.wp), 1.0, 0, th.divider);

    // ── Azioni rapide (Esplora file, YouTube se compilato, Guida) ─────────
    for (0..lay.n_actions) |ai| {
        const rc = lay.action_rects[ai];
        const def = defs[ai];
        const hov = h.hover_action == @as(i8, @intCast(ai));
        canvas.fillRoundedRect(@floatFromInt(rc[0]), @floatFromInt(rc[1]), @floatFromInt(rc[2]), @floatFromInt(rc[3]), 9.0, if (hov) th.surface_hi else th.surface);
        if (hov) {
            canvas.strokeRoundedRect(@floatFromInt(rc[0]), @floatFromInt(rc[1]), @floatFromInt(rc[2]), @floatFromInt(rc[3]), 9.0, 1.5, th.accent);
        } else {
            canvas.strokeRoundedRect(@floatFromInt(rc[0]), @floatFromInt(rc[1]), @floatFromInt(rc[2]), @floatFromInt(rc[3]), 9.0, 1.0, th.divider);
        }
        // Tasto scorciatoia in pastiglia a destra.
        const kw = @max(ui.measure(small, .bold, def.key) + 12, 24);
        const kh = small_lh + 6;
        const kx = rc[0] + rc[2] - kw - 10;
        const ky = rc[1] + @divTrunc(rc[3] - kh, 2);
        canvas.fillRoundedRect(@floatFromInt(kx), @floatFromInt(ky), @floatFromInt(kw), @floatFromInt(kh), 5.0, if (hov) th.pill_bg_hi else th.surface_hi);
        ui.textCentered(buf, W, H, small, kx + @divTrunc(kw, 2), ky + @divTrunc(kh - small_lh, 2) + small.ascent, def.key, if (hov) th.fg else th.dim, .{ .style = .bold });

        const lbl_x = rc[0] + 14;
        const lbl_max = @max(20, kx - lbl_x - 8);
        const lbl_base = rc[1] + @divTrunc(rc[3] - body_lh, 2) + body.ascent;
        _ = ui.text(buf, W, H, body, lbl_x, lbl_base, def.label, th.fg, .{ .max_w = lbl_max });
    }

    // ── Intestazione sezione Recenti ──────────────────────────────────────
    const sec_base = lay.section_y + @divTrunc(section_h - small_lh, 2) + small.ascent;
    _ = ui.text(buf, W, H, small, lay.xp, sec_base, "Recenti", th.dim, .{ .style = .bold });
    if (h.items.len > 0) {
        const hint = "Invio apre · Canc rimuove";
        const hw = ui.measure(small, .regular, hint);
        if (lay.wp > hw + 110) {
            _ = ui.text(buf, W, H, small, lay.xp + lay.wp - hw, sec_base, hint, th.faint, .{});
        }
    }

    if (h.err) |e| {
        const ebase = lay.status_y + @divTrunc(status_h - small_lh, 2) + small.ascent;
        _ = ui.text(buf, W, H, small, lay.xp, ebase, e, th.warn, .{ .max_w = lay.wp });
    }

    // ── Contenuto Recenti ─────────────────────────────────────────────────
    h.first_card_center = .{ -1, -1 };
    if (h.checking and h.items.len == 0) {
        const cx: f32 = @floatFromInt(lay.xp + @divTrunc(lay.wp, 2));
        const cy: f32 = @floatFromInt(lay.grid_y + 42);
        canvas.drawSpinner(cx, cy, 13.0, 2.2, spin_phase, th.spinner);
        return;
    }

    if (h.items.len == 0) {
        const box_h: i32 = 96;
        const box_y = lay.grid_y + 6;
        canvas.fillRoundedRect(@floatFromInt(lay.xp), @floatFromInt(box_y), @floatFromInt(lay.wp), @floatFromInt(box_h), 12.0, th.surface);
        canvas.strokeRoundedRect(@floatFromInt(lay.xp), @floatFromInt(box_y), @floatFromInt(lay.wp), @floatFromInt(box_h), 12.0, 1.0, th.divider);
        const cx = lay.xp + @divTrunc(lay.wp, 2);
        ui.textCentered(buf, W, H, body, cx, box_y + 30 + body.ascent, "Nessun file recente", th.fg, .{ .style = .bold, .max_w = lay.wp - 32 });
        ui.textCentered(buf, W, H, small, cx, box_y + 30 + body_lh + 10 + small.ascent, "Trascina un file o una cartella in questa finestra per aprirlo", th.dim, .{ .max_w = lay.wp - 32 });
        return;
    }

    const home_env: ?[]const u8 = if (getenv("HOME") orelse getenv("USERPROFILE")) |p| std.mem.span(p) else null;
    const clip_y0 = lay.grid_y - 5;
    const clip_y1 = lay.grid_y + geom(lay).bandH() + 5;
    const clip: ui.ClipY = .{ .y0 = clip_y0, .y1 = clip_y1 };
    const saved_clip = canvas.setClip(0, @intCast(@max(clip_y0, 0)), W, @intCast(@max(clip_y1 - @max(clip_y0, 0), 0)));
    defer canvas.clip = saved_clip;

    const rad: f32 = 10.0;
    for (h.items, 0..) |e, i| {
        const rc = cardRect(lay, h.scroll.pos(), i) orelse continue;
        if (i == 0) {
            h.first_card_center = .{ rc[0] + @divTrunc(rc[2], 2), rc[1] + @divTrunc(rc[3], 2) };
        }
        const selected = @as(i32, @intCast(i)) == h.sel;
        const x = rc[0];
        const y = rc[1];
        const cw = rc[2];
        const ch = rc[3];

        canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(cw), @floatFromInt(ch), rad, if (selected) th.surface_hi else th.surface);
        if (selected) ui.selectionRing(&canvas, x, y, cw, ch, rad, th);

        // Riquadro categoria a sinistra (46×46).
        const tile_s: i32 = 46;
        const tx = x + 13;
        const ty = y + @divTrunc(ch - tile_s, 2);
        const name = displayName(e.path);
        const fkind = Kind.ofEntry(name, e.is_dir);
        const kind_c = fkind.color(th.accent_palette);
        if (e.is_dir) {
            canvas.fillRoundedRect(@floatFromInt(tx), @floatFromInt(ty), @floatFromInt(tile_s), @floatFromInt(tile_s), 8.0, zicro.theme.alpha(th.folder_body, 0.16));
            ui.folderIcon(&canvas, tx, ty, tile_s, tile_s, th);
        } else {
            canvas.fillRoundedRect(@floatFromInt(tx), @floatFromInt(ty), @floatFromInt(tile_s), @floatFromInt(tile_s), 8.0, zicro.theme.alpha(kind_c, 0.18));
            const blab = fkind.badge();
            ui.textCentered(buf, W, H, small, tx + @divTrunc(tile_s, 2), ty + @divTrunc(tile_s - small_lh, 2) + small.ascent, blab, ui_theme.colorToRgb3(kind_c), .{ .style = .bold, .max_w = tile_s - 6, .clip = clip });
        }

        // Pulsante discreto × sulla card selezionata (rimozione col mouse).
        var text_right = x + cw - 12;
        if (selected) {
            const rb = removeBtnRect(rc);
            const hov_rm = h.hover_remove == @as(i32, @intCast(i));
            if (hov_rm) {
                canvas.fillRoundedRect(@floatFromInt(rb[0]), @floatFromInt(rb[1]), @floatFromInt(rb[2]), @floatFromInt(rb[3]), 6.0, th.warn_bg);
            }
            ui.textCentered(buf, W, H, small, rb[0] + @divTrunc(rb[2], 2), rb[1] + @divTrunc(rb[3] - small_lh, 2) + small.ascent, "x", if (hov_rm) th.warn else th.faint, .{ .clip = clip });
            text_right = rb[0] - 4;
        }

        // Nome file (grassetto) + tipo e cartella genitore.
        const nx = tx + tile_s + 12;
        const max_tw = @max(24, text_right - nx);
        const total_th = body_lh + 4 + small_lh;
        const top_y = y + @divTrunc(ch - total_th, 2);
        _ = ui.text(buf, W, H, body, nx, top_y + body.ascent, name, th.fg, .{ .style = .bold, .max_w = max_tw, .clip = clip });

        var pbuf: [512]u8 = undefined;
        const parent = formatParentDir(&pbuf, e.path, home_env);
        var ext_buf: [8]u8 = undefined;
        var meta_buf: [600]u8 = undefined;
        const kind_txt = if (e.is_dir) "Cartella" else extUpper(&ext_buf, name);
        const meta: []const u8 = if (parent.len > 0)
            std.fmt.bufPrint(&meta_buf, "{s} · {s}", .{ kind_txt, parent }) catch kind_txt
        else
            kind_txt;
        _ = ui.text(buf, W, H, small, nx, top_y + body_lh + 4 + small.ascent, meta, th.dim, .{ .max_w = max_tw, .clip = clip });
    }

    canvas.clip = saved_clip;
    h.scroll.sc.draw(&canvas);
}

// ── Test unitari ─────────────────────────────────────────────────────────────

test "actionDefs: senza video l'azione YouTube non compare" {
    const with_v = actionDefs(true);
    try std.testing.expectEqual(@as(usize, 3), with_v.len);
    try std.testing.expectEqual(ActionId.youtube, with_v[1].id);

    const no_v = actionDefs(false);
    try std.testing.expectEqual(@as(usize, 2), no_v.len);
    for (no_v) |a| try std.testing.expect(a.id != .youtube);
}

test "layoutFor: pulsanti azione non si sovrappongono da 360 a 1920 px" {
    const widths = [_]u32{ 360, 420, 700, 1000, 1920 };
    for (widths) |W| {
        const lay = layoutFor(W, 700, 1.0, 12, 3, false);
        try std.testing.expect(lay.cols >= 1 and lay.cols <= 4);
        for (0..lay.n_actions) |i| {
            const a = lay.action_rects[i];
            try std.testing.expect(a[2] > 0 and a[3] > 0);
            for (i + 1..lay.n_actions) |j| {
                const b = lay.action_rects[j];
                const ov_x = a[0] < b[0] + b[2] and b[0] < a[0] + a[2];
                const ov_y = a[1] < b[1] + b[3] and b[1] < a[1] + a[3];
                try std.testing.expect(!(ov_x and ov_y));
            }
        }
        try std.testing.expect(lay.grid_y > lay.actions_bottom);
    }
}

test "formatParentDir: abbrevia la home con tilde" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("~/Documenti", formatParentDir(&buf, "/home/fra/Documenti/note.md", "/home/fra"));
    try std.testing.expectEqualStrings("~", formatParentDir(&buf, "/home/fra/note.md", "/home/fra"));
    try std.testing.expectEqualStrings("/etc", formatParentDir(&buf, "/etc/hosts", "/home/fra"));
}

test "Kind.of: famiglie, maiuscole, cartelle e sigle" {
    try std.testing.expectEqual(Kind.folder, Kind.ofEntry("cartella", true));
    try std.testing.expectEqual(Kind.image, Kind.of("foto.PNG"));
    try std.testing.expectEqual(Kind.text, Kind.of("appunti.md"));
    try std.testing.expectEqual(Kind.text, Kind.of("dati.csv"));
    try std.testing.expectEqual(Kind.audio, Kind.of("brano.mp3"));
    try std.testing.expectEqual(Kind.video, Kind.of("clip.mp4"));
    try std.testing.expectEqual(Kind.mesh, Kind.of("scena.glb"));
    try std.testing.expectEqual(Kind.mesh, Kind.of("cubo.obj"));
    try std.testing.expectEqual(Kind.archive, Kind.of("backup.7z"));
    try std.testing.expectEqual(Kind.doc, Kind.of("relazione.pdf"));
    try std.testing.expectEqual(Kind.doc, Kind.of("lettera.docx"));
    try std.testing.expectEqual(Kind.other, Kind.of("sconosciuto.xyz123"));
    try std.testing.expectEqual(Kind.other, Kind.of(".nascosto"));

    try std.testing.expectEqualStrings("IMG", Kind.image.badge());
    try std.testing.expectEqualStrings("3D", Kind.mesh.badge());
    try std.testing.expectEqualStrings("DOC", Kind.doc.badge());
    try std.testing.expectEqualStrings("DIR", Kind.folder.badge());

    const dk = zicro.theme.dark.accent;
    try std.testing.expectEqual(dk.green, Kind.image.color(dk));
    try std.testing.expectEqual(dk.orange, Kind.mesh.color(dk));
    try std.testing.expectEqual(dk.teal, Kind.doc.color(dk));
}
