//! Esploratore file per zuer-gui (tasto `e`): overlay con griglia di card stile
//! Netflix — miniatura (decodificata in background dai plugin), nome file e
//! badge dimensione; le cartelle mostrano un'icona a cartella. Click sinistro su
//! una cartella la apre nella griglia, click DESTRO ne avvia l'anteprima
//! sfogliabile (primo file + frecce); su un file qualsiasi tasto del mouse apre
//! l'anteprima. Lo stato vive in `GuiAppState.Shared.fx` ed è protetto da
//! `shared.mutex` come l'overlay YouTube, di cui ricalca l'impianto (hover,
//! scrollbar, latest-wins sulla generazione per scansione, ordinamento e miniature).

const std = @import("std");
const builtin = @import("builtin");
const decoder_mod = @import("decoder.zig");
const thumbs = @import("thumbs.zig");
const glyph = @import("glyph.zig");
const ui = @import("overlay_ui.zig");
const ui_theme = @import("ui_theme.zig");
const Kind = @import("file_kind.zig").KindFor(@import("formats.zig"));
const layout = @import("layout.zig");
const nav = @import("nav.zig");
const home_mod = @import("home.zig");
const videomod = @import("video.zig");
const card_grid = @import("card_grid.zig");
const scheduler = @import("scheduler.zig");
const clipboard = @import("clipboard.zig");
const gui_state_mod = @import("gui_state.zig");
const unicode_path = @import("unicode_path.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const zrame = @import("zrame");
const zicro = @import("zicro");
const paint = zicro.paint;
const build_options = @import("build_options");
const has_video = build_options.video;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

// Codici evdev, gli stessi di input.zig (privati lì).
const KEY_ESC: u32 = 1;
const KEY_BACKSPACE: u32 = 14;
const KEY_E: u32 = 18;
const KEY_T: u32 = 20;
const KEY_ENTER: u32 = 28;
const KEY_A: u32 = 30;
const KEY_F: u32 = 33;
const KEY_X: u32 = 45;
const KEY_C: u32 = 46;
const KEY_V: u32 = 47;
const KEY_KPENTER: u32 = 96;
const KEY_HOME: u32 = 102;
const KEY_UP: u32 = 103;
const KEY_PGUP: u32 = 104;
const KEY_LEFT: u32 = 105;
const KEY_RIGHT: u32 = 106;
const KEY_END: u32 = 107;
const KEY_DOWN: u32 = 108;
const KEY_PGDOWN: u32 = 109;
const KEY_DELETE: u32 = 111;

// Il motore delle miniature (voci, claim, cache, job) sta in thumbs.zig.
pub const Entry = thumbs.Entry;
pub const FxState = thumbs.FxState;
const freeEntries = thumbs.freeEntries;
const extEqCi = thumbs.extEqCi;
const max_entries = thumbs.max_entries;

pub const FilterOp = union(enum) {
    insert: []const u8,
    backspace: bool,
    delete: bool,
    left: struct { word: bool = false, extend: bool = false },
    right: struct { word: bool = false, extend: bool = false },
    home: bool,
    end: bool,
    select_all,
    cut,
};

/// La pipeline delle miniature vista dalla GUI: stato e mutex condivisi.
fn thumbHost(state: *GuiAppState) thumbs.Host {
    return .{
        .io = state.io,
        .gpa = state.gpa,
        .mutex = &state.shared.mutex,
        .fx = &state.shared.fx,
        .changed = &state.shared.file_changed,
    };
}

/// Riavvia in modo atomico (fuori da `shared.mutex`) la pipeline di metadati e
/// miniature dell'esploratore quando `drawOverlay` ha visto voci visibili da
/// completare e nessun job attivo.
pub fn kickWorkers(state: *GuiAppState) void {
    thumbs.kick(thumbHost(state));
}

/// Libera tutto lo stato posseduto (a fine processo). Sotto lock e con un
/// cambio di generazione: un job ancora in corso su un worker (lo scheduler si
/// ferma dopo) vede la generazione superata e non tocca più le voci liberate.
pub fn deinit(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const fx = &state.shared.fx;
    _ = fx.bumpGeneration();
    fx.visible.deinit(state.gpa);
    fx.visible = .empty;
    freeEntries(state.gpa, fx.entries);
    fx.entries = &.{};
    state.gpa.free(fx.dir);
    fx.dir = &.{};
    if (fx.err) |e| state.gpa.free(e);
    fx.err = null;
}

/// Installa un messaggio di stato (copiato). Con `shared.mutex` acquisito.
fn setErr(state: *GuiAppState, msg: []const u8) void {
    const fx = &state.shared.fx;
    if (fx.err) |e| state.gpa.free(e);
    fx.err = state.gpa.dupe(u8, msg) catch null;
}

/// Chiude l'overlay TENENDO voci e miniature della cartella corrente: con
/// `thumb_max` a 256 il costo massimo è `max_thumb_files` × 256² × 4 B ≈ 24 MB,
/// e la riapertura sulla stessa cartella le ritrova pronte (`enterDir` le
/// trasferisce per nome, vedi `adoptThumbs`) invece di ridecodificare tutto.
/// La memoria torna al sistema al primo `enterDir` su un'ALTRA cartella (o a
/// `deinit`). Il bump di generazione ferma comunque scan, stat e thumb worker:
/// a overlay chiuso non devono consumare CPU. Se `reopen_home_if_empty` è true
/// e sotto non c'è nessun file aperto, riapre la schermata iniziale (#88) e
/// ritorna la generazione da passare a `home_mod.submitRefresh` fuori dal lock.
/// Con `shared.mutex` acquisito.
fn closeOverlay(state: *GuiAppState, reopen_home_if_empty: bool) ?u32 {
    const fx = &state.shared.fx;
    fx.setActive(false);
    _ = fx.scroll.onRelease();
    _ = fx.bumpGeneration();
    fx.scanning = false;
    fx.sorting = false;
    fx.filter_open = false;
    fx.filter_swallow_text = false;
    fx.filter_query.clear();
    fx.sel = -1;
    fx.scroll.reset();
    fx.top_row = 0;
    fx.last_grid_w = 0;
    fx.last_grid_cols = 0;
    if (fx.err) |e| {
        state.gpa.free(e);
        fx.err = null;
    }
    state.shared.file_changed = true;
    if (reopen_home_if_empty and state.shared.source == .none and !state.shared.loading and !state.shared.yt.isActive()) {
        return home_mod.openLocked(state);
    }
    return null;
}

// ── Scansione asincrona della cartella ───────────────────────────────────────

/// Trasferisce alle voci `new` le miniature già in RAM delle voci `old` con lo
/// stesso nome (riapertura del pannello sulla stessa cartella, o `enterDir`
/// ripetuto). Entrambe le liste sono ordinate con `thumbs.entryLessName`: basta
/// una fusione lineare. Le voci `old` cedute restano con `thumb_rgba` vuoto, così
/// `freeEntries` non libera un buffer ora posseduto da `new`.
/// Ritorna quante miniature sono passate (riparte da lì il budget RAM).
fn adoptThumbs(old: []Entry, new: []Entry) u32 {
    var i: usize = 0;
    var j: usize = 0;
    var moved: u32 = 0;
    while (i < old.len and j < new.len) {
        const o = &old[i];
        const w = &new[j];
        if (thumbs.entryLessName({}, o.*, w.*)) {
            i += 1;
            continue;
        }
        if (thumbs.entryLessName({}, w.*, o.*)) {
            j += 1;
            continue;
        }
        // Stessa posizione d'ordine: `lessNameCi` ignora il case, quindi il
        // nome esatto va confrontato comunque ("ABC" e "abc" convivono).
        if (o.is_dir == w.is_dir and std.mem.eql(u8, o.name, w.name)) {
            w.size = o.size;
            w.mtime_ns = o.mtime_ns;
            // I flag «già provata» passano solo insieme a una miniatura presente.
            // `meta_loaded` resta false così `fillSizes` riverifica se il file
            // è cambiato su disco ed eventualmente invalida la miniatura vecchia.
            if (o.thumb_w != 0) {
                w.thumb_tried = o.thumb_tried;
                w.cache_tried = o.cache_tried;
                w.thumb_rgba = o.thumb_rgba;
                w.thumb_w = o.thumb_w;
                w.thumb_h = o.thumb_h;
                o.thumb_rgba = &.{};
                o.thumb_w = 0;
                moved += 1;
            }
        }
        i += 1;
        j += 1;
    }
    return moved;
}

/// Job di scansione cartella fuori dal thread finestra (#74): una cartella da
/// 20.000 file non blocca mai la GUI e si annulla subito al cambio generazione.
const ScanJob = struct {
    task: scheduler.Task = .{ .run_fn = run, .on_done = done, .priority = .interactive },
    state: *GuiAppState,
    dir_path: []u8,
    initial_target: ?[]u8,
    same_dir: bool,
    gen: u32,

    fn run(t: *scheduler.Task) void {
        const j: *ScanJob = @fieldParentPtr("task", t);
        runScanDir(j.state, j.dir_path, j.initial_target, j.same_dir, j.gen);
    }

    fn done(t: *scheduler.Task) void {
        const j: *ScanJob = @fieldParentPtr("task", t);
        j.state.gpa.free(j.dir_path);
        if (j.initial_target) |p| j.state.gpa.free(p);
        j.state.gpa.destroy(j);
    }
};

fn genStillCurrent(state: *GuiAppState, gen: u32) bool {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    return gen == state.shared.fx.gen;
}

fn freeList(gpa: std.mem.Allocator, list: *std.ArrayList(Entry)) void {
    for (list.items) |e| {
        gpa.free(e.name);
        gpa.free(e.thumb_rgba);
    }
    list.deinit(gpa);
}

fn runScanDir(state: *GuiAppState, dir_path: []const u8, initial_target: ?[]const u8, same_dir: bool, gen: u32) void {
    var list: std.ArrayList(Entry) = .empty;
    var truncated = false;
    {
        var dir = std.Io.Dir.cwd().openDir(state.io, dir_path, .{ .iterate = true }) catch {
            state.shared.mutex.lockUncancelable(state.io);
            if (gen == state.shared.fx.gen) {
                state.shared.fx.scanning = false;
                setErr(state, "cartella inaccessibile");
                state.shared.file_changed = true;
            }
            state.shared.mutex.unlock(state.io);
            return;
        };
        defer dir.close(state.io);
        var it = dir.iterate();
        var seen: usize = 0;
        while (it.next(state.io) catch null) |entry| {
            seen += 1;
            if ((seen & 511) == 0 and !genStillCurrent(state, gen)) {
                freeList(state.gpa, &list);
                return;
            }
            if (entry.name.len == 0 or entry.name[0] == '.') continue; // nascosti
            const kind = nav.entryKind(state.io, dir, entry);
            const is_dir = kind == .directory;
            if (!is_dir and kind != .file) continue;
            if (list.items.len >= max_entries) {
                truncated = true;
                break;
            }
            const name = state.gpa.dupe(u8, entry.name) catch break;
            list.append(state.gpa, .{ .name = name, .is_dir = is_dir }) catch {
                state.gpa.free(name);
                break;
            };
        }
    }

    if (!genStillCurrent(state, gen)) {
        freeList(state.gpa, &list);
        return;
    }

    std.mem.sort(Entry, list.items, {}, thumbs.entryLessName);
    const owned: []Entry = list.toOwnedSlice(state.gpa) catch {
        freeList(state.gpa, &list);
        state.shared.mutex.lockUncancelable(state.io);
        if (gen == state.shared.fx.gen) {
            state.shared.fx.scanning = false;
            setErr(state, "memoria esaurita");
            state.shared.file_changed = true;
        }
        state.shared.mutex.unlock(state.io);
        return;
    };

    var need_stat_all = false;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const fx = &state.shared.fx;
        if (gen != fx.gen) {
            freeEntries(state.gpa, owned);
            return;
        }
        const kept: u32 = if (same_dir and std.mem.eql(u8, fx.dir, dir_path)) adoptThumbs(fx.entries, owned) else 0;
        freeEntries(state.gpa, fx.entries);
        fx.entries = owned;
        fx.thumb_installed = kept;
        fx.thumb_attempts = 0;
        fx.scanning = false;
        fx.visible_managed = true;
        // Subito visibile nell'ordine alfabetico (o nel criterio scelto se
        // i metadati non servono); se serve Data/Dim. parte `startStatAll`.
        const init_mode: thumbs.SortMode = if (fx.sort_mode == .name or fx.meta_all_loaded) fx.sort_mode else .name;
        _ = thumbs.rebuildVisible(state.gpa, fx.entries, init_mode, fx.filter_query.text(), &fx.visible, null) catch {};
        fx.sel = if (initial_target) |t|
            thumbs.initialSelectionIndex(fx.entries, fx.visible.items, t, dir_path)
        else if (fx.visible.items.len > 0)
            0
        else
            -1;
        fx.follow_sel = fx.sel >= 0;
        if (fx.err) |e| {
            state.gpa.free(e);
            fx.err = null;
        }
        fx.truncated = truncated;
        if (truncated) setErr(state, "cartella molto grande: mostrate le prime 100000 voci");
        need_stat_all = fx.sort_mode != .name and fx.entries.len > 0 and !fx.meta_all_loaded;
        if (need_stat_all) fx.sorting = true;
        state.shared.file_changed = true;
    }

    const host = thumbHost(state);
    thumbs.start(host, gen);
    if (need_stat_all) thumbs.startStatAll(host, gen);
}

