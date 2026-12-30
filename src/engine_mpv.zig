//! Motore video basato su libmpv (render API OpenGL su contesto EGL dedicato,
//! Linux/Wayland). Importato solo a livello di TIPO quando `mpv_enabled` è vero,
//! così Windows, macOS, Android e `-Dmpv=false` non analizzano `mpv_video.zig`.
//!
//! L'unico che tocca la sorgente: demux, decodifica (hw quando c'è), audio,
//! sincronia A/V, seek, loop e rete sono suoi; il suo clock è l'autorità
//! temporale (`clockSeconds`). Il poster è il suo primo frame: nessuna apertura
//! FFmpeg a parte. Il lavoro lo fa `MpvEngine` (thread + contesto EGL + istanza
//! mpv) che sopravvive alla sessione: il video dopo riusa istanza e shader già
//! compilati invece di ricrearli (~400 ms). Il thread dorme su una `Wake` finché
//! mpv (callback di evento e di frame), un comando o il present non lo svegliano.
//!
//! Ciclo di vita: tutto ciò che un thread crea (mpv, il contesto EGL, la
//! connessione Wayland di mpv) lo distrugge quel thread prima di uscire. Una
//! sessione restituisce il motore al pool (uno inattivo al più, ritirato dopo
//! `ENGINE_IDLE_NS`; `shutdownEngines` lo chiude subito).

const std = @import("std");
const builtin = @import("builtin");
const mpv_video = @import("decoders/mpv_video.zig");
const Wake = @import("wake.zig").Wake;
const Once = @import("wake.zig").Once;
const vd = @import("video_decoder.zig");

const VideoDecoder = vd.VideoDecoder;
const Presenter = vd.Presenter;
const GpuFrame = vd.GpuFrame;
const CAP = vd.CAP;

/// Quanto aspettare il primo frame di mpv prima di arrendersi (rete lenta).
const MPV_FIRST_FRAME_TIMEOUT_NS: u64 = 20 * std.time.ns_per_s;

/// Taglia a cui rendere (e scartare) un frame dovuto quando mpv non ha ancora
/// notificato la sua: quella tipica, così gli scaler non cambiano dopo.
const FALLBACK_W: u32 = 1920;
const FALLBACK_H: u32 = 1080;

/// Un motore mpv inattivo da tanto si ritira (libera istanza, contesto GL e i
/// suoi thread): il riuso conta per chi passa da un video all'altro.
const ENGINE_IDLE_NS: u64 = 30 * std.time.ns_per_s;

/// Una sorgente di rete che ricomincia da capo più di così prima della fine
/// non è arrivata in fondo: è caduta (vedi `mpvLoop`).
const seek_quiet_ns: i64 = 3 * std.time.ns_per_s;

/// Contatori di una sessione GPU, stampati a fine sessione (`logEnd`):
/// frame a schermo, frame persi perché ogni slot era ancora del compositor,
/// intervallo tra present (media e deviazione: il pacing).
const GpuStats = struct {
    frames: u64 = 0,
    busy_drops: u64 = 0,
    last_ns: i64 = 0,
    n: u64 = 0,
    sum_ms: f64 = 0,
    sumsq_ms: f64 = 0,
    max_ms: f64 = 0,

    fn tick(s: *GpuStats, now: i64) void {
        s.frames += 1;
        if (s.last_ns != 0) {
            const d = @as(f64, @floatFromInt(now - s.last_ns)) / 1e6;
            // Le pause (play fermo, seek) non sono pacing: fuori dal conto.
            if (d < 250) {
                s.n += 1;
                s.sum_ms += d;
                s.sumsq_ms += d * d;
                s.max_ms = @max(s.max_ms, d);
            }
        }
        s.last_ns = now;
    }
};

const GpuPresent = enum { presented, busy, unavailable };

/// `open_failed`: la sorgente non si apre (mpv l'ha rifiutata prima di caricarla);
/// `failed`: il motore o il primo frame non arrivano — lì un altro decoder può servire.
const StartState = enum(u8) { pending, ok, failed, open_failed, no_video };

/// Il presenter del processo (uno per finestra; Zuer ne ha una): registrato una
/// volta all'avvio, vale per ogni sessione mpv aperta dopo.
var presenter_global: ?Presenter = null;

pub fn setPresenter(p: ?Presenter) void {
    presenter_global = p;
}

