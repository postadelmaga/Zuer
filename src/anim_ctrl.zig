//! Controller del thread di riproduzione per immagini animate (GIF/WebP/APNG, #72).
//!
//! - Avviato pigramente SOLO quando si apre un'immagine candidata (`.gif`,
//!   `.webp`, `.png`, `.apng`): per immagini ferme, testo, PDF, mesh o video
//!   non parte alcun thread e il costo a runtime è zero.
//! - Decodifica 1 fotogramma alla volta FUORI dal thread finestra e FUORI da
//!   `shared.mutex`, poi aggiorna solo `static_rgba` / `static_serial` sotto
//!   lock così zoom, pan, rotazione (`r`), sfondi trasparenza (`v`) e `Ctrl+C`
//!   continuano a funzionare sul fotogramma correntemente visibile.
//! - In pausa (`Spazio`) e a fine ripetizioni dorme su `Wake` senza polling (0% CPU).
//! - Prepara un fotogramma solo dopo che il precedente è passato alla finestra
//!   (`notePresented`): su Wayland, a finestra nascosta, il render worker rallenta la
//!   conferma a una al secondo.

const std = @import("std");
const i18n = @import("i18n.zig");
const builtin = @import("builtin");
const anim = @import("anim_image.zig");
const wake_mod = @import("wake.zig");
const gui_state_mod = @import("gui_state.zig");
const hud_mod = @import("hud.zig");
const GuiAppState = gui_state_mod.GuiAppState;

/// Stato posseduto da `GuiAppState` (nessun campo letto a nudo: tutto sotto
/// `mutex` dedicato; ordine di lock: MAI acquisire `shared.mutex` mentre si
/// tiene `anim.mutex`, né viceversa).
pub const Controller = struct {
    mutex: std.Io.Mutex = .init,
    wake: wake_mod.Wake = .{},
    thread: ?std.Thread = null,
    shutdown: bool = false,
    /// Generazione dell'animazione attiva: ogni cambio file o `stop` la incrementa.
    gen: u64 = 0,
    req_path: ?[]u8 = null,
    req_seq: u32 = 0,
    req_gen: u64 = 0,
    paused: bool = false,
    /// Numero dell'ultimo fotogramma pubblicato e dell'ultimo presentato a schermo.
    /// Con `published > presented` il worker aspetta il render worker a 0% CPU.
    published: u64 = 0,
    presented: u64 = 0,

    pub fn deinit(self: *Controller, io: std.Io, gpa: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        self.shutdown = true;
        self.gen +%= 1;
        if (self.req_path) |p| {
            gpa.free(p);
            self.req_path = null;
        }
        const th = self.thread;
        self.thread = null;
        self.mutex.unlock(io);
        self.wake.notify();
        if (th) |t| t.join();
    }

    /// Ferma qualunque animazione in corso (chiamare fuori da `shared.mutex` al
    /// cambio file / tipo contenuto). Zero lavoro se nessun thread è mai partito.
    pub fn stop(self: *Controller, io: std.Io, gpa: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        const had = self.thread != null or self.req_path != null;
        self.gen +%= 1;
        self.paused = false;
        if (self.req_path) |p| {
            gpa.free(p);
            self.req_path = null;
        }
        self.mutex.unlock(io);
        if (had) self.wake.notify();
    }

    /// Notifica che il render worker ha presentato l'ultimo fotogramma: sblocca
    /// il timer per il fotogramma successivo.
    pub fn notePresented(self: *Controller, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        if (self.presented < self.published) {
            self.presented = self.published;
            self.mutex.unlock(io);
            self.wake.notify();
            return;
        }
        self.mutex.unlock(io);
    }
};

/// Avvia (o ferma) l'animazione per `path` (chiamare FUORI da `shared.mutex`
/// subito dopo `commitInstallLocked`). Per estensioni non candidate ritorna
/// subito dopo aver fermato l'eventuale animazione precedente.
pub fn syncForImage(state: *GuiAppState, path: []const u8, load_seq: u32) void {
    const clean = @import("decoder.zig").stripFragment(path);
    if (clean.len == 0 or !anim.isCandidatePath(clean)) {
        state.anim.stop(state.io, state.gpa);
        return;
    }
    const copy = state.gpa.dupe(u8, clean) catch return;
    const c = &state.anim;
    c.mutex.lockUncancelable(state.io);
    if (c.shutdown) {
        c.mutex.unlock(state.io);
        state.gpa.free(copy);
        return;
    }
    c.gen +%= 1;
    if (c.req_path) |old| state.gpa.free(old);
    c.req_path = copy;
    c.req_seq = load_seq;
    c.req_gen = c.gen;
    c.paused = false;
    c.published = 0;
    c.presented = 0;
    const need_spawn = c.thread == null;
    if (need_spawn) {
        c.thread = std.Thread.spawn(.{}, workerMain, .{state}) catch null;
    }
    c.mutex.unlock(state.io);
    c.wake.notify();
}

/// Alterna pausa/riproduzione dell'immagine animata corrente (tasto `Spazio`).
pub fn togglePause(state: *GuiAppState) void {
    const c = &state.anim;
    c.mutex.lockUncancelable(state.io);
    c.paused = !c.paused;
    const now_paused = c.paused;
    c.mutex.unlock(state.io);
    c.wake.notify();

    state.shared.mutex.lockUncancelable(state.io);
    state.shared.anim_paused = now_paused;
    gui_state_mod.setStatusMsgLocked(state, if (now_paused) i18n.tr().msg_paused else i18n.tr().msg_playing, false, hud_mod.status_dur_s);
    state.shared.mutex.unlock(state.io);
}

