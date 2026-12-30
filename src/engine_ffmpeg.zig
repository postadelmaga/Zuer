//! Motore video basato su FFmpeg (`decoders/player.zig`): ripiego quando manca
//! libmpv o l'init EGL/mpv fallisce, e motore principale su Windows e macOS.
//! Importato solo a livello di TIPO quando `build_options.video` (`-Dffmpeg`) è
//! attivo, così `-Dffmpeg=false` non analizza `player.zig` né `audio_player.zig`.
//!
//! Un thread dedicato per sessione decodifica in anticipo nella coda SPSC di
//! `VideoDecoder` con il `pts` di ogni frame; l'audio che accompagna il video è
//! un `AudioPlayer` di proprietà del motore e funge da clock master in `advance`
//! (correzione verso l'audio, settle post-seek, loop). Alla chiusura l'audio si
//! ferma prima del video e `Player.interrupt()` sblocca eventuali letture di
//! rete prima del `join`.

const std = @import("std");
const builtin = @import("builtin");
const player_mod = @import("decoders/player.zig");
const AudioPlayer = @import("audio_player.zig").AudioPlayer;
const vd = @import("video_decoder.zig");

const VideoDecoder = vd.VideoDecoder;
const CAP = vd.CAP;

/// Pausa dopo un errore di decodifica (packet corrotto) prima di riprovare.
const ERROR_RETRY_MS: u64 = 4;