/// Stato specifico della sessione mpv dentro `VideoDecoder`.
pub const Session = struct {
    engine: ?*MpvEngine = null,
    /// Il motore ha lasciato la sessione: da qui la sua memoria si può liberare
    /// (`Once`: il motore non la tocca più dopo averlo segnalato).
    engine_done: Once = .{},
    /// Il motore ha perso il contesto GPU (reset): la sessione è finita, il
    /// motore non torna nel pool; chi la possiede la rifà (`engineLost`).
    engine_lost: std.atomic.Value(bool) = .init(false),
    /// A regime la sorgente è finita o caduta (rete giù, URL scaduto): la sessione
    /// non produrrà più nulla. Lo legge UNA volta il proprietario
    /// (`takeStreamFailed`), che riapre o lo dice all'utente. `fail_pos_bits` è la
    /// posizione (f64) a cui è successo: l'orologio, dopo, non la dice più.
    stream_failed: std.atomic.Value(bool) = .init(false),
    fail_pos_bits: std.atomic.Value(u64) = .init(0),
    path_owned: [:0]const u8 = &[_:0]u8{},
    audio_url_owned: ?[:0]const u8 = null,
    start_state: std.atomic.Value(StartState) = .init(.pending),
    /// Posizione di mpv (`time-pos`, bit di un f64): l'autorità temporale.
    clock_bits: std.atomic.Value(u64) = .init(0),
    duration_bits: std.atomic.Value(u64) = .init(0),
    buffering: std.atomic.Value(bool) = .init(false),
    presenter: ?Presenter = null,
    /// I frame vanno a schermo come dmabuf (niente coda, niente copie CPU).
    gpu_active: std.atomic.Value(bool) = .init(false),
    /// Epoca (`gen`) dell'ultimo frame messo a schermo o in coda: uguale a `gen`
    /// = il seek è chiuso e si vede la posizione nuova.
    shown_gen: std.atomic.Value(u32) = .init(0),
    gpu_stats: GpuStats = .{},
    start_s: f64 = 0,
    /// Raggio degli angoli della finestra sul rettangolo `target` (pixel fisici, bit
    /// di un f32): il piano video li ritaglia da sé (vedi `setCornerRadius`).
    corner_bits: std.atomic.Value(u32) = .init(0),
    pause_req: std.atomic.Value(bool) = .init(false),
    /// Tonalità chiesta per l'audio dentro il motore (mpv), in semitoni.
    pitch_req: std.atomic.Value(i8) = .init(0),
    /// Posizione esposta al present e stato di settle post-seek (lato consumatore,
    /// toccati solo sotto `state.shared.mutex`).
    pos_s: f64 = 0,
    settle_seek: bool = false,

    /// Ferma la sessione sul motore e restituisce il motore al pool.
    pub fn stop(self: *Session) void {
        if (self.engine) |eng| {
            // Il motore lascia la sessione appena smette di presentare: qui non
            // si aspetta lo scaricamento della sorgente (con la rete ferma dura
            // quanto libavformat impiega ad annullare la lettura).
            self.engine_done.wait();
            MpvEngine.release(eng);
            self.engine = null;
            // Il piano video resta col suo ultimo frame finché non lo si toglie.
            if (self.gpu_active.load(.acquire)) {
                if (self.presenter) |p| p.hide(p.ctx);
            }
        }
    }

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        if (self.path_owned.len > 0) gpa.free(self.path_owned);
        if (self.audio_url_owned) |u| gpa.free(u);
    }

    pub fn setCornerRadius(self: *Session, px: f32) void {
        self.corner_bits.store(@bitCast(px), .monotonic);
    }

    pub fn setPitch(self: *Session, dec: *VideoDecoder, semis: i8) void {
        if (self.pitch_req.load(.monotonic) == semis) return;
        self.pitch_req.store(semis, .monotonic);
        dec.cmd_wake.notify();
    }

    pub fn setPlaying(self: *Session, dec: *VideoDecoder, playing: bool) void {
        if (self.pause_req.load(.monotonic) == !playing) return;
        self.pause_req.store(!playing, .monotonic);
        dec.cmd_wake.notify();
    }

    pub fn seek(self: *Session, dec: *VideoDecoder, seconds: f64) void {
        dec.seekAndFlush(seconds);
        self.pos_s = seconds;
        self.settle_seek = true;
    }

    /// Il motore (mpv) possiede audio, clock, seek e loop: qui si legge la sua
    /// posizione e, senza piano dmabuf, si presenta l'ultimo frame arrivato
    /// (dopo un seek il primo della posizione nuova, anche in pausa).
    pub fn advance(
        self: *Session,
        dec: *VideoDecoder,
        dt: f32,
        gpa: std.mem.Allocator,
        rgba: *[]align(4) u8,
        w: *u32,
        h: *u32,
    ) bool {
        _ = dt;
        // Piano dmabuf: i frame vanno a schermo dal thread del motore; qui solo
        // clock e chiusura del settle (seek arrivato a schermo).
        if (self.gpuPresenting()) {
            if (self.settle_seek and self.settled(dec)) self.settle_seek = false;
            if (!self.settle_seek) self.pos_s = self.clockSeconds();
            return false;
        }
        // Durante il settle la testina resta sul target (il clock di mpv salta lì
        // solo a seek finito): niente salto all'indietro sulla timeline.
        if (!self.settle_seek) self.pos_s = self.clockSeconds();
        const picked = dec.pickInto(std.math.inf(f64), self.settle_seek, gpa, rgba, w, h);
        if (picked.presented and self.settle_seek) {
            self.settle_seek = false;
            self.pos_s = self.clockSeconds();
        }
        return picked.presented;
    }

    /// L'audio è dentro mpv: indica la sorgente da riaprire fuori dal lock.
    pub fn detachAudio(self: *const Session) vd.DetachAudio {
        return .{ .reopen_src = self.audioSource() };
    }

    /// L'audio è già nel motore: chiude l'eventuale `AudioPlayer` del solo-audio
    /// e riallinea mpv se l'audio era andato avanti durante l'apertura.
    pub fn attachAudio(
        self: *Session,
        dec: *VideoDecoder,
        audio: *?*vd.AudioPlayer,
        now_s: f64,
        opened_at: f64,
        pitch: i8,
        playing: bool,
    ) void {
        if (audio.*) |a| {
            a.stopAndDestroy();
            audio.* = null;
        }
        self.setPitch(dec, pitch);
        // `seek` e non solo `seekAndFlush`: il settle tiene la testina su `now_s`
        // finché mpv non ci arriva, invece di mostrarla un attimo a `opened_at`.
        if (@abs(now_s - opened_at) > 0.03) self.seek(dec, now_s) else self.pos_s = now_s;
        self.setPlaying(dec, playing);
    }

    pub fn engineLost(self: *const Session) bool {
        return self.engine_lost.load(.acquire);
    }

    pub fn takeStreamFailed(self: *Session) ?f64 {
        if (!self.stream_failed.swap(false, .acq_rel)) return null;
        return @bitCast(self.fail_pos_bits.load(.acquire));
    }

    fn failStream(self: *Session, pos: f64) void {
        self.fail_pos_bits.store(@bitCast(@max(0, pos)), .release);
        self.stream_failed.store(true, .release);
    }

    pub fn clockSeconds(self: *const Session) f64 {
        return @bitCast(self.clock_bits.load(.acquire));
    }

    pub fn positionSeconds(self: *const Session) f64 {
        return self.pos_s;
    }

    pub fn durationSeconds(self: *const Session) f64 {
        return @bitCast(self.duration_bits.load(.acquire));
    }

    pub fn isSettling(self: *const Session) bool {
        return self.settle_seek;
    }

    pub fn gpuPresenting(self: *const Session) bool {
        return self.gpu_active.load(.acquire);
    }

    fn settled(self: *const Session, dec: *const VideoDecoder) bool {
        return self.shown_gen.load(.acquire) == dec.gen.load(.monotonic);
    }

    pub fn isBuffering(self: *const Session) bool {
        return self.buffering.load(.monotonic);
    }

    fn audioSource(self: *const Session) []const u8 {
        return self.audio_url_owned orelse self.path_owned;
    }

    fn finishStart(self: *Session, dec: *VideoDecoder, st: StartState) void {
        self.start_state.store(st, .release);
        dec.wake.notify();
    }

    fn applyEvents(self: *Session, ev: anytype) void {
        if (ev.pos_s) |p| self.clock_bits.store(@bitCast(p), .release);
        if (ev.duration_s) |d| self.duration_bits.store(@bitCast(d), .release);
        if (ev.buffering) |b| self.buffering.store(b, .monotonic);
    }

    /// Fino al primo frame: lo rende nello slot 0 alla taglia nativa (limitata a
    /// `max_dim`) e segnala `start`. false se la sorgente non va.
    fn mpvFirstFrame(self: *Session, dec: *VideoDecoder, m: *mpv_video.MpvVideo, ew: *Wake, scratch: *std.ArrayList(u8)) bool {
        const t0 = monotonicNs();
        var loaded = false;
        // mpv ha già un frame (dovuto e reso): manca solo la taglia per il poster.
        var shown = false;
        var any_due = false;
        while (true) {
            const snap = ew.prepare();
            if (dec.stop.load(.monotonic)) {
                self.finishStart(dec, .failed);
                return false;
            }
            const ev = m.pollEvents();
            self.applyEvents(ev);
            if (ev.failed or (ev.ended and !loaded)) {
                self.finishStart(dec, if (loaded) .failed else .open_failed);
                return false;
            }
            if (ev.file_loaded) {
                trace("mpv file-loaded", .{});
                loaded = true;
            }
            if (ev.playback_restart) trace("mpv playback-restart", .{});
            // Partita (in pausa) senza traccia video: un audio, magari con
            // copertina (`audio-display=no`). Ci pensa il visualizzatore audio.
            if (ev.playback_restart and loaded and !m.hasVideo()) {
                self.finishStart(dec, .no_video);
                return false;
            }
            // Il flag "frame dovuto" va letto a ogni risveglio e il frame reso
            // subito: se resta lì, mpv aspetta 200 ms prima di proseguire. La
            // taglia (`dwidth`) mpv la notifica solo DOPO averlo mostrato: se
            // ancora non c'è, si rende alla taglia di ripiego e si ridisegna
            // (lo stesso frame, mpv lo consente) appena arriva.
            var ready = false;
            if (m.frameDue()) {
                any_due = true;
                trace("mpv primo frame dovuto", .{});
                if (m.displaySize() == null) {
                    m.renderDiscard(FALLBACK_W, FALLBACK_H);
                    shown = true;
                } else ready = true;
            }
            if (shown and m.displaySize() != null) ready = true;
            if (ready) {
                if (m.displaySize()) |disp| {
                    const sz = mpv_video.MpvVideo.fitSize(disp, 0, 0, @intCast(dec.max_dim));
                    if (m.renderReadback(scratch, dec.gpa, sz[0], sz[1]) catch null) |fr| {
                        trace("mpv primo frame reso", .{});
                        if (dec.storeSlot(0, scratch.items, fr.width, fr.height, fr.pts_s, 0)) {
                            dec.tail.store(1, .release);
                            const fps = m.frameRate();
                            dec.frame_rate = if (fps > 0) fps else 30.0;
                            dec.src_w = disp[0];
                            dec.src_h = disp[1];
                            const hw = m.hwdec();
                            vd.logSession("mpv", if (hw.len == 0) "no" else hw, true, dec.frame_rate, self.durationSeconds());
                            self.finishStart(dec, .ok);
                            return true;
                        }
                    }
                }
            }
            // Ripartita con una traccia video ma senza averne mai dato un frame
            // (letto qui, dopo `frameDue` di questo giro): mpv ha il video già a
            // fine stream (seek/partenza su un TS senza indice, troncato o
            // corrotto) e in pausa ci resterebbe: si fallisce subito, come per
            // una sorgente illeggibile, invece di aspettare il limite di 20 s.
            // Su 91 aperture normali (6 formati) il frame arriva sempre prima.
            if (ev.playback_restart and loaded and m.hasVideo() and !any_due) {
                std.log.warn("zuer video: mpv è ripartito senza un frame video (stream non decodificabile da questa posizione)", .{});
                self.finishStart(dec, .failed);
                return false;
            }
            const elapsed: u64 = @intCast(monotonicNs() - t0);
            if (elapsed >= MPV_FIRST_FRAME_TIMEOUT_NS) {
                std.log.warn("zuer video: mpv senza primo frame dopo {d} s", .{MPV_FIRST_FRAME_TIMEOUT_NS / std.time.ns_per_s});
                self.finishStart(dec, .failed);
                return false;
            }
            ew.wait(snap, MPV_FIRST_FRAME_TIMEOUT_NS - elapsed);
        }
    }

    /// Regime: dorme su `ew`; a ogni risveglio applica i comandi, svuota gli
    /// eventi di mpv e, se mpv ha un frame dovuto, lo rende. In pausa mpv non
    /// produce frame né eventi: il thread resta fermo finché non arriva un comando.
    fn mpvLoop(self: *Session, dec: *VideoDecoder, m: *mpv_video.MpvVideo, ew: *Wake) void {
        var prod_gen: u32 = dec.gen.load(.monotonic);
        // La sorgente parte in pausa (poster): il primo giro applica lo stato voluto.
        var applied_pause = true;
        // Un frame è stato dovuto dall'ultimo playback_restart (il primo è già reso).
        var due_since_restart = true;
        // Dopo un seek mpv rende ancora frame della posizione vecchia finché non
        // annuncia `playback_restart`: quelli non vanno presentati (era il frame
        // "sbagliato" mostrato subito dopo un seek all'indietro).
        var awaiting_restart = false;
        // Un frame da pubblicare (nuovo, o lo stesso a una taglia nuova) in attesa
        // di seek finito o di uno slot libero.
        var dirty = false;
        var last_w: u32 = 0;
        var last_h: u32 = 0;
        var slot_wait = false;
        const tracing = std.c.getenv("ZUER_TRACE") != null;
        var report_at = monotonicNs() + 10 * std.time.ns_per_s;
        // Rete caduta o URL scaduto: mpv NON chiude il file. Finito ciò che ha in
        // cache lo prende per la fine e, col loop acceso, ricomincia da capo —
        // all'infinito, sul pezzo scaricato (misurato con mpv 0.42: 1,5 s ripetuti).
        // Lo si riconosce così: ripartenza che non abbiamo chiesto noi, con la
        // posizione tornata indietro da un punto lontano dalla fine. `peak_pos` è
        // il punto più avanti raggiunto dall'ultima ripartenza: alla ripartenza
        // `m.pos` è in genere già quella nuova (mpv aggiorna prima la posizione).
        // «Non chiesta» non basta guardarla su `awaiting_restart`: due seek mandati
        // uno dietro l'altro danno due ripartenze, e la seconda arriva a flag già
        // spento. Dopo un nostro seek, per `seek_quiet_ns` nessuna ripartenza conta.
        const net = std.mem.indexOf(u8, self.path_owned, "://") != null;
        var peak_pos: f64 = m.pos;
        var last_seek_ns: i64 = 0;
        while (true) {
            const snap = ew.prepare();
            if (dec.stop.load(.monotonic)) break;
            if (tracing and monotonicNs() >= report_at) {
                report_at += 10 * std.time.ns_per_s;
                traceState(self, m);
            }

            // Prima il seek, poi la ripresa: arrivati insieme, mpv non suona
            // nemmeno un istante dalla posizione vecchia.
            const sk = dec.seek_ms.swap(-1, .monotonic);
            if (sk >= 0) {
                trace("mpv seek {d} ms", .{sk});
                m.seek(@as(f64, @floatFromInt(sk)) / 1000.0);
                prod_gen = dec.gen.load(.monotonic);
                awaiting_restart = true;
                last_seek_ns = monotonicNs();
            }
            // La tonalità prima della ripresa: un cambio arrivato con lei vale già.
            m.setPitch(self.pitch_req.load(.monotonic));
            const want_pause = self.pause_req.load(.monotonic);
            if (want_pause != applied_pause) {
                m.setPaused(want_pause);
                applied_pause = want_pause;
            }
            const ev = m.pollEvents();
            self.applyEvents(ev);
            // La sorgente non c'è più: mpv ha chiuso il file (errore, o fine senza
            // loop). Prima questi eventi si leggevano solo fino al primo frame: a
            // regime la sessione restava sull'ultimo fotogramma col clock fermo.
            if (ev.failed or ev.ended) {
                std.log.warn("zuer video: la sorgente si è interrotta a {d:.1} s ({s})", .{ peak_pos, if (ev.failed) "errore" else "fine" });
                self.failStream(peak_pos);
                break;
            }
            if (ev.playback_restart) {
                trace("mpv restart: {d:.2} -> {d:.2} s, chiesto={}", .{ peak_pos, m.pos, awaiting_restart });
                const dur = self.durationSeconds();
                const quiet = last_seek_ns == 0 or monotonicNs() - last_seek_ns > seek_quiet_ns;
                if (net and !awaiting_restart and quiet and due_since_restart and dur > 0 and
                    peak_pos < dur - prematureMargin(dur) and m.pos < peak_pos - 0.5)
                {
                    std.log.warn("zuer video: lo stream è ricominciato da capo a {d:.1} s di {d:.1}: sorgente caduta", .{ peak_pos, dur });
                    self.failStream(peak_pos);
                    break;
                }
                peak_pos = m.pos;
            } else peak_pos = @max(peak_pos, m.pos);
            // Contesto GL perso (reset della GPU): le sue risorse non valgono più
            // nulla. Fine della sessione su questo motore; il proprietario la rifà
            // su un motore nuovo alla stessa posizione.
            if (m.gpuLost()) {
                std.log.warn("zuer video: contesto GPU perso (reset del driver), il motore video va rifatto", .{});
                self.engine_lost.store(true, .release);
                break;
            }
            // Il decoder hardware ha ceduto a metà (mpv è passato al software): i
            // pacchetti dal keyframe in poi li hanno consumati i tentativi falliti,
            // e il software, partito a metà GOP, non mostra nulla fino al keyframe
            // successivo (misurato: 1,2 s con GOP da 1 s, 7 s con GOP da 5 s). Un
            // seek esatto alla posizione corrente lo fa ripartire dal keyframe.
            if (ev.hw_to_sw and !awaiting_restart) {
                std.log.info("zuer video: decodifica hardware fallita, mpv passa al software; riparto dal keyframe a {d:.2} s", .{m.pos});
                m.seek(m.pos);
                awaiting_restart = true;
                last_seek_ns = monotonicNs();
            }
            if (ev.playback_restart and awaiting_restart) {
                trace("mpv seek finito", .{});
                awaiting_restart = false;
                dirty = true; // il frame corrente ora è quello della posizione nuova
            }
            // Un frame dovuto va SEMPRE reso subito: il VO di mpv attende il nostro
            // disegno fino a 200 ms prima di andare avanti (log: "render() not
            // being called or stuck"), e intanto audio e video si fermano.
            const due = m.frameDue();
            // Ripartita (loop o seek) senza un frame dal restart precedente: da qui
            // il video non si riposiziona (TS senza indice, troncato: libavformat
            // legge fino in fondo senza dare pacchetti) e col loop mpv rigirerebbe
            // a vuoto al 95% di CPU. Il loop si spegne: mpv si ferma sull'ultimo frame.
            if (ev.playback_restart) {
                if (!due and !due_since_restart and m.hasVideo() and !m.loop_off) {
                    std.log.warn("zuer video: il video non si riposiziona (ripartito senza frame): loop spento per questo file", .{});
                    m.setLoop(false);
                }
                due_since_restart = false;
            }
            if (due) due_since_restart = true;
            if (m.displaySize() == null and due) {
                m.renderDiscard(if (last_w > 0) last_w else FALLBACK_W, if (last_h > 0) last_h else FALLBACK_H);
            } else if (m.displaySize()) |d| {
                const sz = mpv_video.MpvVideo.fitSize(d, dec.target_w.load(.monotonic), dec.target_h.load(.monotonic), @intCast(dec.max_dim));
                if (due) dirty = true;
                if (sz[0] != last_w or sz[1] != last_h) dirty = true; // resize: anche in pausa
                const room = dec.tail.load(.monotonic) - dec.head.load(.acquire) < CAP;
                const gp: GpuPresent = if (dirty and !awaiting_restart) self.presentGpu(dec, m, sz, prod_gen) else .unavailable;
                if (gp == .presented) {
                    dirty = false;
                    last_w = sz[0];
                    last_h = sz[1];
                } else if (gp == .busy) {
                    // Ogni slot è ancora del compositor: il frame dovuto si scarta
                    // (mpv non va fermato) e `dirty` resta — quello corrente va a
                    // schermo appena uno slot si libera. Il rilascio arriva sul thread
                    // della finestra, che non ci sveglia: attesa breve, solo qui.
                    if (due) m.renderDiscard(if (last_w > 0) last_w else sz[0], if (last_h > 0) last_h else sz[1]);
                    if (due) self.gpu_stats.busy_drops += 1;
                    slot_wait = true;
                } else if (dirty and !awaiting_restart and room) {
                    // Lo slot `tail` è del produttore finché non lo pubblica: mpv ci
                    // legge dentro direttamente (una copia CPU in meno per frame).
                    const t = dec.tail.load(.monotonic);
                    if (dec.slotFor(t, sz[0], sz[1])) |dst| {
                        if (m.renderReadbackTo(dst, sz[0], sz[1])) |fr| {
                            const slot = &dec.ring[t % CAP];
                            slot.w = fr.width;
                            slot.h = fr.height;
                            slot.pts_s = fr.pts_s;
                            slot.gen = prod_gen;
                            dec.tail.store(t + 1, .release);
                            self.shown_gen.store(prod_gen, .release);
                        }
                    } else if (due) m.renderDiscard(sz[0], sz[1]);
                    dirty = false;
                    last_w = sz[0];
                    last_h = sz[1];
                } else if (due) {
                    // Seek non ancora chiuso (frame della posizione vecchia) o coda
                    // piena (present indietro): reso e scartato, come un frame perso.
                    if (awaiting_restart) trace("mpv frame durante il seek", .{});
                    if (last_w > 0) m.renderDiscard(last_w, last_h) else m.renderDiscard(sz[0], sz[1]);
                    if (!awaiting_restart) dirty = false;
                }
            }
            const tmo: ?u64 = if (slot_wait) 2 * std.time.ns_per_ms else if (tracing) @intCast(@max(0, report_at - monotonicNs())) else null;
            ew.wait(snap, tmo);
            slot_wait = false;
        }
    }

    /// Percorso GPU: rende nel primo dmabuf libero e lo passa al presenter.
    /// `unavailable` se non c'è presenter o il percorso non va (da lì readback).
    fn presentGpu(self: *Session, dec: *VideoDecoder, m: *mpv_video.MpvVideo, sz: [2]u32, prod_gen: u32) GpuPresent {
        const p = self.presenter orelse return .unavailable;
        if (m.gpuDisabled()) return .unavailable;
        // Raggio in pixel del buffer: il piano è scalato da `sz` al rettangolo target.
        const tw = dec.target_w.load(.monotonic);
        const corner_win: f32 = @bitCast(self.corner_bits.load(.monotonic));
        const corner = if (tw > 0) corner_win * @as(f32, @floatFromInt(sz[0])) / @as(f32, @floatFromInt(tw)) else 0;
        const alpha_ok = p.supports(p.ctx, mpv_video.drm_abgr8888, mpv_video.drm_mod_linear);
        const g = switch (m.renderGpu(sz[0], sz[1], alpha_ok, corner, p.ctx, p.slot_free)) {
            .frame => |f| f,
            .busy => return .busy,
            .unavailable => return .unavailable,
        };
        const frame: GpuFrame = .{ .slot = g.slot, .fd = g.fd, .width = g.width, .height = g.height, .stride = g.stride, .fourcc = g.fourcc, .modifier = g.modifier };
        if (!p.present(p.ctx, &frame)) {
            std.log.warn("zuer video: il compositor non accetta il piano dmabuf (formato non annunciato, import rifiutato o niente linux-dmabuf), readback CPU", .{});
            m.disableGpu();
            if (self.gpu_active.swap(false, .acq_rel)) p.hide(p.ctx);
            return .unavailable;
        }
        if (!self.gpu_active.swap(true, .acq_rel)) logGpu(m);
        self.gpu_stats.tick(monotonicNs());
        self.shown_gen.store(prod_gen, .release);
        return .presented;
    }
};