/// Apre l'overlay su `dir_path` avviando la scansione in background fuori dal
/// thread finestra (#74). Verifica subito l'apribilità della cartella così il
/// chiamante può fare fallback (es. su `$HOME` o `.`) senza sporcare lo stato.
fn enterDir(state: *GuiAppState, dir_path: []const u8, initial_target: ?[]const u8) bool {
    {
        var dir = std.Io.Dir.cwd().openDir(state.io, dir_path, .{ .iterate = true }) catch {
            state.shared.mutex.lockUncancelable(state.io);
            if (state.shared.fx.isActive()) {
                setErr(state, "cartella inaccessibile");
                state.shared.file_changed = true;
            }
            state.shared.mutex.unlock(state.io);
            return false;
        };
        dir.close(state.io);
    }

    const job_dir = state.gpa.dupe(u8, dir_path) catch return false;
    const job_target: ?[]u8 = if (initial_target) |t| (state.gpa.dupe(u8, t) catch null) else null;

    var same_dir = false;
    var gen: u32 = 0;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const fx = &state.shared.fx;
        same_dir = std.mem.eql(u8, fx.dir, dir_path);
        if (!same_dir) {
            const dir_copy = state.gpa.dupe(u8, dir_path) catch {
                state.gpa.free(job_dir);
                if (job_target) |t| state.gpa.free(t);
                return false;
            };
            gen = fx.bumpGeneration();
            freeEntries(state.gpa, fx.entries);
            fx.entries = &.{};
            fx.thumb_installed = 0;
            fx.thumb_attempts = 0;
            state.gpa.free(fx.dir);
            fx.dir = dir_copy;
        } else {
            gen = fx.bumpGeneration();
        }
        fx.setActive(true);
        _ = fx.scroll.onRelease();
        fx.scanning = true;
        fx.sorting = false;
        fx.meta_all_loaded = false;
        fx.filter_open = false;
        fx.filter_swallow_text = false;
        fx.filter_query.clear();
        fx.visible_managed = true;
        fx.visible.clearRetainingCapacity();
        fx.sel = -1;
        fx.scroll.reset();
        fx.top_row = 0;
        fx.last_grid_w = 0;
        fx.last_grid_cols = 0;
        if (fx.err) |e| {
            state.gpa.free(e);
            fx.err = null;
        }
        state.shared.file_changed = true;
    }

    if (scheduler.get()) |s| {
        const j = state.gpa.create(ScanJob) catch {
            runScanDir(state, job_dir, job_target, same_dir, gen);
            state.gpa.free(job_dir);
            if (job_target) |t| state.gpa.free(t);
            return true;
        };
        j.* = .{
            .state = state,
            .dir_path = job_dir,
            .initial_target = job_target,
            .same_dir = same_dir,
            .gen = gen,
        };
        s.submit(&j.task) catch {
            state.gpa.destroy(j);
            runScanDir(state, job_dir, job_target, same_dir, gen);
            state.gpa.free(job_dir);
            if (job_target) |t| state.gpa.free(t);
        };
    } else {
        runScanDir(state, job_dir, job_target, same_dir, gen);
        state.gpa.free(job_dir);
        if (job_target) |t| state.gpa.free(t);
    }
    return true;
}