/// Stato specifico della sessione FFmpeg dentro `VideoDecoder`.
pub const Session = struct {
    player: player_mod.Player,
    thread: ?std.Thread = null,
    /// Riproduzione audio (thread + device) che accompagna il video; null se il
    /// file è muto o l'audio è stato ceduto col tasto `v`. Quando presente E in
    /// avanzamento, è il clock master; `audio_clk_prev` traccia il valore
    /// precedente per capire se sta davvero drenando (device muto → clock fermo
    /// → NON congelare il video).
    audio: ?*AudioPlayer = null,
    /// Copiata all'avvio così il present la legge senza toccare il motore.
    duration_s: f64,
    pos_s: f64 = 0,
    playing: bool = false,
    audio_clk_prev: f64 = -1,
    /// Settle post-seek: finché true `advance` chiama `pickInto` (anche in pausa)
    /// e mostra il PRIMO frame fresco dal target (`force_first`); poi `pos_s`
    /// viene agganciato a quel frame e il campo torna false. Tiene fermo `pos_s`
    /// durante l'attesa così la ripresa non fa un mini fast-forward pari alla latenza.
    settle_seek: bool = false,
    /// Seek iniziale differito al primo `advance` (es. apertura di uno stream da
    /// `start_s > 0.05` o ripartenza da un motore mpv perso). -1 = nessuno.
    pending_seek_s: f64 = -1,
    // Fine stream (FFmpeg): il thread smette di produrre e attende un seek. Il
    // LOOP è guidato dal consumatore (che deve riavvolgere anche l'audio).
    eof: std.atomic.Value(bool) = .init(false),
    /// Epoca (`gen`) in cui il produttore ha visto la fine. `eof` da solo non
    /// basta: fra un `seekAndFlush` e il momento in cui il produttore lo esegue,
    /// può ancora arrivare (o restare) la fine della posizione VECCHIA.
    eof_gen: std.atomic.Value(u32) = .init(0),

    /// Ferma l'audio prima del video, poi interrompe/joina il thread e chiude il `Player`.
    pub fn stop(self: *Session) void {
        if (self.audio) |a| a.stopAndDestroy();
        self.audio = null;
        // Una lettura ferma sulla rete torna subito invece di bloccare il join.
        self.player.interrupt();
        if (self.thread) |t| t.join();
        self.thread = null;
        self.player.deinit();
    }

    pub fn setPitch(self: *Session, semis: i8) void {
        if (self.audio) |a| a.setPitch(semis);
    }

    pub fn setPlaying(self: *Session, playing: bool) void {
        self.playing = playing;
    }

    pub fn seek(self: *Session, dec: *VideoDecoder, seconds: f64) void {
        // 1. Seek richiesto dall'input: svuota la coda del decoder e riposiziona
        // decoder e audio. `audio_clk_prev` a sentinella così la drift riparte pulita.
        // `settle_seek` fa presentare il frame di destinazione anche in pausa.
        dec.seekAndFlush(seconds);
        if (self.audio) |a| a.seek(seconds);
        self.pos_s = seconds;
        self.audio_clk_prev = -1;
        self.settle_seek = true;
        self.pending_seek_s = -1;
    }

    pub fn advance(
        self: *Session,
        dec: *VideoDecoder,
        dt: f32,
        gpa: std.mem.Allocator,
        rgba: *[]align(4) u8,
        w: *u32,
        h: *u32,
    ) bool {
        if (self.pending_seek_s >= 0) {
            self.seek(dec, self.pending_seek_s);
        }

        // 2. `pos_s` avanza col wall-clock (`dt`) — cadenza regolare, non eredita gli
        // scatti da ~20 ms del clock audio — e, se l'audio DRENA davvero, si corregge
        // verso di esso (clock master): deriva grande (avvio/seek/loop) → snap duro,
        // piccola → nudge impercettibile. Audio fermo o assente → puro wall-clock, così
        // il video non si congela mai per colpa dell'audio.
        var audio_drained = false;
        var audio_pos: f64 = 0;
        if (self.audio) |a| {
            a.setPlaying(self.playing);
            const ac = a.clockSeconds();
            if (ac > self.audio_clk_prev + 0.0005) audio_drained = true;
            self.audio_clk_prev = ac;
            audio_pos = ac;
        }
        // Durante il settle post-seek `pos_s` resta fermo al target finché il frame di
        // destinazione non è pronto (poi vi si aggancia): niente avanzamento wall-clock
        // che si accumulerebbe come fast-forward alla ripresa.
        if (self.playing and !self.settle_seek) {
            self.pos_s += dt;
            if (audio_drained) {
                const threshold: f64 = if (dec.frame_rate > 30.0) 0.035 else 0.065;
                const err = audio_pos - self.pos_s;
                if (@abs(err) > threshold) {
                    self.pos_s = audio_pos;
                } else self.pos_s += err * 0.05;
            }
        }

        // 3. Loop a fine video, coordinato con l'audio: durata nota → `pos_s >= dur_s`;
        // ignota → coda del decoder esaurita a EOF. Riavvolge entrambi e riparte da 0;
        // la coda è vuota, niente da presentare finché il decoder non la ripopola.
        // Terzo caso: dopo un seek lo stream è finito senza un frame all'altezza del
        // punto chiesto (seek negli ultimi istanti, traccia video più corta del
        // container). Il settle non si chiuderebbe mai — `pos_s` fermo sotto `dur_s`,
        // immagine e timeline congelate fino al seek successivo.
        const at_end = (self.duration_s > 0 and self.pos_s >= self.duration_s) or
            (self.duration_s <= 0 and self.playing and self.drained(dec)) or
            (self.settle_seek and self.drained(dec));
        if (at_end) {
            // Il settle finisce qui comunque: se da zero non arrivasse nessun frame
            // (sorgente illeggibile) resterebbe acceso, e ogni tick rifarebbe il seek.
            // Spento, la posizione riparte col tempo e il giro dura quanto il file.
            self.settle_seek = false;
            dec.seekAndFlush(0);
            if (self.audio) |a| a.seek(0);
            self.pos_s = 0;
            self.audio_clk_prev = -1;
            return false;
        }

        // 4. In riproduzione (o durante un settle post-seek) presenta dalla coda il
        // frame più recente con `pts <= pos_s`, scartando i più vecchi. In PAUSA senza
        // settle NON si presenta: si tiene fermo il frame corrente all'istante — così
        // premere spazio ferma davvero il video invece di lasciarlo "recuperare" i
        // frame arretrati che il decoder continua a produrre.
        if (self.playing or self.settle_seek) {
            const picked = dec.pickInto(self.pos_s, self.settle_seek, gpa, rgba, w, h);
            if (picked.presented) {
                if (self.settle_seek) {
                    // Aggancia `pos_s` al frame di destinazione e chiudi il settle: da
                    // qui la riproduzione (se attiva) riparte da questo pts.
                    self.pos_s = @max(self.pos_s, picked.pts_s);
                    self.settle_seek = false;
                }
                return true;
            }
        }
        return false;
    }

    /// Consegna il proprio `AudioPlayer` (già in riproduzione) per passare a
    /// solo-audio senza interrompere il suono.
    pub fn detachAudio(self: *Session) vd.DetachAudio {
        const a = self.audio;
        self.audio = null;
        return .{ .handed = a };
    }

    /// Riprende l'`AudioPlayer` del solo-audio senza interromperlo (riposizionando
    /// solo il video), oppure — se `audio.*` era null, come alla ripartenza dopo
    /// reset GPU — usa l'`AudioPlayer` aperto all'avvio e li riposiziona entrambi.
    pub fn attachAudio(
        self: *Session,
        dec: *VideoDecoder,
        audio: *?*AudioPlayer,
        now_s: f64,
        opened_at: f64,
        pitch: i8,
        playing: bool,
    ) void {
        _ = opened_at;
        if (audio.*) |a| {
            if (self.audio) |old| old.stopAndDestroy();
            self.audio = a;
            audio.* = null;
            a.loop.store(false, .monotonic);
            a.setPitch(pitch);
            a.setPlaying(playing);
            dec.seekAndFlush(now_s);
            self.pos_s = now_s;
            self.audio_clk_prev = -1;
            self.settle_seek = true;
            self.pending_seek_s = -1;
        } else {
            if (self.audio) |a| {
                a.loop.store(false, .monotonic);
                a.setPitch(pitch);
            }
            self.pending_seek_s = now_s;
            self.pos_s = now_s;
        }
        self.playing = playing;
    }

    pub fn clockSeconds(self: *const Session) f64 {
        return if (self.audio) |a| a.clockSeconds() else self.pos_s;
    }

    pub fn positionSeconds(self: *const Session) f64 {
        return self.pos_s;
    }

    pub fn durationSeconds(self: *const Session) f64 {
        return self.duration_s;
    }

    pub fn isSettling(self: *const Session) bool {
        return self.settle_seek;
    }

    pub fn clearEof(self: *Session) void {
        self.eof.store(false, .monotonic);
    }

    /// True quando lo stream è finito e la coda (dei frame ancora validi) è vuota:
    /// `advance` usa questo per il loop quando la durata è ignota o a fine settle.
    fn drained(self: *const Session, dec: *const VideoDecoder) bool {
        if (!self.eof.load(.monotonic)) return false;
        if (self.eof_gen.load(.monotonic) != dec.gen.load(.monotonic)) return false;
        return dec.head.load(.monotonic) == dec.tail.load(.acquire);
    }
};