/// Apre una sessione mpv: un motore (dal pool o nuovo) apre la sorgente e rende
/// il primo frame nello slot 0; qui si aspetta solo l'esito (sveglia, niente polling).
pub fn start(path_z: [*:0]const u8, gpa: std.mem.Allocator, max_dim: usize, opts: VideoDecoder.StartOptions) !VideoDecoder.StartResult {
    const self = try gpa.create(VideoDecoder);
    self.* = .{
        .gpa = gpa,
        .max_dim = max_dim,
        .engine = .{ .mpv = .{
            .start_s = opts.start_s,
            .presenter = presenter_global,
            .pause_req = .init(opts.paused),
            .pitch_req = .init(opts.pitch),
        } },
    };
    const es = &self.engine.mpv;
    var attached = false;
    defer if (!attached) self.freeMemory();
    es.path_owned = try gpa.dupeSentinel(u8, std.mem.span(path_z), 0);
    if (opts.audio_url) |u| {
        // Stesso URL di video e audio = formato muxed: niente traccia a parte.
        if (!std.mem.eql(u8, u, std.mem.span(path_z))) es.audio_url_owned = try gpa.dupeSentinel(u8, u, 0);
    }
    if (MpvEngine.unavailable.load(.acquire)) return error.MpvUnavailable;
    const eng = try MpvEngine.acquire(gpa);
    es.engine = eng;
    self.cmd_wake = &eng.wake;
    eng.attach(self);
    attached = true;

    while (true) {
        const snap = self.wake.prepare();
        if (es.start_state.load(.acquire) != .pending) break;
        self.wake.wait(snap, null);
    }
    const st = es.start_state.load(.acquire);
    if (st != .ok) {
        self.stopAndDestroy();
        return switch (st) {
            .no_video => error.NoVideoStream,
            .open_failed => error.MpvOpenFailed,
            else => error.MpvStartFailed,
        };
    }
    // Lo slot 0 è del consumatore finché `head` non lo supera: il motore non
    // lo riscrive, la copia qui è sicura.
    const s0 = &self.ring[0];
    const need = @as(usize, s0.w) * s0.h * 4;
    const poster = gpa.alignedAlloc(u8, .@"4", need) catch |e| {
        self.stopAndDestroy();
        return e;
    };
    @memcpy(poster, s0.pixels[0..need]);
    es.pos_s = s0.pts_s;
    return .{ .dec = self, .rgba = poster, .w = s0.w, .h = s0.h, .pts_s = s0.pts_s };
}