/// Apre l'esploratore interno direttamente su `dir_path` (usato dai link
/// Markdown verso una cartella). Ritorna false se la cartella non è apribile.
pub fn openDir(state: *GuiAppState, dir_path: []const u8) bool {
    return enterDir(state, dir_path, null);
}

/// Apre l'esploratore sulla cartella predefinita ($HOME o .) dalla schermata iniziale.
pub fn openDefault(state: *GuiAppState) void {
    openExplorerFrom(state, "");
}

/// Apre l'esploratore sulla cartella del file corrente posizionando la
/// selezione sul file stesso (per voci d'archivio `arch.zip#voce` seleziona
/// `arch.zip`; per stream/file nascosti la prima card). Fallback su `$HOME` e `.`.
fn openExplorerFrom(state: *GuiAppState, cur_path: []const u8) void {
    const clean = decoder_mod.stripFragment(cur_path);
    if (clean.len > 0) {
        const d = std.fs.path.dirname(clean) orelse ".";
        if (enterDir(state, d, cur_path)) return;
    }
    if (getenv("HOME") orelse getenv("USERPROFILE")) |h| {
        if (enterDir(state, std.mem.span(h), null)) return;
    }
    _ = enterDir(state, ".", null);
}

// ── Filtro rapido e ordinamento (#74) ────────────────────────────────────────

/// Apre la barra filtro nell'esploratore (`Ctrl+F` o `/`). Con `shared.mutex`.
pub fn openFilterLocked(state: *GuiAppState, swallow_text: bool) void {
    const fx = &state.shared.fx;
    if (!fx.isActive()) return;
    fx.filter_open = true;
    fx.filter_swallow_text = swallow_text;
    fx.filter_query.selectAll();
    state.shared.file_changed = true;
}

/// Svuota e chiude la barra filtro, ripristinando tutte le voci e conservando
/// la card selezionata se possibile. Con `shared.mutex` acquisito.
pub fn closeFilterLocked(state: *GuiAppState) void {
    const fx = &state.shared.fx;
    if (!fx.filter_open) return;
    const keep = fx.selectedEntryIndex();
    fx.filter_open = false;
    fx.filter_swallow_text = false;
    fx.filter_query.clear();
    if (!fx.scanning) {
        const mode: thumbs.SortMode = if (fx.sort_mode == .name or fx.meta_all_loaded) fx.sort_mode else .name;
        if (thumbs.rebuildVisible(state.gpa, fx.entries, mode, "", &fx.visible, keep)) |new_sel| {
            fx.sel = new_sel;
            fx.follow_sel = fx.sel >= 0;
        } else |_| {}
    }
    state.shared.file_changed = true;
}

/// Applica un'operazione di modifica al campo filtro e aggiorna `fx.visible`
/// preservando il file selezionato se resta visibile. Con `shared.mutex`.
pub fn editFilterLocked(state: *GuiAppState, op: FilterOp) void {
    const fx = &state.shared.fx;
    if (!fx.isActive() or !fx.filter_open) return;
    var before: [256]u8 = undefined;
    const before_len = fx.filter_query.len;
    @memcpy(before[0..before_len], fx.filter_query.text());
    switch (op) {
        .insert => |t| fx.filter_query.insert(t),
        .backspace => |w| fx.filter_query.backspace(w),
        .delete => |w| fx.filter_query.delete(w),
        .left => |m| fx.filter_query.left(m.word, m.extend),
        .right => |m| fx.filter_query.right(m.word, m.extend),
        .home => |e| fx.filter_query.home(e),
        .end => |e| fx.filter_query.end(e),
        .select_all => fx.filter_query.selectAll(),
        .cut => {
            const sel = fx.filter_query.selectedText();
            if (sel.len == 0) return;
            copyTextAsync(state, sel);
            _ = fx.filter_query.deleteSelection();
        },
    }
    state.shared.file_changed = true;
    if (!std.mem.eql(u8, before[0..before_len], fx.filter_query.text()) and !fx.scanning) {
        const keep = fx.selectedEntryIndex();
        const mode: thumbs.SortMode = if (fx.sort_mode == .name or fx.meta_all_loaded) fx.sort_mode else .name;
        if (thumbs.rebuildVisible(state.gpa, fx.entries, mode, fx.filter_query.text(), &fx.visible, keep)) |new_sel| {
            fx.sel = new_sel;
            fx.follow_sel = fx.sel >= 0;
        } else |_| {}
    }
}

fn copyTextAsync(state: *GuiAppState, txt: []const u8) void {
    const dup = state.gpa.dupe(u8, txt) catch return;
    const t = std.Thread.spawn(.{}, copyWorker, .{ state, dup }) catch {
        state.gpa.free(dup);
        return;
    };
    t.detach();
}

fn copyWorker(state: *GuiAppState, txt: []u8) void {
    clipboard.copy(txt);
    state.gpa.free(txt);
}

fn startFilterPasteLocked(state: *GuiAppState) void {
    const t = std.Thread.spawn(.{}, filterPasteWorker, .{state}) catch return;
    t.detach();
}

fn filterPasteWorker(state: *GuiAppState) void {
    const raw: []u8 = if (comptime builtin.os.tag == .windows)
        clipboard.pasteAlloc(state.gpa) orelse return
    else raw: {
        var res = decoder_mod.runCaptureTimeout(state.gpa, clipboard.paste_argv, 2_000) catch return;
        defer res.deinit(state.gpa);
        if (res.exit_code != 0 or res.stdout.len == 0) return;
        break :raw state.gpa.dupe(u8, res.stdout) catch return;
    };
    defer state.gpa.free(raw);
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(state.gpa);
    for (raw) |ch| {
        if (ch == '\n' or ch == '\r' or ch == '\t') {
            clean.append(state.gpa, ' ') catch return;
        } else if (ch >= 0x20) {
            clean.append(state.gpa, ch) catch return;
        }
    }
    if (clean.items.len == 0) return;
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    if (!state.shared.fx.isActive() or !state.shared.fx.filter_open) return;
    editFilterLocked(state, .{ .insert = clean.items });
}