/// Apre la sorgente con FFmpeg, decodifica il primo frame (poster), apre
/// l'`AudioPlayer` (se `opts.open_audio`), semina lo slot 0 della coda e avvia
/// il thread produttore.
pub fn start(path_z: [*:0]const u8, gpa: std.mem.Allocator, max_dim: usize, opts: VideoDecoder.StartOptions) !VideoDecoder.StartResult {
    var p = try player_mod.Player.open(path_z);
    errdefer p.deinit();
    const frame = (try p.nextFrame(max_dim, gpa, null)) orelse return error.NoFrameDecoded;
    const w: u32 = @intCast(frame.width);
    const h: u32 = @intCast(frame.height);
    const need = @as(usize, w) * h * 4;

    // Allineato a 4: finisce in `static_rgba`, che compose aliasa come []u32.
    const poster = try gpa.alignedAlloc(u8, .@"4", need);
    errdefer gpa.free(poster);
    @memcpy(poster, frame.pixels[0..need]);

    var audio: ?*AudioPlayer = null;
    if (opts.open_audio) {
        if (opts.audio_url) |u| {
            if (!std.mem.eql(u8, u, std.mem.span(path_z))) {
                const aurl_z = try gpa.dupeSentinel(u8, u, 0);
                defer gpa.free(aurl_z);
                // Stessa origine dei tempi del video: sono due container, e ognuno
                // togliendo il proprio inizio sposterebbe l'audio della differenza.
                audio = AudioPlayer.startPausedAt(aurl_z.ptr, gpa, p.origin_s);
            } else {
                audio = AudioPlayer.startPaused(path_z, gpa);
            }
        } else {
            audio = AudioPlayer.startPaused(path_z, gpa);
        }
        // Audio come clock master del video: il loop lo coordina `advance`, non
        // l'auto-loop del thread audio (vedi campo `loop` in AudioPlayer).
        if (audio) |a| {
            a.loop.store(false, .monotonic);
            a.setPitch(opts.pitch);
        }
    }
    // Registrato dopo `errdefer p.deinit()`: in errore l'audio si ferma prima del video.
    errdefer if (audio) |a| a.stopAndDestroy();

    const self = try gpa.create(VideoDecoder);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .max_dim = max_dim,
        .frame_rate = p.frame_rate,
        .src_w = @intCast(@max(p.codec_ctx.*.width, 0)),
        .src_h = @intCast(@max(p.codec_ctx.*.height, 0)),
        .engine = .{
            .ffmpeg = .{
                .player = p,
                .audio = audio,
                .duration_s = p.duration_s,
                .pos_s = frame.pts_s,
                .playing = !opts.paused,
                // FFmpeg apre sempre dall'inizio: la posizione si raggiunge con un seek.
                .pending_seek_s = if (opts.open_audio and opts.start_s > 0.05) opts.start_s else -1,
            },
        },
    };
    self.cmd_wake = &self.wake;
    // Semina il primo frame come slot 0 (gen 0, pubblicato con tail = 1).
    self.ring[0].pixels = try gpa.alignedAlloc(u8, .@"4", need);
    errdefer gpa.free(self.ring[0].pixels);
    self.ring[0].cap = need;
    @memcpy(self.ring[0].pixels, frame.pixels[0..need]);
    self.ring[0].w = w;
    self.ring[0].h = h;
    self.ring[0].pts_s = frame.pts_s;
    self.tail.store(1, .release);

    self.engine.ffmpeg.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    vd.logSession("decoder FFmpeg", "", false, self.frame_rate, self.durationSeconds());
    return .{ .dec = self, .rgba = poster, .w = w, .h = h, .pts_s = frame.pts_s };
}