/// Il motore mpv: un thread che possiede contesto EGL, istanza mpv e render
/// context (con i suoi shader già compilati) e serve una sessione alla volta.
/// Finita una sessione torna nel pool (uno inattivo al più): il video successivo
/// parte con `loadfile` invece di ricreare tutto. Inattivo per `ENGINE_IDLE_NS`
/// si ritira da solo; chi acquisisce o `shutdownEngines` ne fa il join.
const MpvEngine = struct {
    gpa: std.mem.Allocator,
    thread: ?std.Thread = null,
    /// Sveglia del thread: callback di mpv (eventi, frame) e comandi della sessione.
    wake: Wake = .{},
    session: std.atomic.Value(?*VideoDecoder) = .init(null),
    /// Quante sessioni sono state attaccate (sotto `pool_lock`): a fine servizio il
    /// motore toglie la sessione solo se nessuna è arrivata nel frattempo. Il
    /// puntatore non basta: la sessione liberata può tornare allo stesso indirizzo.
    attach_seq: u64 = 0,
    quit: std.atomic.Value(bool) = .init(false),
    /// Il thread è uscito (init fallita o ritiro): va solo joinato.
    dead: std.atomic.Value(bool) = .init(false),

    /// L'init è fallita una volta (niente libmpv, niente Wayland, EGL): è
    /// l'ambiente, non la sorgente — le aperture successive vanno dritte a FFmpeg.
    var unavailable: std.atomic.Value(bool) = .init(false);
    var pool_lock: std.atomic.Mutex = .unlocked;
    var idle: ?*MpvEngine = null;
    /// Motori usciti da soli (ritiro per inattività) in attesa di join.
    var exited: [4]?*MpvEngine = @splat(null);

    fn lockPool() void {
        while (!pool_lock.tryLock()) std.Thread.yield() catch {};
    }

    fn acquire(gpa: std.mem.Allocator) !*MpvEngine {
        reapExited();
        lockPool();
        const e = idle;
        idle = null;
        pool_lock.unlock();
        if (e) |eng| {
            trace("motore mpv riusato", .{});
            return eng;
        }
        const eng = try gpa.create(MpvEngine);
        eng.* = .{ .gpa = gpa };
        eng.thread = std.Thread.spawn(.{}, run, .{eng}) catch |err| {
            gpa.destroy(eng);
            return err;
        };
        return eng;
    }

    /// Restituisce il motore: nel pool se è vivo e il posto è libero. Altrimenti
    /// si ritira da solo (come per inattività) e lo joina chi acquisisce dopo o
    /// `shutdownEngines`: chi chiude una sessione non aspetta lo scaricamento della
    /// sorgente né la distruzione di mpv. Solo se la lista dei ritirati è piena, join.
    fn release(eng: *MpvEngine) void {
        if (!eng.dead.load(.acquire)) {
            lockPool();
            var retired = false;
            const keep = idle == null;
            if (keep) {
                idle = eng;
            } else for (&exited) |*x| if (x.* == null) {
                x.* = eng;
                retired = true;
                break;
            };
            pool_lock.unlock();
            if (keep) {
                eng.wake.notify(); // riparte il conto dell'inattività
                return;
            }
            if (retired) {
                eng.quit.store(true, .release);
                eng.wake.notify();
                return;
            }
        }
        eng.shutdown();
    }

    fn shutdown(eng: *MpvEngine) void {
        eng.quit.store(true, .release);
        eng.wake.notify();
        if (eng.thread) |t| t.join();
        eng.gpa.destroy(eng);
    }

    fn reapExited() void {
        lockPool();
        var list = exited;
        exited = @splat(null);
        pool_lock.unlock();
        for (list) |maybe| if (maybe) |eng| {
            if (eng.thread) |t| t.join();
            eng.gpa.destroy(eng);
        };
        _ = &list;
    }

    /// Mette nel pool un motore pronto se non ce n'è uno inattivo: chi sta per
    /// aprire un video (es. lo stream YouTube mentre yt-dlp risolve) trova EGL,
    /// mpv e shader già inizializzati. Non joina nulla (lo fa `acquire`): si può
    /// chiamare da un thread che tiene altri lock. Inutilizzato, si ritira dopo
    /// `ENGINE_IDLE_NS` come ogni motore inattivo.
    fn prewarm(gpa: std.mem.Allocator) void {
        if (unavailable.load(.acquire)) return;
        lockPool();
        const have = idle != null;
        pool_lock.unlock();
        if (have) return;
        const eng = gpa.create(MpvEngine) catch return;
        eng.* = .{ .gpa = gpa };
        eng.thread = std.Thread.spawn(.{}, run, .{eng}) catch {
            gpa.destroy(eng);
            return;
        };
        trace("motore mpv: preavvio", .{});
        lockPool();
        const keep = idle == null;
        if (keep) idle = eng;
        pool_lock.unlock();
        // Un altro preavvio (o un rilascio) ha riempito il posto nel frattempo.
        if (!keep) {
            eng.quit.store(true, .release);
            eng.wake.notify();
            lockPool();
            var parked = false;
            for (&exited) |*x| if (x.* == null) {
                x.* = eng;
                parked = true;
                break;
            };
            pool_lock.unlock();
            if (!parked) eng.shutdown();
        }
    }

    fn attach(eng: *MpvEngine, s: *VideoDecoder) void {
        lockPool();
        eng.attach_seq +%= 1;
        eng.session.store(s, .release);
        pool_lock.unlock();
        eng.wake.notify();
    }

    fn run(eng: *MpvEngine) void {
        trace("motore mpv: avvio", .{});
        var mv = mpv_video.MpvVideo.init(.{
            .wake_ctx = &eng.wake,
            .wake_fn = Wake.notifyC,
        }) catch |e| {
            std.log.warn("zuer video: init mpv fallita ({s}), da qui decoder FFmpeg", .{@errorName(e)});
            unavailable.store(true, .release);
            eng.dead.store(true, .release);
            // La sessione che l'ha chiesto (se c'è già, o appena arriva) fallisce.
            while (!eng.quit.load(.acquire)) {
                const snap = eng.wake.prepare();
                if (eng.session.swap(null, .acq_rel)) |s| {
                    const es = &s.engine.mpv;
                    es.finishStart(s, .failed);
                    es.engine_done.set();
                }
                eng.wake.wait(snap, null);
            }
            return;
        };
        // Teardown sullo stesso thread di init: il contesto EGL è corrente qui.
        defer mv.deinit();
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(eng.gpa);
        trace("motore mpv: pronto", .{});

        var idle_since = monotonicNs();
        // Dopo una sessione, alla prima pausa senza sessioni in attesa: `trimHeap`.
        var trim_pending = false;
        while (true) {
            const snap = eng.wake.prepare();
            if (eng.quit.load(.acquire)) break;
            lockPool();
            const cur = eng.session.load(.acquire);
            const seq = eng.attach_seq;
            pool_lock.unlock();
            if (cur) |s| {
                eng.serve(&mv, s, seq, &scratch);
                idle_since = monotonicNs();
                trim_pending = true;
                continue;
            }
            if (trim_pending) {
                // Qui nessuno aspetta il motore (3–20 ms misurati): chi apre un
                // video subito dopo non paga il trim.
                trim_pending = false;
                trimHeap();
                continue; // una sessione può essere arrivata nel frattempo
            }
            // Inattivo: niente da fare finché non arriva una sessione o il ritiro.
            _ = mv.pollEvents();
            if (mv.frameDue()) mv.renderDiscard(@max(1, @as(u32, @intCast(mv.fbo_w))), @max(1, @as(u32, @intCast(mv.fbo_h))));
            const idle_ns: u64 = @intCast(monotonicNs() - idle_since);
            if (idle_ns >= ENGINE_IDLE_NS) {
                lockPool();
                const mine = idle == eng;
                var slot: ?usize = null;
                if (mine) {
                    for (exited, 0..) |x, i| if (x == null) {
                        slot = i;
                        break;
                    };
                    if (slot) |i| {
                        idle = null;
                        exited[i] = eng;
                    }
                }
                pool_lock.unlock();
                if (mine and slot != null) {
                    trace("motore mpv: ritirato per inattività", .{});
                    eng.dead.store(true, .release);
                    break;
                }
                idle_since = monotonicNs();
                continue;
            }
            eng.wake.wait(snap, ENGINE_IDLE_NS - idle_ns);
        }
    }

    /// Una sessione dall'apertura alla fine; poi la lascia e scarica la sorgente.
    fn serve(eng: *MpvEngine, m: *mpv_video.MpvVideo, s: *VideoDecoder, seq: u64, scratch: *std.ArrayList(u8)) void {
        const es = &s.engine.mpv;
        m.audio_url = es.audio_url_owned;
        // Prima di caricare: l'audio che mpv precarica passa già dal filtro giusto.
        m.setPitch(es.pitch_req.load(.monotonic));
        if (!m.loadFile(es.path_owned, true, es.start_s)) {
            // mpv ha rifiutato il comando: nessun evento in arrivo, si ripiega subito.
            std.log.warn("zuer video: mpv ha rifiutato loadfile", .{});
            es.finishStart(s, .failed);
        } else if (es.mpvFirstFrame(s, m, &eng.wake, scratch)) es.mpvLoop(s, m, &eng.wake);
        // Contesto perso: questo motore non serve più nessuno (`release` lo distrugge).
        if (es.engine_lost.load(.acquire)) eng.dead.store(true, .release);
        logEnd(es, m);
        m.stopPlayback();
        m.audio_url = null;
        // La sessione è libera da qui: il ciclo è finito, il motore non presenta
        // più frame e non tocca più `s` (chi chiude la libera appena lo vede). Lo
        // scaricamento sotto resta del motore: gli eventi di questo file finiscono
        // prima che serva la sessione successiva, e dal pool il motore va a chi lo
        // chiede solo dopo (chi apre aspetta, chi chiude no).
        const done = &es.engine_done;
        done.set();
        // Si aspetta l'END_FILE solo se il file non è già finito: dopo un errore
        // d'apertura o una fine naturale mpv non ne manda un altro, e qui si
        // restava 1 s ad aspettarlo (misurato: 1000 ms su file vuoti/illeggibili).
        // Il limite resta per un mpv che non risponde, e lo dice.
        const t0 = monotonicNs();
        while (m.file_active) {
            const snap = eng.wake.prepare();
            _ = m.pollEvents();
            if (!m.lost and m.frameDue()) m.renderDiscard(@max(1, @as(u32, @intCast(m.fbo_w))), @max(1, @as(u32, @intCast(m.fbo_h))));
            if (!m.file_active) break;
            const el: u64 = @intCast(monotonicNs() - t0);
            if (el >= std.time.ns_per_s) {
                std.log.warn("zuer video: mpv non ha chiuso il file entro 1 s", .{});
                m.file_active = false;
                break;
            }
            eng.wake.wait(snap, std.time.ns_per_s - el);
        }
        trace("mpv stop in {d:.1} ms", .{@as(f64, @floatFromInt(monotonicNs() - t0)) / 1e6});
        // Solo se è ancora lei: dal pool il motore può già avere una sessione nuova.
        lockPool();
        if (eng.attach_seq == seq) eng.session.store(null, .release);
        pool_lock.unlock();
    }
};