/// Cicla il criterio di ordinamento (`Nome → Data → Dim. → Nome`). Ritorna la
/// generazione da passare a `thumbs.startStatAll` fuori dal lock se mancano
/// ancora `mtime`/`size` su una cartella grande. Con `shared.mutex` acquisito.
fn cycleSortLocked(state: *GuiAppState) ?u32 {
    const fx = &state.shared.fx;
    fx.sort_mode = fx.sort_mode.next();
    state.shared.file_changed = true;
    if (fx.scanning or fx.entries.len == 0) return null;
    if (fx.sort_mode == .name or fx.meta_all_loaded) {
        fx.sorting = false;
        const keep = fx.selectedEntryIndex();
        if (thumbs.rebuildVisible(state.gpa, fx.entries, fx.sort_mode, fx.filter_query.text(), &fx.visible, keep)) |new_sel| {
            fx.sel = new_sel;
            fx.follow_sel = fx.sel >= 0;
        } else |_| {}
        return null;
    }
    // Serve statFile su tutte le voci: gira fuori dal thread finestra.
    if (!fx.sorting) {
        fx.sorting = true;
        return fx.gen;
    }
    return null;
}

// ── Apertura di file e cartelle ──────────────────────────────────────────────

/// Anteprima di un file (interno, senza registrare nei recenti).
fn openFileInternal(state: *GuiAppState, full_path: []const u8, from_dir: bool) void {
    state.shared.mutex.lockUncancelable(state.io);
    home_mod.closeLocked(state);
    _ = closeOverlay(state, false);
    state.shared.opened_as_dir = from_dir;
    state.shared.mutex.unlock(state.io);
    nav.openFileInDir(state, full_path, .none, true);
}

/// Anteprima di un file: chiude l'overlay, aggancia le frecce alla sua cartella,
/// registra il file nei recenti, svuota la cronologia Backspace e carica.
fn openFile(state: *GuiAppState, full_path: []const u8) void {
    home_mod.recordAsync(state, full_path, false);
    openFileInternal(state, full_path, false);
}

/// Percorso chiesto dal sistema (macOS: doppio clic nel Finder, "Apri con", drop
/// sull'icona del Dock — l'app parte senza argv e il file arriva dopo, come Apple
/// Event; anche trascinamento su Wayland/Windows/macOS): come lanciare
/// `zuer-gui <percorso>`. Chiude gli overlay (schermata iniziale, ricerca YouTube
/// ed esploratore); una cartella apre il suo primo file.
pub fn openFromSystem(state: *GuiAppState, path: []const u8) void {
    state.shared.mutex.lockUncancelable(state.io);
    home_mod.closeLocked(state);
    const yt = &state.shared.yt;
    if (yt.isActive()) {
        yt.setActive(false);
        _ = yt.scroll.onRelease();
        state.shared.file_changed = true;
    }
    if (state.shared.fx.isActive()) {
        _ = closeOverlay(state, false);
    }
    state.shared.mutex.unlock(state.io);
    const io = state.io;
    var found: ?[]u8 = null;
    defer if (found) |f| state.gpa.free(f);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |e| retry: {
        var why: anyerror = e;
        if (e == error.FileNotFound) {
            if (unicode_path.findEquivalent(io, state.gpa, path)) |f| {
                found = f;
                std.debug.print("[gui] file dal sistema ritrovato in un'altra forma Unicode: {s}\n", .{f});
                if (std.Io.Dir.cwd().statFile(io, f, .{})) |s| break :retry s else |e2| why = e2;
            } else |fe| why = fe;
        }
        std.debug.print("[gui] file dal sistema illeggibile: {s} ({s})\n", .{ path, @errorName(why) });
        var buf: [std.fs.max_path_bytes + 160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s}:\n{s}", .{ switch (why) {
            error.FileNotFound => "File non trovato",
            error.AmbiguousName => "Più file con questo nome, con gli accenti in forme Unicode diverse: non ne scelgo uno",
            else => "File non leggibile",
        }, path }) catch "File non trovato";
        nav.showMessage(state, path, msg);
        return;
    };
    const real = found orelse path;
    if (st.kind == .directory) previewFolder(state, real) else openFile(state, real);
}

/// Anteprima di una CARTELLA (click destro o apertura cartella dal sistema):
/// apre il suo primo file e aggancia le frecce alla cartella, registrando la
/// cartella (non il singolo file iniziale) nei recenti.
fn previewFolder(state: *GuiAppState, dir_path: []const u8) void {
    const first = (nav.resolveInitialFile(state.io, state.gpa, dir_path) catch null) orelse {
        state.shared.mutex.lockUncancelable(state.io);
        setErr(state, "nessun file da mostrare nella cartella");
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
        return;
    };
    defer state.gpa.free(first);
    home_mod.recordAsync(state, dir_path, true);
    openFileInternal(state, first, true);
}

/// Azione decisa sotto lock ed eseguita DOPO il rilascio (scansioni e postLoad
/// fanno I/O: mai tenerci sotto `shared.mutex`).
const Action = enum { none, open_explorer, enter_dir, open_file, preview_folder };

fn runAction(state: *GuiAppState, act: Action, path: []u8, target: ?[]u8) void {
    defer state.gpa.free(path);
    defer if (target) |t| state.gpa.free(t);
    switch (act) {
        .open_explorer => openExplorerFrom(state, path),
        .enter_dir => _ = enterDir(state, path, target),
        .open_file => openFile(state, path),
        .preview_folder => previewFolder(state, path),
        .none => {},
    }
}

// ── Tastiera ─────────────────────────────────────────────────────────────────