fn threadMain(dec: *VideoDecoder) void {
    const es = &dec.engine.ffmpeg;
    const pl = &es.player;
    var prod_gen: u32 = dec.gen.load(.monotonic);
    // Soglia post-seek (-1 = nessuna): `seek(BACKWARD)` atterra al keyframe
    // PRECEDENTE il target, quindi i primi frame decodificati sono pre-target.
    // Passata a `nextFrame`, che li scarta INTERNAMENTE a costo quasi zero.
    var prod_skip_until: f64 = -1;
    while (!dec.stop.load(.monotonic)) {
        const sk = dec.seek_ms.swap(-1, .monotonic);
        if (sk >= 0) {
            const target = @as(f64, @floatFromInt(sk)) / 1000.0;
            pl.seek(target);
            es.eof.store(false, .monotonic);
            prod_gen = dec.gen.load(.monotonic); // adotta l'epoca del seek
            prod_skip_until = target;
        }
        // Stream finito, o coda piena (pausa, display più lento del decode):
        // dorme finché un seek, uno stop o uno slot liberato non lo svegliano.
        {
            const snap = dec.wake.prepare();
            if (dec.stop.load(.monotonic) or dec.seek_ms.load(.monotonic) >= 0) continue;
            const full = dec.tail.load(.monotonic) - dec.head.load(.acquire) >= CAP;
            if (es.eof.load(.monotonic) or full) {
                dec.wake.wait(snap, null);
                continue;
            }
        }

        pl.target_w = @intCast(dec.target_w.load(.monotonic));
        pl.target_h = @intCast(dec.target_h.load(.monotonic));
        const maybe = pl.nextFrame(dec.max_dim, dec.gpa, if (prod_skip_until >= 0) prod_skip_until else null) catch {
            // Errore di decode (packet corrotto) ≠ EOF: salta e riprova.
            sleepMs(ERROR_RETRY_MS);
            continue;
        };
        const fr = maybe orelse {
            es.eof_gen.store(prod_gen, .monotonic);
            es.eof.store(true, .monotonic);
            continue;
        };
        // Un seek è arrivato mentre decodificavamo: scarta questo frame.
        if (dec.seek_ms.load(.monotonic) >= 0) continue;
        prod_skip_until = -1;

        const t = dec.tail.load(.monotonic);
        // Lo scratch del player vale solo fino al prossimo nextFrame: copia ora.
        if (!dec.storeSlot(t, fr.pixels, @intCast(fr.width), @intCast(fr.height), fr.pts_s, prod_gen)) {
            sleepMs(ERROR_RETRY_MS); // niente memoria per lo slot: rinuncia a questo frame
            continue;
        }
        dec.tail.store(t + 1, .release);
    }
}

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

fn sleepMs(ms: u64) void {
    if (comptime builtin.os.tag == .windows) {
        Sleep(@intCast(ms));
    } else {
        const req = std.c.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        _ = std.c.nanosleep(&req, null);
    }
}