/// Prepara un motore mpv inattivo nel pool, se manca (vedi `MpvEngine.prewarm`).
pub fn prewarmEngine(gpa: std.mem.Allocator) void {
    if (std.c.getenv("ZUER_NO_MPV") != null) return;
    MpvEngine.prewarm(gpa);
}

/// Chiude il motore mpv inattivo (e quelli già ritirati), sul loro thread: per
/// l'uscita ordinata dell'app e per i test che contano fd e thread.
pub fn shutdownEngines() void {
    MpvEngine.reapExited();
    MpvEngine.lockPool();
    const e = MpvEngine.idle;
    MpvEngine.idle = null;
    MpvEngine.pool_lock.unlock();
    if (e) |eng| eng.shutdown();
}

/// Restituisce al sistema la memoria già liberata che glibc tiene nelle arene.
/// Una sessione video alloca e libera parecchio da molti thread (demuxer, decoder,
/// cache di mpv): glibc conserva quelle pagine e l'RSS si assestava ~120 MB sopra
/// la memoria in uso (misurato con malloc_stats su 1000 cambi di file). Gira sul
/// thread del motore quando resta senza sessioni, fuori dal percorso della GUI e
/// dell'apertura successiva.
fn trimHeap() void {
    if (comptime builtin.os.tag != .linux or builtin.abi.isMusl() or !builtin.link_libc) return;
    const t0 = monotonicNs();
    _ = malloc_trim(0);
    trace("malloc_trim in {d:.1} ms", .{@as(f64, @floatFromInt(monotonicNs() - t0)) / 1e6});
}