/// Tasti dell'esploratore. Ritorna true se consumato: a overlay chiuso solo `e`
/// (lo apre); aperto, TUTTA la tastiera è sua.
/// - `Ctrl+F` (o `/` via `textCallback`) apre il filtro rapido;
/// - a filtro aperto: `Esc` svuota e chiude il filtro, `Backspace` modifica il
///   campo, `↑`/`↓`/`PagSu`/`PagGiù` muovono la selezione, `Invio` apre, `e`
///   si scrive nel campo;
/// - a filtro chiuso: `Esc`/`e` chiudono, frecce muovono la selezione, `Invio`
///   apre, `Backspace` sale alla cartella superiore.
pub fn handleKey(state: *GuiAppState, key: u32) bool {
    var act: Action = .none;
    var act_path: ?[]u8 = null;
    var act_target: ?[]u8 = null;
    var copy_buf: ?[]u8 = null;
    var home_refresh_gen: ?u32 = null;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const fx = &state.shared.fx;
        const ctrl = state.ctrl_down;
        const shift = state.shift_down;
        if (!fx.isActive()) {
            if (key == KEY_E and !ctrl) {
                home_mod.closeLocked(state);
                act = .open_explorer;
                // Con uno stream aperto non c'è un file corrente: si parte da
                // quello a cui sono agganciate le frecce.
                act_path = if (state.shared.current_file_path.len > 0)
                    state.gpa.dupe(u8, state.shared.current_file_path) catch null
                else
                    nav.anchorPathLocked(state) orelse (state.gpa.dupe(u8, "") catch null);
            } else return false;
        } else if (ctrl and key == KEY_F) {
            openFilterLocked(state, true);
        } else if (fx.filter_open) {
            if (ctrl) {
                switch (key) {
                    KEY_A => editFilterLocked(state, .select_all),
                    KEY_C => {
                        const sel = fx.filter_query.selectedText();
                        const src = if (sel.len > 0) sel else fx.filter_query.text();
                        if (src.len > 0) copy_buf = state.gpa.dupe(u8, src) catch null;
                    },
                    KEY_X => editFilterLocked(state, .cut),
                    KEY_V => startFilterPasteLocked(state),
                    KEY_BACKSPACE => editFilterLocked(state, .{ .backspace = true }),
                    KEY_DELETE => editFilterLocked(state, .{ .delete = true }),
                    KEY_LEFT => editFilterLocked(state, .{ .left = .{ .word = true, .extend = shift } }),
                    KEY_RIGHT => editFilterLocked(state, .{ .right = .{ .word = true, .extend = shift } }),
                    KEY_HOME => editFilterLocked(state, .{ .home = shift }),
                    KEY_END => editFilterLocked(state, .{ .end = shift }),
                    else => {},
                }
            } else switch (key) {
                KEY_ESC => closeFilterLocked(state),
                KEY_BACKSPACE => editFilterLocked(state, .{ .backspace = false }),
                KEY_DELETE => editFilterLocked(state, .{ .delete = false }),
                KEY_LEFT => editFilterLocked(state, .{ .left = .{ .word = false, .extend = shift } }),
                KEY_RIGHT => editFilterLocked(state, .{ .right = .{ .word = false, .extend = shift } }),
                KEY_HOME => editFilterLocked(state, .{ .home = shift }),
                KEY_END => editFilterLocked(state, .{ .end = shift }),
                KEY_UP, KEY_DOWN => {
                    const n: i32 = @intCast(fx.visible.items.len);
                    if (n > 0) {
                        const cols: i32 = @max(fx.grid_cols, card_grid.min_cols);
                        const step: i32 = if (key == KEY_UP) -cols else cols;
                        fx.sel = std.math.clamp(fx.sel + step, 0, n - 1);
                        fx.follow_sel = true;
                        state.shared.file_changed = true;
                    }
                },
                KEY_PGUP, KEY_PGDOWN => {
                    const n: i32 = @intCast(fx.visible.items.len);
                    if (n > 0) {
                        const cols: i32 = @max(fx.grid_cols, card_grid.min_cols);
                        const step: i32 = 3 * cols;
                        fx.sel = std.math.clamp(fx.sel + (if (key == KEY_PGDOWN) step else -step), 0, n - 1);
                        fx.follow_sel = true;
                        state.shared.file_changed = true;
                    }
                },
                KEY_ENTER, KEY_KPENTER => {
                    if (fx.selectedEntryIndex()) |ei| {
                        const e = fx.entries[ei];
                        act = if (e.is_dir) .enter_dir else .open_file;
                        act_path = std.fs.path.join(state.gpa, &.{ fx.dir, e.name }) catch null;
                    }
                },
                else => {},
            }
        } else switch (key) {
            KEY_ESC, KEY_E => home_refresh_gen = closeOverlay(state, true),
            KEY_T => if (!ctrl) return false,
            KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT => {
                const n: i32 = @intCast(fx.visible.items.len);
                if (n > 0) {
                    const cols: i32 = @max(fx.grid_cols, card_grid.min_cols);
                    const step: i32 = switch (key) {
                        KEY_LEFT => -1,
                        KEY_RIGHT => 1,
                        KEY_UP => -cols,
                        else => cols,
                    };
                    fx.sel = std.math.clamp(fx.sel + step, 0, n - 1);
                    fx.follow_sel = true;
                    state.shared.file_changed = true;
                }
            },
            KEY_PGUP, KEY_PGDOWN => {
                const n: i32 = @intCast(fx.visible.items.len);
                if (n > 0) {
                    const cols: i32 = @max(fx.grid_cols, card_grid.min_cols);
                    const step: i32 = 3 * cols;
                    fx.sel = std.math.clamp(fx.sel + (if (key == KEY_PGDOWN) step else -step), 0, n - 1);
                    fx.follow_sel = true;
                    state.shared.file_changed = true;
                }
            },
            KEY_ENTER, KEY_KPENTER => {
                if (fx.selectedEntryIndex()) |ei| {
                    const e = fx.entries[ei];
                    act = if (e.is_dir) .enter_dir else .open_file;
                    act_path = std.fs.path.join(state.gpa, &.{ fx.dir, e.name }) catch null;
                }
            },
            KEY_BACKSPACE => {
                if (std.fs.path.dirname(fx.dir)) |parent| {
                    act = .enter_dir;
                    act_path = state.gpa.dupe(u8, parent) catch null;
                    act_target = state.gpa.dupe(u8, fx.dir) catch null;
                }
            },
            else => {},
        }
    }
    if (home_refresh_gen) |g| home_mod.submitRefresh(state, g);
    if (copy_buf) |txt| {
        clipboard.copyAsync(txt);
        state.gpa.free(txt);
    }
    if (act_path) |p| runAction(state, act, p, act_target) else if (act_target) |t| state.gpa.free(t);
    return true;
}

// ── Geometria della griglia (stessa impostazione dell'overlay YouTube) ───────

const pad: i32 = 0;
const gap: i32 = 16;
const header_h: i32 = 48;
const filter_row_h: i32 = 44;
const sort_btn_w: i32 = 72;
const sort_btn_h: i32 = 28;
/// Sotto la miniatura: nome e riga "TIPO · dimensione".
const title_strip_h: i32 = 50;
const status_h: i32 = 26;
const panel_top: i32 = 16;

const Layout = struct {
    xp: i32,
    yp: i32,
    wp: i32,
    hp: i32,
    side: i32,
    cols: i32,
    sort_btn: [4]i32,
    filter_y: i32,
    filter_h: i32,
    grid_x: i32,
    grid_y: i32,
    card_w: i32,
    thumb_h: i32,
    card_h: i32,
    total_rows: i32,
    vis_rows: i32,
};

fn layoutFor(W: u32, H: u32, scale: f32, n: usize, status: bool, filter_open: bool) Layout {
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const side = card_grid.sideMarginPx(W, scale);
    const cols = card_grid.colsForFrame(W, scale);
    const wp: i32 = @max(wi - 2 * side, 120);
    const xp = @divTrunc(wi - wp, 2);
    const card_w = @max(48, @divTrunc(wp - pad * 2 - gap * (cols - 1), cols));
    const thumb_h = @divTrunc(card_w * 9, 16);
    const card_h = thumb_h + title_strip_h;
    const fh: i32 = if (filter_open) filter_row_h else 0;
    const st: i32 = if (status) status_h else 0;
    const cols_u: usize = @intCast(cols);
    const total_rows: i32 = @intCast((n + cols_u - 1) / cols_u);
    const avail = hi - panel_top - pad * 2 - header_h - fh - st - gap;
    var vis = @max(@as(i32, 1), @divTrunc(avail, card_h + gap));
    vis = @min(vis, @max(total_rows, 1));
    const rows_shown = if (total_rows == 0) 0 else vis;
    const hp = pad * 2 + header_h + fh + st + (if (rows_shown > 0) gap + rows_shown * (card_h + gap) - gap else 0);
    const sb_w = @min(sort_btn_w, @max(48, @divTrunc(wp, 4)));
    const sort_btn: [4]i32 = .{
        xp + wp - pad - sb_w,
        panel_top + pad + @divTrunc(header_h - sort_btn_h, 2),
        sb_w,
        sort_btn_h,
    };
    return .{
        .xp = xp,
        .yp = panel_top,
        .wp = wp,
        .hp = hp,
        .side = side,
        .cols = cols,
        .sort_btn = sort_btn,
        .filter_y = panel_top + pad + header_h + 6,
        .filter_h = fh,
        .grid_x = xp + pad,
        .grid_y = panel_top + pad + header_h + fh + st + gap,
        .card_w = card_w,
        .thumb_h = thumb_h,
        .card_h = card_h,
        .total_rows = total_rows,
        .vis_rows = vis,
    };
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
        .right = lay.xp + lay.wp + @divTrunc(lay.side, 2) + 3,
        .card_h = lay.card_h,
        .gap = gap,
        .total_rows = lay.total_rows,
        .vis_rows = lay.vis_rows,
    };
}

