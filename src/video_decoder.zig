//! La sessione video: parte comune ai due motori (`engine_mpv.zig` e
//! `engine_ffmpeg.zig`) dietro una `union(enum)` con `switch` esaustivi.
//!
//! Due motori, scelti all'apertura, ciascuno padrone del proprio audio e clock:
//! * **mpv** (`engine_mpv.zig`, Linux, preferito): demux, decodifica (hw quando
//!   c'è), audio, sincronia A/V, seek, loop e rete sono suoi; un `MpvEngine`
//!   (thread + EGL + istanza mpv) sopravvive nel pool fra una sessione e l'altra.
//! * **FFmpeg** (`engine_ffmpeg.zig`, ripiego: niente libmpv, init EGL/mpv
//!   fallita, Windows, macOS): un thread per sessione decodifica in anticipo
//!   nella coda SPSC; possiede l'`AudioPlayer` che accompagna il video e il suo
//!   clock master.
//!
//! Coda SPSC lock-free tra il thread produttore e il present (consumatore): il
//! produttore possiede `tail`, il consumatore `head`; ogni slot è riempito PRIMA
//! di pubblicare `tail` (release) e letto dopo un `tail` acquire. Il seek NON
//! resetta gli indici: bumpando `gen` i frame della posizione vecchia diventano
//! "stale" e `pickInto` li scarta senza presentarli.

const std = @import("std");
const builtin = @import("builtin");
const Wake = @import("wake.zig").Wake;

// Gate a livello di TIPO (non solo runtime) per entrambi i motori:
// Windows, macOS, Android e `-Dmpv=false` non analizzano `engine_mpv.zig` /
// `mpv_video.zig`; `-Dffmpeg=false` non analizza `engine_ffmpeg.zig` / `player.zig`
// né `audio_player.zig`.
const mpv_enabled = builtin.os.tag == .linux and @import("build_options").mpv;
const ffmpeg_enabled = @import("build_options").video;
const engine_mpv = if (mpv_enabled) @import("engine_mpv.zig") else struct {};
const engine_ffmpeg = if (ffmpeg_enabled) @import("engine_ffmpeg.zig") else struct {};
pub const AudioPlayer = if (ffmpeg_enabled) @import("audio_player.zig").AudioPlayer else struct {
    pub fn stopAndDestroy(_: *@This()) void {}
};

/// Slot della coda: buffer RGBA di proprietà, riusato tra i giri (la dimensione
/// dei frame è costante per un dato video: `realloc` scatta al più una volta).
/// Allineato a 4 nel TIPO: `pickInto` SCAMBIA questo buffer con quello del sink
/// (`static_rgba`), quindi i due devono avere lo stesso allineamento o il `free`
/// finale dichiarerebbe un allineamento diverso da quello dell'alloc.
pub const Slot = struct {
    pixels: []align(4) u8 = &.{},
    cap: usize = 0,
    w: u32 = 0,
    h: u32 = 0,
    pts_s: f64 = 0,
    gen: u32 = 0, // epoca di produzione: != gen corrente ⇒ frame pre-seek, da scartare
};

/// Profondità della coda di read-ahead (FFmpeg). ~8 frame ≈ 0,27 s a 30 fps:
/// abbastanza per assorbire il jitter di decode/rete senza tenere in RAM troppi
/// frame (a 1080p RGBA sono ~8 MB l'uno). Con mpv la coda è solo una cassetta:
/// mpv consegna i frame quando sono dovuti, il present prende sempre l'ultimo.
pub const CAP: u64 = 8;

/// Esito di `pickInto`: se ha copiato un nuovo frame nel sink e con quale pts.
pub const Picked = struct { presented: bool = false, pts_s: f64 = 0 };

/// Esito della cessione dell'audio per passare a solo-audio (tasto `v`).
pub const DetachAudio = union(enum) {
    /// Il motore (FFmpeg) ha ceduto il proprio `AudioPlayer` già in riproduzione
    /// (null se la sorgente era muta): nessuno stop, il suono prosegue.
    handed: ?*AudioPlayer,
    /// L'audio vive dentro il motore (mpv): il chiamante riapre questa sorgente
    /// in un `AudioPlayer` (fuori dal lock), poi chiude il decoder.
    reopen_src: []const u8,
};

/// Un frame in un dmabuf, pronto per il compositor (vedi `Presenter`).
pub const GpuFrame = struct { slot: u8, fd: i32, width: u32, height: u32, stride: u32, fourcc: u32, modifier: u64 };