extern "c" fn malloc_trim(pad: usize) c_int;

fn prematureMargin(dur: f64) f64 {
    return @max(3.0, dur * 0.02);
}

/// Fine sessione: frame a schermo e persi, pacing dei present, scarto A/V.
fn logEnd(s: *const Session, m: anytype) void {
    const g = s.gpu_stats;
    const mean = if (g.n > 0) g.sum_ms / @as(f64, @floatFromInt(g.n)) else 0;
    const sd = if (g.n > 1) @sqrt(@max(0, g.sumsq_ms / @as(f64, @floatFromInt(g.n)) - mean * mean)) else 0;
    std.log.info("zuer video: fine sessione: dmabuf frame={d} persi_slot_occupati={d} intervallo_ms media={d:.2} dev={d:.2} max={d:.1}; mpv drop={d} vo_ritardati={d} avsync_max_ms={d:.1}", .{
        g.frames, g.busy_drops, mean, sd, g.max_ms, m.drops, m.delayed, m.avsync_max * 1000,
    });
}

/// Ogni 10 s con ZUER_TRACE: dove si è, scarto A/V massimo nell'intervallo,
/// contatori di mpv e dei present. Per seguire le prove lunghe (clock, drop).
fn traceState(s: *const Session, m: *mpv_video.MpvVideo) void {
    trace("stato: pos={d:.1} avsync_max_10s_ms={d:.1} mpv drop={d} vo_ritardati={d} dmabuf frame={d} persi={d}", .{
        m.pos, m.avsync_win * 1000, m.drops, m.delayed, s.gpu_stats.frames, s.gpu_stats.busy_drops,
    });
    m.avsync_win = 0;
}

fn logGpu(m: anytype) void {
    const hw = m.hwdec();
    // `*-copy`: il decoder hw riporta i frame in RAM e mpv li ricarica (succede se
    // il compositor gira su una GPU senza VA-API: decodifica sull'altra, con copia).
    const copy = std.mem.endsWith(u8, hw, "-copy");
    std.log.info("zuer video: piano dmabuf attivo (hwdec={s}, XBGR8888 LINEAR, {s})", .{
        if (hw.len == 0) "no" else hw,
        if (copy) "decodifica con copia in RAM, presentazione senza copie" else "nessuna copia CPU per frame",
    });
}

/// Diagnostica a tempo (ZUER_TRACE=1): fasi di apertura e seek del motore.
fn trace(comptime fmt: []const u8, args: anytype) void {
    if (std.c.getenv("ZUER_TRACE") == null) return;
    const ms = @as(f64, @floatFromInt(@mod(monotonicNs(), 100 * std.time.ns_per_s))) / 1e6;
    std.debug.print("[trace {d:.1}] " ++ fmt ++ "\n", .{ms} ++ args);
}

fn monotonicNs() i64 {
    if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
    return 0;
}