/// Intervallo `[lo, hi)` di indici nella lista visibile che possono cadere nella
/// banda visibile: rende disegno e hit-test O(visibili) anche su 100.000 file.
fn visibleIndexRange(lay: Layout, scroll: f32, total_len: usize) [2]usize {
    if (total_len == 0) return .{ 0, 0 };
    const step = lay.card_h + gap;
    const first_row: usize = if (scroll > 0 and step > 0) @intFromFloat(@floor(scroll / @as(f32, @floatFromInt(step)))) else 0;
    const cols_u: usize = @intCast(@max(lay.cols, 1));
    const vis_rows_u: usize = @intCast(@max(lay.vis_rows, 1));
    const lo = @min(first_row *| cols_u, total_len);
    const hi = @min((first_row +| vis_rows_u +| 2) *| cols_u, total_len);
    return .{ lo, hi };
}

/// Rettangolo intero della card `i` spostato dallo scroll in pixel, o null se
/// nemmeno un pixel cade nella banda visibile.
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

// ── Input mouse ──────────────────────────────────────────────────────────────

/// Rotella a overlay attivo: scorre la griglia col passo di zicro, con l'easing
/// applicato al disegno (come la griglia YouTube).
pub fn handleWheel(state: *GuiAppState, win: *zrame.Window, axis: u32, value: f32) bool {
    if (!state.shared.fx.isActive()) return false;
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const fx = &state.shared.fx;
    if (!fx.isActive()) return false;
    if (axis != 0 or value == 0) return true;
    _ = win;
    fx.scroll.sc.wheel(.vertical, value);
    state.shared.file_changed = true;
    return true;
}

/// Mouse a overlay attivo: pulsante di ordinamento nell'intestazione, hover
/// seleziona la card; su una CARTELLA click sinistro entra e destro avvia
/// l'anteprima sfogliabile; su un FILE qualsiasi tasto apre l'anteprima.
pub fn handleMouse(state: *GuiAppState, win: *zrame.Window, event: zrame.MouseEvent) bool {
    if (!state.shared.fx.isActive()) return false;
    var act: Action = .none;
    var act_path: ?[]u8 = null;
    var stat_gen: ?u32 = null;
    var home_refresh_gen: ?u32 = null;
    var consumed = true;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const fx = &state.shared.fx;
        if (!fx.isActive()) return false;

        const dims = overlayDims(state, win);
        const lay = layoutFor(dims[0], dims[1], win.scaleFactor(), fx.visible.items.len, fx.err != null, fx.filter_open);
        fx.grid_cols = lay.cols;

        switch (event.kind) {
            .motion => {
                state.last_x = event.x;
                state.last_y = event.y;
                const m = fx.scroll.onMotion(geom(lay), event.x, event.y);
                if (m.redraw) state.shared.file_changed = true;
                if (!m.consumed) {
                    const rng = visibleIndexRange(lay, fx.scroll.pos(), fx.visible.items.len);
                    var vi = rng[0];
                    while (vi < rng[1]) : (vi += 1) {
                        if (cardHit(lay, fx.scroll.pos(), vi, event.x, event.y)) {
                            if (fx.sel != @as(i32, @intCast(vi))) {
                                fx.sel = @intCast(vi);
                                state.shared.file_changed = true;
                            }
                            break;
                        }
                    }
                }
            },
            .press, .release => {
                const known = event.button == 0x110 or event.button == 0x111 or event.button == 0x112;
                if (event.kind != .press) {
                    if (fx.scroll.onRelease()) state.shared.file_changed = true;
                } else if (known) hit: {
                    const mx = state.last_x;
                    const my = state.last_y;
                    // Pulsante ordinamento nell'intestazione (solo click sinistro).
                    if (event.button == 0x110 and rectHit(lay.sort_btn, mx, my)) {
                        stat_gen = cycleSortLocked(state);
                        break :hit;
                    }
                    // Sinistro sulla scrollbar: prende il thumb e inizia il drag.
                    if (event.button == 0x110 and fx.scroll.onPress(geom(lay), mx, my)) {
                        state.shared.file_changed = true;
                        break :hit;
                    }
                    const rng = visibleIndexRange(lay, fx.scroll.pos(), fx.visible.items.len);
                    var vi = rng[0];
                    while (vi < rng[1]) : (vi += 1) {
                        if (cardHit(lay, fx.scroll.pos(), vi, mx, my)) {
                            const ei = fx.visible.items[vi];
                            const e = fx.entries[ei];
                            fx.sel = @intCast(vi);
                            state.shared.file_changed = true;
                            act = if (!e.is_dir)
                                .open_file
                            else if (event.button == 0x111)
                                .preview_folder
                            else
                                .enter_dir;
                            act_path = std.fs.path.join(state.gpa, &.{ fx.dir, e.name }) catch null;
                            break :hit;
                        }
                    }
                    // Click fuori dal pannello: chiudi l'overlay.
                    const inside = mx >= @as(f32, @floatFromInt(lay.xp)) and mx < @as(f32, @floatFromInt(lay.xp + lay.wp)) and
                        my >= @as(f32, @floatFromInt(lay.yp)) and my < @as(f32, @floatFromInt(lay.yp + lay.hp));
                    if (!inside) home_refresh_gen = closeOverlay(state, true);
                }
            },
            .leave => {
                fx.scroll.sc.onLeave();
                state.shared.file_changed = true;
                consumed = false;
            },
            .scroll => consumed = false,
        }
    }
    if (home_refresh_gen) |g| home_mod.submitRefresh(state, g);
    if (stat_gen) |g| thumbs.startStatAll(thumbHost(state), g);
    if (act_path) |p| runAction(state, act, p, null);
    return consumed;
}

// ── Disegno dell'overlay ─────────────────────────────────────────────────────

/// Dimensione umana ("3.4 MB") in `buf`.
fn fmtSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "";
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var v: f64 = @floatFromInt(bytes);
    var ui_: usize = 0;
    v /= 1024.0;
    while (v >= 1024.0 and ui_ < units.len - 1) : (ui_ += 1) v /= 1024.0;
    if (v < 10.0) return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[ui_] }) catch "";
    return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ v, units[ui_] }) catch "";
}

/// Estensione in maiuscolo ("PNG"), o "FILE" se manca.
fn extUpper(buf: []u8, name: []const u8) []const u8 {
    const ext = decoder_mod.getExtension(name);
    var n: usize = 0;
    while (n < ext.len and n < buf.len) : (n += 1) buf[n] = std.ascii.toUpper(ext[n]);
    return if (n > 0) buf[0..n] else "FILE";
}

/// La cartella madre per l'intestazione.
fn parentLabel(dir: []const u8) []const u8 {
    return std.fs.path.dirname(dir) orelse "";
}

fn drawCaret(canvas: *paint.Canvas, x: i32, field_y: i32, field_h: i32, rgb: [3]u8) void {
    canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(field_y + 9), 2.0, @floatFromInt(field_h - 18), 1.0, paint.Color.rgba(rgb[0], rgb[1], rgb[2], 0.9));
}