fn workerMain(state: *GuiAppState) void {
    const c = &state.anim;
    while (true) {
        // Attende una nuova richiesta o lo shutdown a 0% CPU.
        const snap = c.wake.prepare();
        c.mutex.lockUncancelable(state.io);
        if (c.shutdown) {
            c.mutex.unlock(state.io);
            return;
        }
        const path_opt = c.req_path;
        const seq = c.req_seq;
        const my_gen = c.req_gen;
        c.req_path = null;
        c.mutex.unlock(state.io);

        const path = path_opt orelse {
            c.wake.wait(snap, null);
            continue;
        };
        defer state.gpa.free(path);

        playFile(state, path, seq, my_gen);
    }
}

fn playFile(state: *GuiAppState, path: []const u8, seq: u32, my_gen: u64) void {
    const c = &state.anim;
    const bytes = std.Io.Dir.cwd().readFileAlloc(state.io, path, state.gpa, .limited(anim.max_file_bytes)) catch return;
    if (anim.probeFormat(bytes) == null) {
        state.gpa.free(bytes);
        return;
    }
    var dec = anim.AnimDecoder.open(state.gpa, bytes) catch {
        state.gpa.free(bytes);
        return;
    };
    defer dec.deinit(state.gpa);

    // Il fotogramma 0 è già sullo schermo (prodotto dal plugin immagini):
    // decodifichiamo il fotogramma 0 per conoscere la sua durata e inizializzare
    // il canvas interno del decoder, poi attendiamo la sua durata prima del frame 1.
    var first = (dec.nextFrame(state.gpa) catch return) orelse return;
    var wait_ms = first.delay_ms;
    first.deinit(state.gpa);

    // Marca l'animazione attiva in Shared (abilita Spazio).
    state.shared.mutex.lockUncancelable(state.io);
    if (state.shared.load_seq != seq) {
        state.shared.mutex.unlock(state.io);
        return;
    }
    state.shared.anim_active = true;
    state.shared.anim_paused = false;
    state.shared.anim_frame = 1;
    state.shared.mutex.unlock(state.io);

    var frame_idx: u32 = 1;
    var due_ns: i64 = nowMonoNs();
    while (true) {
        // 1. Attendi che il fotogramma precedente sia presentato e non in pausa.
        if (!waitDelay(state, my_gen, &due_ns, wait_ms)) return;

        // 2. Decodifica il prossimo fotogramma FUORI da shared.mutex.
        var fr = (dec.nextFrame(state.gpa) catch return) orelse {
            // Tutte le ripetizioni completate: resta fermo sull'ultimo frame (0% CPU).
            return;
        };
        wait_ms = fr.delay_ms;
        frame_idx +%= 1;

        // 3. Controlla se nel frattempo il file è cambiato.
        c.mutex.lockUncancelable(state.io);
        const still_mine = !c.shutdown and c.gen == my_gen;
        if (still_mine) c.published += 1;
        c.mutex.unlock(state.io);
        if (!still_mine) {
            fr.deinit(state.gpa);
            return;
        }

        // 4. Swap del solo buffer RGBA in Shared: zoom, pan, rotazione e sfondo restano intatti!
        var old_rgba: []align(4) u8 = &.{};
        state.shared.mutex.lockUncancelable(state.io);
        if (state.shared.load_seq == seq and state.shared.decoded == .image) {
            old_rgba = state.shared.static_rgba;
            state.shared.static_serial +%= 1;
            state.shared.static_rgba = fr.rgba;
            state.shared.static_w = fr.width;
            state.shared.static_h = fr.height;
            if (fr.has_alpha) state.shared.static_has_alpha = true;
            state.shared.anim_frame = frame_idx;
            state.shared.file_changed = true;
            fr.rgba = &.{};
        }
        state.shared.mutex.unlock(state.io);

        if (old_rgba.len > 0) state.gpa.free(old_rgba);
        if (fr.rgba.len > 0) {
            fr.deinit(state.gpa);
            return;
        }
    }
}

/// Attende la fine del fotogramma corrente rispettando pausa, finestra nascosta e
/// cancellazione (`gen`). `due_ns` è la scadenza del fotogramma, spostata qui di
/// `delay_ms`: contando da scadenza a scadenza, il tempo speso a decodificare e
/// presentare non rallenta l'animazione. Ritorna `false` se l'animazione è stata
/// fermata o sostituita.
fn waitDelay(state: *GuiAppState, my_gen: u64, due_ns: *i64, delay_ms: u32) bool {
    const c = &state.anim;
    const delay_ns: i64 = @as(i64, delay_ms) * std.time.ns_per_ms;
    due_ns.* = anim.nextDue(due_ns.*, delay_ns, nowMonoNs());

    while (true) {
        const snap = c.wake.prepare();
        c.mutex.lockUncancelable(state.io);
        if (c.shutdown or c.gen != my_gen) {
            c.mutex.unlock(state.io);
            return false;
        }
        const paused = c.paused;
        const waiting_present = c.published > c.presented;
        c.mutex.unlock(state.io);

        if (paused or waiting_present) {
            // In pausa o fotogramma non ancora presentato: dormi a 0% CPU senza timer.
            c.wake.wait(snap, null);
            // Dopo una pausa il fotogramma visibile riparte con la sua durata intera.
            if (paused) due_ns.* = nowMonoNs() + delay_ns;
            continue;
        }
        const rem_ns = due_ns.* - nowMonoNs();
        if (rem_ns <= 0) return true;
        c.wake.wait(snap, @intCast(rem_ns));
    }
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

fn nowMonoNs() i64 {
    if (comptime builtin.os.tag == .windows) {
        return @as(i64, @intCast(GetTickCount64())) * std.time.ns_per_ms;
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
}