/// Chi mette a schermo i frame GPU: la finestra (`presentDmabuf` su un subsurface,
/// da qualunque thread). `present` false = il compositor non lo supporta (formato
/// non annunciato, niente linux-dmabuf): si ripiega sul readback. `slot_free`:
/// il compositor ha rilasciato lo slot e non è in coda — solo lì si rende.
/// `hide` toglie il piano a fine sessione.
pub const Presenter = struct {
    ctx: *anyopaque,
    present: *const fn (ctx: *anyopaque, frame: *const GpuFrame) bool,
    slot_free: *const fn (ctx: *anyopaque, slot: u8) bool,
    hide: *const fn (ctx: *anyopaque) void,
    /// Il compositor accetta un dmabuf di questo formato e modifier.
    supports: *const fn (ctx: *anyopaque, fourcc: u32, modifier: u64) bool,
};

pub fn setPresenter(p: ?Presenter) void {
    if (comptime mpv_enabled) engine_mpv.setPresenter(p);
}

/// Prepara un motore mpv inattivo nel pool, se manca.
pub fn prewarmEngine(gpa: std.mem.Allocator) void {
    if (comptime mpv_enabled) engine_mpv.prewarmEngine(gpa);
}

/// Chiude il motore mpv inattivo (e quelli già ritirati), sul loro thread: per
/// l'uscita ordinata dell'app e per i test che contano fd e thread.
pub fn shutdownEngines() void {
    if (comptime mpv_enabled) engine_mpv.shutdownEngines();
}

const Engine = union(enum) {
    mpv: if (mpv_enabled) engine_mpv.Session else void,
    ffmpeg: if (ffmpeg_enabled) engine_ffmpeg.Session else void,
};