/// Disegna l'overlay dell'esploratore sul frame corrente (`W`×`H`). Da chiamare
/// con `shared.mutex` acquisito e solo se `fx.active`.
pub fn drawOverlay(buf: []u8, W: u32, H: u32, scale: f32, state: *GuiAppState, fonts: ui.Fonts, spin_phase: f32) void {
    if (W < 160 or H < 160) return;
    const fx = &state.shared.fx;

    const vis_n = fx.visible.items.len;
    const status = fx.err != null;
    const lay = layoutFor(W, H, scale, vis_n, status, fx.filter_open);
    const resized = fx.last_grid_w != 0 and (fx.last_grid_w != W or fx.last_grid_cols != lay.cols);
    fx.last_grid_w = W;
    fx.last_grid_cols = lay.cols;
    fx.grid_cols = lay.cols;

    // Scroll a inseguimento della selezione (apertura su file corrente, tastiera,
    // cambio filtro/ordinamento o ridimensionamento).
    if ((fx.follow_sel or resized) and fx.sel >= 0 and fx.sel < @as(i32, @intCast(vis_n))) {
        fx.scroll.revealRow(geom(lay), @divTrunc(fx.sel, lay.cols));
    }
    fx.follow_sel = false;
    if (fx.scroll.tick(geom(lay), zicro.widget.nowMs())) state.shared.file_changed = true;
    fx.top_row = fx.scroll.topRow(geom(lay));
    if (fx.thumb_jobs == 0 and !fx.scanning and thumbs.hasVisibleWorkLocked(fx, true)) {
        fx.need_kick = true;
    }

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const th = state.uiTheme();
    const body = fonts.body;
    const small = fonts.small;
    const body_lh = ui.Fonts.lineH(body);
    const small_lh = ui.Fonts.lineH(small);

    ui.fillBackdrop(&canvas, W, H, th);

    // ── Intestazione: "madre / cartella" a sinistra, conteggio + pulsante ordine a destra ──
    const hx = lay.xp + pad;
    const head_base = lay.yp + pad + @divTrunc(header_h - body_lh, 2) + body.ascent;
    const sb = lay.sort_btn;
    const sb_bg = if (fx.sort_mode == .name and !fx.sorting) th.surface else th.surface_hi;
    canvas.fillRoundedRect(@floatFromInt(sb[0]), @floatFromInt(sb[1]), @floatFromInt(sb[2]), @floatFromInt(sb[3]), 8.0, sb_bg);
    const sb_base = sb[1] + @divTrunc(sb[3] - small_lh, 2) + small.ascent;
    if (fx.sorting) {
        ui.textCentered(buf, W, H, small, sb[0] + @divTrunc(sb[2] - 14, 2), sb_base, fx.sort_mode.label(), th.fg, .{ .max_w = sb[2] - 20 });
        canvas.drawSpinner(@floatFromInt(sb[0] + sb[2] - 12), @floatFromInt(sb[1] + @divTrunc(sb[3], 2)), 5.5, 1.8, spin_phase, th.spinner);
    } else {
        ui.textCentered(buf, W, H, small, sb[0] + @divTrunc(sb[2], 2), sb_base, fx.sort_mode.label(), if (fx.sort_mode == .name) th.dim else th.fg, .{ .max_w = sb[2] - 8 });
    }

    var cnt_buf: [48]u8 = undefined;
    const cnt_txt: []const u8 = if (fx.scanning)
        "Caricamento…"
    else if (fx.filter_open and fx.filter_query.len > 0)
        std.fmt.bufPrint(&cnt_buf, "{d} / {d}", .{ vis_n, fx.entries.len }) catch ""
    else
        std.fmt.bufPrint(&cnt_buf, "{d} {s}", .{ fx.entries.len, if (fx.entries.len == 1) "elemento" else "elementi" }) catch "";
    const cnt_w = ui.measure(small, .regular, cnt_txt);
    const cnt_x = sb[0] - 12 - cnt_w;
    if (cnt_x > hx + 40) {
        _ = ui.text(buf, W, H, small, cnt_x, head_base, cnt_txt, th.dim, .{});
    }
    // Badge discreto «incompleto» in colore warn quando la cartella supera max_entries.
    var trunc_badge_x: i32 = if (cnt_x > hx + 40) cnt_x else sb[0];
    if (fx.truncated) {
        const btxt = "incompleto";
        const bpad_x: i32 = 7;
        const bw = ui.measure(small, .regular, btxt) + bpad_x * 2;
        const bh = small_lh + 4;
        const bx = trunc_badge_x - 10 - bw;
        const by = lay.yp + pad + @divTrunc(header_h - bh, 2);
        if (bx > hx + 48) {
            canvas.fillRoundedRect(@floatFromInt(bx - 1), @floatFromInt(by - 1), @floatFromInt(bw + 2), @floatFromInt(bh + 2), 6.0, th.warn_border);
            canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(by), @floatFromInt(bw), @floatFromInt(bh), 5.0, th.warn_bg);
            _ = ui.text(buf, W, H, small, bx + bpad_x, by + 2 + small.ascent, btxt, th.warn, .{});
            trunc_badge_x = bx;
        }
    }
    {
        const right_edge = if (trunc_badge_x > hx + 40) trunc_badge_x - 16 else sb[0] - 12;
        const room = @max(right_edge - hx, 24);
        const name = std.fs.path.basename(fx.dir);
        const name_txt = if (name.len > 0) name else fx.dir;
        const name_w = @min(ui.measure(body, .bold, name_txt), room);
        const parent = parentLabel(fx.dir);
        var pen = hx;
        if (parent.len > 0 and name.len > 0) {
            const sep = "  /  ";
            const parent_room = room - name_w - ui.measure(body, .regular, sep);
            if (parent_room > 40) {
                const pw = ui.measure(body, .regular, parent);
                var shown_parent = parent;
                var lead: []const u8 = "";
                if (pw > parent_room) {
                    lead = "…";
                    const keep_w = parent_room - ui.measure(body, .regular, lead);
                    var k: usize = 0;
                    while (k < parent.len and ui.measure(body, .regular, parent[k..]) > keep_w) : (k += 1) {
                        while (k + 1 < parent.len and parent[k + 1] & 0xC0 == 0x80) k += 1;
                    }
                    shown_parent = parent[@min(k + 1, parent.len)..];
                }
                pen += ui.text(buf, W, H, body, pen, head_base, lead, th.faint, .{});
                pen += ui.text(buf, W, H, body, pen, head_base, shown_parent, th.faint, .{});
                pen += ui.text(buf, W, H, body, pen, head_base, sep, th.faint, .{});
            }
        }
        _ = ui.text(buf, W, H, body, pen, head_base, name_txt, th.fg, .{ .style = .bold, .max_w = @max(room - (pen - hx), 12) });
    }
    canvas.fillRoundedRect(@floatFromInt(lay.xp), @floatFromInt(lay.yp + pad + header_h - 1), @floatFromInt(lay.wp), 1.0, 0, th.divider);

    // ── Barra filtro rapido (`Ctrl+F` / `/`) ──────────────────────────────
    if (fx.filter_open) {
        const fx0 = lay.xp + pad;
        const fy0 = lay.filter_y;
        const fw = lay.wp - pad * 2;
        const fh: i32 = 34;
        canvas.fillRoundedRect(@floatFromInt(fx0), @floatFromInt(fy0), @floatFromInt(fw), @floatFromInt(fh), @as(f32, @floatFromInt(fh)) / 2.0, th.surface_hi);
        ui.searchIcon(&canvas, @floatFromInt(fx0 + 20), @floatFromInt(fy0 + @divTrunc(fh, 2)), 15.0, paint.Color.rgba(th.dim[0], th.dim[1], th.dim[2], 1.0));
        const no_res = !fx.scanning and fx.filter_query.len > 0 and vis_n == 0;
        const tag_txt: []const u8 = if (no_res) "nessun risultato" else "";
        const tag_w: i32 = if (tag_txt.len > 0) ui.measure(small, .regular, tag_txt) + 16 else 0;
        const in_x = fx0 + 38;
        const in_max = @max(40, fw - 38 - 14 - tag_w);
        const in_base = fy0 + @divTrunc(fh - body_lh, 2) + body.ascent;
        if (fx.filter_query.len == 0) {
            _ = ui.text(buf, W, H, body, in_x, in_base, "Filtra file…", th.faint, .{ .max_w = in_max });
            drawCaret(&canvas, in_x - 2, fy0, fh, th.fg);
        } else {
            const q = &fx.filter_query;
            const caret_px = ui.measure(body, .regular, q.text()[0..q.cursor]);
            const shift = @max(0, caret_px - (in_max - 6));
            const tx = in_x - shift;
            if (q.selection()) |r| {
                const x0 = @max(in_x, tx + ui.measure(body, .regular, q.text()[0..r.start]));
                const x1 = @min(in_x + in_max, tx + ui.measure(body, .regular, q.text()[0..r.end]));
                if (x1 > x0) canvas.fillRoundedRect(@floatFromInt(x0 - 1), @floatFromInt(fy0 + 7), @floatFromInt(x1 - x0 + 2), @floatFromInt(fh - 14), 3.0, th.input_sel);
            }
            _ = ui.text(buf, W, H, body, tx, in_base, q.text(), th.fg, .{ .x_lo = in_x, .x_hi = in_x + in_max });
            if (q.selection() == null) drawCaret(&canvas, tx + caret_px, fy0, fh, th.fg);
        }
        if (tag_txt.len > 0) {
            const tbase = fy0 + @divTrunc(fh - small_lh, 2) + small.ascent;
            _ = ui.text(buf, W, H, small, fx0 + fw - tag_w + 4, tbase, tag_txt, th.warn, .{});
        }
    }

    // Riga di stato (avvisi: cartella inaccessibile/troncata).
    if (fx.err) |e| {
        const sy = lay.yp + pad + header_h + lay.filter_h;
        const sbase = sy + @divTrunc(status_h - small_lh, 2) + small.ascent;
        _ = ui.text(buf, W, H, small, hx, sbase, e, th.warn, .{ .max_w = lay.wp - pad * 2 });
    }

    // Scansione asincrona in corso: spinner al centro senza congelare la finestra.
    if (fx.scanning) {
        const cx: f32 = @floatFromInt(lay.xp + @divTrunc(lay.wp, 2));
        const cy: f32 = @floatFromInt(lay.grid_y + 44);
        canvas.drawSpinner(cx, cy, 14.0, 2.5, spin_phase, th.spinner);
        return;
    }

    // ── Griglia: solo l'intervallo di indici potenzialmente visibili ───────
    const clip_y0 = lay.grid_y - 5;
    const clip_y1 = lay.grid_y + geom(lay).bandH() + 5;
    const clip: ui.ClipY = .{ .y0 = clip_y0, .y1 = clip_y1 };
    const saved_clip = canvas.setClip(0, @intCast(@max(clip_y0, 0)), W, @intCast(@max(clip_y1 - @max(clip_y0, 0), 0)));
    defer canvas.clip = saved_clip;
    const rad: f32 = 10.0;
    const rng = visibleIndexRange(lay, fx.scroll.pos(), vis_n);
    var vi = rng[0];
    while (vi < rng[1]) : (vi += 1) {
        const rc = cardRect(lay, fx.scroll.pos(), vi) orelse continue;
        const ei = fx.visible.items[vi];
        const e = fx.entries[ei];
        const x = rc[0];
        const y = rc[1];
        const tw = lay.card_w;
        const th_h = lay.thumb_h;
        var ext_buf: [8]u8 = undefined;
        const fkind = Kind.ofEntry(e.name, e.is_dir);
        const kind_c = fkind.color(th.accent_palette);

        if (e.is_dir) {
            canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(tw), @floatFromInt(th_h), rad, th.surface);
            ui.folderIcon(&canvas, x, y, tw, th_h, th);
        } else if (e.thumb_w != 0) {
            const ra = @as(f32, @floatFromInt(e.thumb_w)) / @as(f32, @floatFromInt(e.thumb_h));
            const rt = @as(f32, @floatFromInt(tw)) / @as(f32, @floatFromInt(th_h));
            const fit: ui.Fit = if (@max(ra / rt, rt / ra) < 1.45) .cover else .contain;
            ui.thumb(&canvas, buf, W, H, x, y, tw, th_h, e.thumb_rgba, e.thumb_w, e.thumb_h, rad, fit, th.surface, clip);
            // File non-immagine con anteprima (video, PDF, 3D…): piccolo
            // distintivo colorato di categoria in basso a destra, come in android_ui.
            if (fkind != .image) {
                const blab = fkind.badge();
                const bw = ui.measure(small, .bold, blab) + 12;
                const bh = small_lh + 6;
                const bx = x + tw - bw - 6;
                const by = y + th_h - bh - 6;
                // Sopra la miniatura: sempre velo scuro con accento chiaro per leggibilità.
                const over_c = ui_theme.colorToRgb3(fkind.color(zicro.theme.dark.accent));
                canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(by), @floatFromInt(bw), @floatFromInt(bh), 5.0, paint.Color.rgba(0, 0, 0, 0.72));
                _ = ui.text(buf, W, H, small, bx + 6, by + 3 + small.ascent, blab, over_c, .{ .style = .bold, .clip = clip });
            }
        } else {
            // Distintivo colorato per categoria di file (come in android_ui):
            // tessera neutra + pastiglia tinta al 18% dell'accento con sigla in grassetto.
            canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(tw), @floatFromInt(th_h), rad, th.surface);
            const blab = fkind.badge();
            const bw = @max(ui.measure(body, .bold, blab) + 22, @divTrunc(tw * 2, 5));
            const bh = @max(body_lh + 14, @divTrunc(th_h * 3, 8));
            const bx = x + @divTrunc(tw - bw, 2);
            const by = y + @divTrunc(th_h - bh, 2);
            canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(by), @floatFromInt(bw), @floatFromInt(bh), 8.0, zicro.theme.alpha(kind_c, 0.18));
            ui.textCentered(buf, W, H, body, bx + @divTrunc(bw, 2), by + @divTrunc(bh - body_lh, 2) + body.ascent, blab, ui_theme.colorToRgb3(kind_c), .{ .style = .bold, .max_w = bw - 8, .clip = clip });
        }
        if (@as(i32, @intCast(vi)) == fx.sel) ui.selectionRing(&canvas, x, y, tw, th_h, rad, th);

        const nbase = y + th_h + 9 + body.ascent;
        _ = ui.text(buf, W, H, body, x + 2, nbase, e.name, th.fg, .{ .max_w = tw - 4, .clip = clip });
        var meta_buf: [48]u8 = undefined;
        const meta: []const u8 = if (e.is_dir) "Cartella" else blk: {
            var sz_buf: [24]u8 = undefined;
            const ext_txt = extUpper(&ext_buf, e.name);
            break :blk if (e.size > 0)
                std.fmt.bufPrint(&meta_buf, "{s} · {s}", .{ ext_txt, fmtSize(&sz_buf, e.size) }) catch ext_txt
            else
                ext_txt;
        };
        _ = ui.text(buf, W, H, small, x + 2, nbase - body.ascent + body_lh + 3 + small.ascent, meta, th.dim, .{ .max_w = tw - 4, .clip = clip });
    }

    canvas.clip = saved_clip;
    fx.scroll.sc.draw(&canvas);
}