pub const VideoDecoder = struct {
    gpa: std.mem.Allocator,
    max_dim: usize,
    // Copiato all'avvio così il present lo legge senza toccare il motore.
    frame_rate: f64 = 0,
    /// Risoluzione della sorgente (aspetto applicato), non quella ridotta dei frame
    /// resi: per la scheda informazioni. Scritta prima che `start` ritorni, poi fissa.
    src_w: u32 = 0,
    src_h: u32 = 0,

    /// Sveglia della sessione: il thread FFmpeg ci dorme sopra; con mpv è quella
    /// su cui `start`/`stopAndDestroy` attendono il motore.
    wake: Wake = .{},
    /// Dove vanno i comandi del present (seek, pausa, taglia, slot liberati): la
    /// `wake` del thread che produce — la propria (FFmpeg) o quella del motore.
    cmd_wake: *Wake = undefined,
    ring: [CAP]Slot = @splat(.{}),
    head: std.atomic.Value(u64) = .init(0), // consumatore: prossimo da leggere
    tail: std.atomic.Value(u64) = .init(0), // produttore: prossimo da scrivere

    stop: std.atomic.Value(bool) = .init(false),
    // Taglia di presentazione (fit-rect della finestra) richiesta dal present:
    // il produttore scala i frame direttamente a questa dimensione (0 = ignota).
    target_w: std.atomic.Value(u32) = .init(0),
    target_h: std.atomic.Value(u32) = .init(0),
    // Seek richiesto (ms, -1 = nessuno). Il consumatore bumpa `gen` e lo imposta;
    // il thread riposiziona il motore e adotta la nuova `gen`.
    seek_ms: std.atomic.Value(i64) = .init(-1),
    gen: std.atomic.Value(u32) = .init(0),

    engine: Engine,

    /// Poster (primo frame) + decoder avviato. Il chiamante prende possesso di
    /// `.rgba` (→ `static_rgba`) e del decoder (chiuso da `stopAndDestroy`).
    pub const StartResult = struct { dec: *VideoDecoder, rgba: []align(4) u8, w: u32, h: u32, pts_s: f64 };

    pub const StartOptions = struct {
        /// Traccia audio in un URL separato (stream DASH): usata da entrambi i
        /// motori (mpv con `audio-add`, FFmpeg nel suo `AudioPlayer`).
        audio_url: ?[]const u8 = null,
        /// Posizione di partenza (s): la sessione apre lì, senza un seek dopo
        /// (o con seek iniziale differito per FFmpeg).
        start_s: f64 = 0,
        /// La sessione resta in pausa dopo il primo frame finché `setPlaying(true)`:
        /// chi chiude prima un altro audio non lo sente sovrapporsi (tasto v).
        paused: bool = false,
        /// Tonalità dell'audio (semitoni) già all'apertura: mpv in pausa precarica
        /// l'audio nel buffer d'uscita, e un filtro messo dopo non tocca quel pezzo
        /// (misurato: ~0,2 s alla tonalità vecchia con PipeWire, 1,4 s con `ao=pcm`).
        pitch: i8 = 0,
        /// false solo alla riaccensione col tasto `v` quando un `AudioPlayer` sta
        /// già suonando: se si apre FFmpeg lo adotterà con `attachAudio` senza
        /// aprirne un secondo; mpv apre comunque col proprio audio e lo chiuderà.
        open_audio: bool = true,
    };

    /// Apre la sessione su `path_z` e ne restituisce il poster. mpv se c'è;
    /// altrimenti (motore mpv non disponibile o guasto) FFmpeg; una sorgente che
    /// mpv non apre è `error.OpenFailed` senza secondo tentativo. `error.NoVideoStream`
    /// se mpv ha aperto la sorgente e non ha video (un audio con copertina).
    pub fn start(path_z: [*:0]const u8, gpa: std.mem.Allocator, max_dim: usize, opts: StartOptions) !StartResult {
        if (comptime mpv_enabled) {
            if (std.c.getenv("ZUER_NO_MPV") == null) {
                if (engine_mpv.start(path_z, gpa, max_dim, opts)) |r| return r else |e| switch (e) {
                    error.NoVideoStream => return e,
                    // mpv apre con la stessa libavformat del ripiego: una sorgente che
                    // non si apre (rete giù, 404, file illeggibile) non si aprirebbe
                    // nemmeno lì — ritentare raddoppia solo connessioni e attesa.
                    error.MpvOpenFailed => return error.OpenFailed,
                    error.MpvUnavailable => {}, // già detto una volta, all'init fallita
                    else => std.log.warn("zuer video: mpv non apre la sorgente ({s}), ripiego sul decoder FFmpeg", .{@errorName(e)}),
                }
            }
        }
        if (comptime ffmpeg_enabled) return engine_ffmpeg.start(path_z, gpa, max_dim, opts);
        return error.NoVideo;
    }

    /// Ferma la sessione e ne libera la memoria. FFmpeg: ferma l'audio, poi
    /// ferma e joina il thread e chiude il `Player`. mpv: il motore scarica la
    /// sorgente e lascia la sessione (attesa sulla sveglia), poi torna al pool.
    pub fn stopAndDestroy(self: *VideoDecoder) void {
        self.stop.store(true, .monotonic);
        self.cmd_wake.notify();
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.stop(),
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.stop(),
        }
        self.freeMemory();
    }

    pub fn freeMemory(self: *VideoDecoder) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.deinit(self.gpa),
            .ffmpeg => {},
        }
        for (&self.ring) |*s| if (s.cap > 0) self.gpa.free(s.pixels);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Comunica al produttore la taglia a cui presentare (fit-rect corrente):
    /// i frame successivi arrivano già a quella dimensione, filtrati bene, e il
    /// compositore li copia 1:1 invece di ricampionarli nearest.
    pub fn setTargetSize(self: *VideoDecoder, w: u32, h: u32) void {
        if (self.target_w.load(.monotonic) == w and self.target_h.load(.monotonic) == h) return;
        if (std.c.getenv("ZUER_TRACE") != null) std.debug.print("[trace] video target {d}x{d}\n", .{ w, h });
        self.target_w.store(w, .monotonic);
        self.target_h.store(h, .monotonic);
        self.cmd_wake.notify(); // mpv: in pausa rende di nuovo il frame alla taglia nuova
    }

    /// Raggio degli angoli arrotondati da ritagliare sul piano video, in pixel fisici
    /// della finestra (0 = angoli vivi: schermo intero, o video che non tocca gli
    /// angoli della finestra). Il piano sta sotto la finestra e la sua maschera non
    /// lo ritaglia: lo fa mpv_video sul buffer, scalato alla taglia di render.
    pub fn setCornerRadius(self: *VideoDecoder, px: f32) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.setCornerRadius(px),
            .ffmpeg => {},
        }
    }

    /// Tonalità dell'audio del motore, in semitoni.
    pub fn setPitch(self: *VideoDecoder, semis: i8) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.setPitch(self, semis),
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.setPitch(semis),
        }
    }

    pub fn setPlaying(self: *VideoDecoder, playing: bool) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.setPlaying(self, playing),
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.setPlaying(playing),
        }
    }

    /// Riposiziona la riproduzione (video e audio del motore) a `seconds`.
    pub fn seek(self: *VideoDecoder, seconds: f64) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.seek(self, seconds),
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.seek(self, seconds),
        }
    }

    /// Avanza il clock del motore di `dt` secondi e presenta in `rgba` l'eventuale
    /// nuovo frame. Ritorna true se `rgba` è stato aggiornato.
    pub fn advance(
        self: *VideoDecoder,
        dt: f32,
        gpa: std.mem.Allocator,
        rgba: *[]align(4) u8,
        w: *u32,
        h: *u32,
    ) bool {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.advance(self, dt, gpa, rgba, w, h) else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.advance(self, dt, gpa, rgba, w, h) else unreachable,
        };
    }

    /// Cede l'audio del motore per passare a solo-audio (tasto `v`): FFmpeg
    /// consegna il suo `AudioPlayer` già in corsa; mpv dice quale sorgente riaprire.
    pub fn detachAudio(self: *VideoDecoder) DetachAudio {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.detachAudio() else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.detachAudio() else unreachable,
        };
    }

    /// Riprende l'audio al rientro dal solo-audio (tasto `v`) o alla ripartenza
    /// del motore (reset GPU), allineando il video a `now_s`.
    pub fn attachAudio(
        self: *VideoDecoder,
        audio: *?*AudioPlayer,
        now_s: f64,
        opened_at: f64,
        pitch: i8,
        playing: bool,
    ) void {
        switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.attachAudio(self, audio, now_s, opened_at, pitch, playing),
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.attachAudio(self, audio, now_s, opened_at, pitch, playing),
        }
    }

    /// Il motore mpv ha perso il contesto GPU (reset del driver): la sessione non
    /// produce più frame e va riaperta (`nav.restartLostEngineLocked`).
    pub fn engineLost(self: *const VideoDecoder) bool {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.engineLost() else unreachable,
            .ffmpeg => false,
        };
    }

    /// Una sola volta dopo che lo stream è caduto a regime: la posizione, in
    /// secondi, da cui riaprirlo.
    pub fn takeStreamFailed(self: *VideoDecoder) ?f64 {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.takeStreamFailed() else unreachable,
            .ffmpeg => null,
        };
    }

    /// Posizione viva del clock del motore (per riallineare un audio staccato o
    /// ripartire dopo un reset GPU).
    pub fn clockSeconds(self: *const VideoDecoder) f64 {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.clockSeconds() else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.clockSeconds() else unreachable,
        };
    }

    /// Posizione di riproduzione esposta alla timeline (ferma sul target durante
    /// il settle di un seek).
    pub fn positionSeconds(self: *const VideoDecoder) f64 {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.positionSeconds() else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.positionSeconds() else unreachable,
        };
    }

    /// Durata nota al motore (mpv può saperla solo dopo l'apertura, o mai: live).
    pub fn durationSeconds(self: *const VideoDecoder) f64 {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.durationSeconds() else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.durationSeconds() else unreachable,
        };
    }

    /// Un seek è ancora in assestamento (attesa del primo frame della nuova posizione).
    pub fn isSettling(self: *const VideoDecoder) bool {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.isSettling() else unreachable,
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.isSettling() else unreachable,
        };
    }

    /// I frame vanno a schermo come dmabuf: il present non riceve frame CPU e
    /// compone solo l'overlay (trasparente sul video).
    pub fn gpuPresenting(self: *const VideoDecoder) bool {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.gpuPresenting() else unreachable,
            .ffmpeg => false,
        };
    }

    /// Lo stream di rete sta riempiendo la cache (mpv in pausa per buffering).
    pub fn isBuffering(self: *const VideoDecoder) bool {
        return switch (self.engine) {
            .mpv => |*e| if (comptime mpv_enabled) e.isBuffering() else unreachable,
            .ffmpeg => false,
        };
    }

    /// Riposiziona a `seconds`: bumpa `gen` (i frame in coda della posizione
    /// vecchia diventano stale → scartati da `pickInto`) e delega il seek al
    /// thread. Non tocca gli indici della coda. Uso interno dei motori.
    ///
    /// INVARIANTE: `seekAndFlush` e `pickInto` sono chiamate dallo STESSO thread
    /// consumatore (il present), serializzate dal chiamante sotto
    /// `state.shared.mutex`. È SOLO il consumatore a bumpare `gen`, quindi entro
    /// una `pickInto` la gen è ferma e nessuno slot può avere gen > quella letta.
    pub fn seekAndFlush(self: *VideoDecoder, seconds: f64) void {
        _ = self.gen.fetchAdd(1, .monotonic);
        switch (self.engine) {
            .mpv => {},
            .ffmpeg => |*e| if (comptime ffmpeg_enabled) e.clearEof(),
        }
        self.seek_ms.store(@intFromFloat(@max(0, seconds) * 1000.0), .monotonic);
        self.cmd_wake.notify();
    }

    /// Sceglie il frame più recente con `pts <= up_to_pts`, scartando i più vecchi
    /// (e quelli stale post-seek), e lo cede al sink. `presented=false` se non c'è
    /// (ancora) un frame all'altezza del clock: il present tiene l'ultimo. Uso interno
    /// dei motori.
    ///
    /// `force_first`: usato SUBITO dopo un seek — presenta il primo frame fresco
    /// disponibile ANCHE se il suo pts è > up_to_pts (video in pausa).
    pub fn pickInto(self: *VideoDecoder, up_to_pts: f64, force_first: bool, gpa: std.mem.Allocator, rgba: *[]align(4) u8, w: *u32, h: *u32) Picked {
        _ = gpa;
        const g = self.gen.load(.monotonic);
        const t = self.tail.load(.acquire);
        const hd0 = self.head.load(.monotonic);
        var hd = hd0;

        // Scarta i frame pre-seek (gen diversa): sono sempre in testa.
        while (hd < t and self.ring[hd % CAP].gen != g) hd += 1;
        // Scarta i frame ormai vecchi: finché ce n'è un ALTRO subito dopo ancora
        // <= target, quello in testa è superato.
        if (!force_first) {
            while (t - hd >= 2 and self.ring[(hd + 1) % CAP].pts_s <= up_to_pts) hd += 1;
        }

        var result: Picked = .{};
        if (hd < t and (force_first or self.ring[hd % CAP].pts_s <= up_to_pts)) {
            const s = &self.ring[hd % CAP];
            // Zero-copy: lo slot cede il suo buffer al sink e prende in cambio il
            // vecchio buffer del sink (riusato al prossimo produce).
            const old = rgba.*;
            rgba.* = s.pixels[0..s.cap];
            s.pixels = old;
            s.cap = old.len;
            w.* = s.w;
            h.* = s.h;
            result = .{ .presented = true, .pts_s = s.pts_s };
            hd += 1;
        }
        // Pubblica il nuovo head e, se ha liberato slot, sveglia il produttore
        // (che in coda piena dorme invece di ripassare a intervalli).
        self.head.store(hd, .release);
        if (hd != hd0) self.cmd_wake.notify();
        return result;
    }

    /// Il buffer dello slot di indice assoluto `t`, grande almeno w×h×4 (riallocato
    /// solo se cresce: a taglia costante nessuna allocazione per frame).
    pub fn slotFor(self: *VideoDecoder, t: u64, w: u32, h: u32) ?[]u8 {
        const need = @as(usize, w) * h * 4;
        const slot = &self.ring[t % CAP];
        if (slot.cap < need) {
            const nb = self.gpa.realloc(slot.pixels, need) catch return null;
            slot.pixels = nb;
            slot.cap = need;
        }
        return slot.pixels[0..need];
    }

    /// Copia `pixels` nello slot di indice assoluto `t` (riallocandolo se serve).
    pub fn storeSlot(self: *VideoDecoder, t: u64, pixels: []const u8, w: u32, h: u32, pts_s: f64, gen: u32) bool {
        const need = @as(usize, w) * h * 4;
        const slot = &self.ring[t % CAP];
        if (slot.cap < need) {
            const nb = self.gpa.realloc(slot.pixels, need) catch return false;
            slot.pixels = nb;
            slot.cap = need;
        }
        @memcpy(slot.pixels[0..need], pixels[0..need]);
        slot.w = w;
        slot.h = h;
        slot.pts_s = pts_s;
        slot.gen = gen;
        return true;
    }
};

/// Una riga per sessione: quale motore, quale decodifica hw, dove va l'audio.
pub fn logSession(engine: []const u8, hwdec: []const u8, audio_inside: bool, frame_rate: f64, duration_s: f64) void {
    std.log.info("zuer video: {s}{s}{s}, audio {s}, {d:.0} fps, durata {d:.1} s", .{
        engine,
        if (hwdec.len > 0) " hwdec=" else "",
        hwdec,
        if (audio_inside) "nel motore" else "separato",
        frame_rate,
        duration_s,
    });
}
