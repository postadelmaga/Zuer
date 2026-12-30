//! Player video nativo per zuer-gui: apertura container, avanzamento della
//! riproduzione, decodifica dei frame in `static_rgba` e disegno dei controlli
//! overlay (timeline + play/pausa, stile YouTube).
//!
//! È la controparte a finestra del decoder `media` (poster). Tutta l'interazione
//! con libav vive in `player.zig`, importato qui **solo** quando il player video è
//! abilitato (`build_options.video`); altrimenti è uno stub e ogni funzione reale
//! resta non-analizzata perché gui.zig la chiama solo sotto `if (has_video)`.
//! Il resto del viewer (testo/immagini/mesh) non dipende da questo modulo:
//! `has_video` è così un vero confine di modulo, non solo un flag sparso.

const std = @import("std");
const pathfrag = @import("fragment.zig");
const layout = @import("layout.zig");
const builtin = @import("builtin");
const ui = @import("video_ui.zig");

// Riesporta le primitive di disegno/hit-test estratte in `video_ui.zig` (#66):
// i chiamanti (`gui.zig`, `input.zig`) continuano a raggiungerle via `videomod.*`.
pub const drawOscBackground = ui.drawOscBackground;
pub const drawOscilloscope = ui.drawOscilloscope;
pub const FitRect = ui.FitRect;
pub const videoFitRect = ui.videoFitRect;
pub const controlsBandRows = ui.controlsBandRows;
pub const drawVideoControls = ui.drawVideoControls;
pub const drawSubtitle = ui.drawSubtitle;
pub const VideoHit = ui.VideoHit;
pub const videoControlsHit = ui.videoControlsHit;
pub const videoTimelineFrac = ui.videoTimelineFrac;

// player.zig fa un @cImport degli header libav: importalo solo quando il video è
// attivo, con uno stub minimale altrimenti (vedi il gate `has_video` in gui.zig).
const player_mod = if (@import("build_options").video) @import("decoders/player.zig") else struct {
    pub const Player = struct {
        pub fn deinit(_: *Player) void {}
    };
    pub const Frame = struct {};
};

// Audio del player (thread + device zicro). Solo con video attivo; altrimenti uno
// stub, mai usato (gui chiama il path video sotto `if (has_video)` comptime).
pub const AudioPlayer = if (@import("build_options").video) @import("audio_player.zig").AudioPlayer else struct {};

// Thread di decodifica video + coda di frame (vedi `video_decoder.zig`). Gated
// come AudioPlayer: importa libav solo con il video attivo, stub vuoto altrimenti
// (usato solo dentro i rami `has_video`, comptime-eliminati quando il video è off).
pub const VideoDecoder = if (@import("build_options").video) @import("video_decoder.zig").VideoDecoder else struct {};

// Synth MIDI (TinySoundFont, vendorizzato): non dipende da libav, ma il player che
// lo mostra (oscilloscopio + controlli) è questo, raggiunto solo con `has_video`.
const MidiPlayer = @import("midi_player.zig").MidiPlayer;

/// Frame video decodificato al massimo a questa dimensione per lato (limita memoria
/// e tempo di rasterizzazione: i 4K si riscalano a 1920 sul lato lungo).
const video_max_dim: usize = 1920;

/// Stato del player video nativo (libav). Il *thread di decodifica* (`decoder`)
/// è l'unico a toccare il `Player`; il present e il thread finestra comunicano
/// solo via la coda del decoder e via flag sotto `mutex` (play/pausa, `seek_to`,
/// attività del mouse per l'auto-hide dei controlli).
pub const VideoState = struct {
    // Decodifica su thread dedicato con coda di read-ahead. Il present sceglie
    // dalla coda il frame all'altezza del clock audio (`advanceVideo`), invece
    // di decodificare inline: uno stallo di rete non congela più il present e il
    // video si riaggancia all'audio scartando i frame in ritardo.
    decoder: ?*VideoDecoder = null,
    playing: bool = true,
    pos_s: f64 = 0, // posizione di riproduzione corrente (secondi)
    dur_s: f64 = 0, // durata totale (0 se ignota)
    // Controlli overlay (stile YouTube): `controls` = alpha di fade (0..1),
    // `idle_s` = secondi dall'ultimo movimento del mouse (guida l'auto-hide).
    // La temporizzazione è ad accumulo di `frame_dt`: nessun orologio a muro.
    controls: f32 = 0,
    idle_s: f64 = 999,
    // Seek richiesto dall'input (secondi, <0 = nessuno) e stato scrubbing.
    seek_to: f64 = -1,
    scrubbing: bool = false,
    // Settle post-seek: finché true il present chiama `pickInto` (anche in pausa)
    // e mostra il PRIMO frame fresco dal target (`force_first`); poi `pos_s` viene
    // agganciato a quel frame e il campo torna false. Tiene fermo `pos_s` durante
    // l'attesa così la ripresa non fa un mini fast-forward pari alla latenza.
    settle_seek: bool = false,
    // Riproduzione audio (thread + device). null se il file non ha audio o il
    // device non si apre → il video va muto. Quando presente E in avanzamento, è
    // il clock master; `audio_clk_prev` traccia il valore precedente per capire se
    // sta davvero drenando (device muto → clock fermo → NON congelare il video).
    audio: ?*AudioPlayer = null,
    /// File MIDI: synth al posto di `audio`, stesso player solo-audio
    /// (`audio_only`, oscilloscopio, controlli, seek).
    midi: ?*MidiPlayer = null,
    /// Toggle 'v' da una sessione mpv: la sorgente audio (file o URL DASH) che
    /// `AudioPlayer` ha riaperto, per rimetterla nel motore quando il video torna.
    detached_audio_src: ?[:0]u8 = null,
    audio_clk_prev: f64 = -1,
    // Modalità audio-only (mp3, wav, flac…): nessun `player` video, il frame è un
    // oscilloscopio disegnato dai campioni live (`drawOscilloscope`). La stessa
    // macchina di controlli/seek/pausa del video vale identica.
    audio_only: bool = false,
    // Testina di lettura dell'oscilloscopio (indice ASSOLUTO di campione, stesse
    // unità di `AudioPlayer.scopeWritten`). Avanza al wall-clock (`dt·rate`) così il
    // tracciato scorre in continuo tra un blocco audio e l'altro; si riaggancia se
    // esce dai campioni validi (pausa, seek, underrun).
    scope_head: f64 = 0,
    /// Tonalità dell'audio in semitoni, copiata a ogni giro da `applyPitch`: la
    /// mostrano i controlli.
    pitch: i8 = 0,

    pub fn isActive(self: *const VideoState) bool {
        return self.decoder != null or self.audio_only;
    }

    /// Ferma il thread di decodifica (che chiude il container) e l'audio.
    /// Idempotente: azzera `decoder` così una seconda chiamata è un no-op e lo
    /// stato è pronto per un eventuale `setupVideo` successivo (navigazione).
    pub fn deinit(self: *VideoState) void {
        if (self.midi) |m| m.stopAndDestroy();
        self.midi = null;
        if (@import("build_options").video) {
            if (self.audio) |a| a.stopAndDestroy();
            self.audio = null;
            if (self.detached_audio_src) |s| std.heap.smp_allocator.free(s);
            self.detached_audio_src = null;
            // Ferma e joina il thread di decodifica PRIMA di tornare: dopo questo
            // nessuno tocca più il Player (chiuso da stopAndDestroy).
            if (self.decoder) |d| d.stopAndDestroy();
        }
        self.decoder = null;
        // Riporta a sentinella lo stato di riproduzione residuo: un seek o uno
        // scrubbing pendenti non devono applicarsi al PROSSIMO video aperto, e
        // il clock audio precedente non deve inquinare la drift-correction.
        self.seek_to = -1;
        self.scrubbing = false;
        self.settle_seek = false;
        self.audio_clk_prev = -1;
        self.audio_only = false;
        self.scope_head = 0;
    }
};

/// Destinazione del frame corrente: `gpa` più i puntatori al buffer RGBA e alle sue
/// dimensioni (locali del thread finestra in gui.zig). Disaccoppia il player dal
/// `GuiAppState` completo — tocca solo questi campi.
pub const FrameSink = struct {
    gpa: std.mem.Allocator,
    rgba: *[]align(4) u8,
    w: *u32,
    h: *u32,
};

/// Primo frame (poster) restituito da `setupVideo`: il chiamante ne prende possesso
/// (diventa `static_rgba`).
pub const VideoFirst = struct { rgba: []align(4) u8, w: u32, h: u32 };

/// Apre il player video su un thread di decodifica dedicato, decodifica il primo
/// frame (poster) in RGBA e inizializza `vs` (durata, posizione, `playing`). Il
/// chiamante prende possesso di `.rgba` (→ `static_rgba`) e del decoder in
/// `vs.decoder` (fermato/chiuso da `deinit`).
///
/// Tutte le `setup*` aprono IN PAUSA, con `vs.playing = true`: chi le chiama le
/// usa fuori dal lock, prima di installare (e a volte senza installare affatto:
/// navigazione superata). Il suono parte al primo `advanceVideo`/`advanceAudio`
/// dopo l'installazione, che propaga `vs.playing` a decoder e audio.
pub fn setupVideo(vs: *VideoState, path: []const u8, gpa: std.mem.Allocator) !VideoFirst {
    // Un `#` nel nome ("video #1.mp4") non è un frammento: vedi fragment.zig.
    const clean = pathfrag.strip(path);
    const path_z = try gpa.dupeSentinel(u8, clean, 0);
    defer gpa.free(path_z);

    const r = try VideoDecoder.start(path_z.ptr, gpa, video_max_dim, .{ .paused = true, .pitch = pitch_now.load(.monotonic) });
    errdefer r.dec.stopAndDestroy();

    vs.dur_s = r.dec.durationSeconds();
    vs.pos_s = r.pts_s;
    vs.playing = true;
    vs.decoder = r.dec;
    // Col motore mpv l'audio è già suo (stessa apertura, stesso clock). Col
    // ripiego FFmpeg serve un `AudioPlayer` (handle libav separato + thread),
    // null se il file è muto.
    if (!r.dec.audio_inside) {
        vs.audio = AudioPlayer.startPaused(path_z.ptr, gpa);
        // Audio come clock master del video: il loop lo coordina il present, non
        // l'auto-loop del thread audio (vedi campo `loop` in AudioPlayer).
        if (vs.audio) |a| a.loop.store(false, .monotonic);
    }
    return .{ .rgba = r.rgba, .w = r.w, .h = r.h };
}

/// Il presenter dei frame GPU (la finestra): da registrare una volta all'avvio.
pub const Presenter = if (@import("build_options").video) @import("video_decoder.zig").Presenter else void;
pub const GpuFrame = if (@import("build_options").video) @import("video_decoder.zig").GpuFrame else void;

pub fn setPresenter(p: ?Presenter) void {
    if (comptime @import("build_options").video) @import("video_decoder.zig").setPresenter(p);
}

/// Prepara in anticipo un motore video (mpv) per la prossima apertura.
pub fn prewarmEngine(gpa: std.mem.Allocator) void {
    if (comptime @import("build_options").video) @import("video_decoder.zig").prewarmEngine(gpa);
}

/// Chiude i motori video inattivi (mpv) sul loro thread: uscita ordinata e test.
pub fn shutdownEngines() void {
    if (comptime @import("build_options").video) @import("video_decoder.zig").shutdownEngines();
}

/// Chiamate al contesto EGL di mpv fuori dal suo thread (diagnostica: deve essere 0).
pub fn wrongThreadCalls() u32 {
    if (comptime @import("build_options").video and @import("builtin").os.tag == .linux and @import("build_options").mpv) {
        return @import("decoders/mpv_video.zig").wrong_thread_calls.load(.monotonic);
    }
    return 0;
}

/// Toggle 'v', video → solo audio: ferma il decoder e lascia suonare l'audio,
/// che torna a fare auto-loop da sé (oscilloscopio, come per gli mp3). Se l'audio
/// era dentro il motore (mpv), prima lo si riapre in un `AudioPlayer` alla
/// stessa posizione. false se l'audio non si riapre: il video resta com'è.
///
/// In un colpo solo (banco, test). La GUI apre l'audio FUORI dal lock
/// (`openDetachedAudio`, rete inclusa) e installa sotto (`installDetached`).
pub fn detachVideo(vs: *VideoState, gpa: std.mem.Allocator) bool {
    if (comptime !@import("build_options").video) return false;
    const dec = vs.decoder orelse return false;
    var opened: ?DetachedAudio = null;
    if (dec.audio_inside) {
        opened = openDetachedAudio(dec.audio_url_owned orelse dec.path_owned, gpa) orelse return false;
    }
    return installDetached(vs, opened);
}

/// L'audio riaperto per il toggle 'v': il player e la sua sorgente (per riaprire
/// il video dopo). Di proprietà del chiamante finché `installDetached` non lo prende.
pub const DetachedAudio = struct {
    player: *AudioPlayer,
    src: [:0]u8,

    pub fn deinit(d: DetachedAudio) void {
        if (comptime @import("build_options").video) {
            d.player.stopAndDestroy();
            std.heap.smp_allocator.free(d.src);
        }
    }
};

/// Apre `src` in un `AudioPlayer`, in pausa: può toccare la rete, va chiamata
/// senza tenere il mutex della GUI. null se l'audio non si apre.
pub fn openDetachedAudio(src: []const u8, gpa: std.mem.Allocator) ?DetachedAudio {
    if (comptime !@import("build_options").video) return null;
    const keep = std.heap.smp_allocator.dupeSentinel(u8, src, 0) catch return null;
    // In pausa: parte quando `installDetached` lo allinea al video.
    const a = AudioPlayer.startPaused(keep.ptr, gpa) orelse {
        std.heap.smp_allocator.free(keep);
        return null;
    };
    return .{ .player = a, .src = keep };
}

/// Sotto il mutex: l'audio (se riaperto) prende il posto del motore, alla sua
/// posizione di ADESSO (non a quella di quando l'apertura è partita), e il
/// decoder video si chiude. Con `opened` null l'audio è già separato (ripiego
/// FFmpeg: `vs.audio`). false se non c'è più un video da staccare: allora
/// `opened` è chiuso qui.
pub fn installDetached(vs: *VideoState, opened: ?DetachedAudio) bool {
    if (comptime !@import("build_options").video) return false;
    const dec = vs.decoder orelse {
        if (opened) |d| d.deinit();
        return false;
    };
    if (opened) |d| {
        d.player.seek(dec.clockSeconds());
        d.player.setPitch(vs.pitch);
        d.player.setPlaying(vs.playing);
        vs.audio = d.player;
        if (vs.detached_audio_src) |old| std.heap.smp_allocator.free(old);
        vs.detached_audio_src = d.src;
    }
    dec.stopAndDestroy();
    vs.decoder = null;
    vs.audio_only = true;
    if (vs.audio) |a| a.loop.store(true, .monotonic);
    return true;
}

/// Decoder + poster per la RIACCENSIONE del video (toggle 'v' o ripartenza del
/// motore perso): apre `path` (file o URL) da `start_s`, passando SEMPRE anche
/// `audio_src` (la sorgente audio vera della sessione, che per un DASH è l'URL
/// audio). Con mpv l'audio è suo (`dec.audio_inside`); col ripiego FFmpeg, se
/// `need_audio` è vero (ripartenza da un motore che aveva l'audio dentro, senza
/// `AudioPlayer` già acceso) apre anche l'`AudioPlayer` fuori dal lock.
/// Il chiamante installa tutto in `VideoState` sotto `mutex`.
pub const VideoOnly = struct { dec: *VideoDecoder, audio: ?*AudioPlayer = null, rgba: []align(4) u8, w: u32, h: u32 };

pub fn openVideoOnly(path: []const u8, audio_src: []const u8, start_s: f64, need_audio: bool, gpa: std.mem.Allocator) !VideoOnly {
    if (comptime @import("build_options").video) {
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);
        const r = try VideoDecoder.start(path_z.ptr, gpa, video_max_dim, .{
            .audio_url = audio_src,
            .start_s = start_s,
            .paused = true,
            .pitch = pitch_now.load(.monotonic),
        });
        errdefer r.dec.stopAndDestroy();
        errdefer gpa.free(r.rgba);
        var audio: ?*AudioPlayer = null;
        if (!r.dec.audio_inside and need_audio) {
            const asrc_z = try gpa.dupeSentinel(u8, audio_src, 0);
            defer gpa.free(asrc_z);
            audio = AudioPlayer.startPausedAt(asrc_z.ptr, gpa, r.dec.originSeconds());
            if (audio) |a| {
                a.loop.store(false, .monotonic);
                a.setPitch(pitch_now.load(.monotonic));
            }
        }
        return .{ .dec = r.dec, .audio = audio, .rgba = r.rgba, .w = r.w, .h = r.h };
    }
    return error.NoVideo;
}

/// Come `setupVideo`, ma per uno stream remoto con URL video e URL audio
/// SEPARATI (yt-dlp risolve i formati DASH di YouTube su due URL distinti; con
/// un formato muxed i due URL coincidono). Nessuno stripping di frammenti `#`:
/// gli URL vanno passati a libav così come sono. Usato dalla ricerca YouTube
/// (`yt_search.openWorker`) su uno stato LOCALE, fuori dai lock.
///
/// `start_s` è la posizione da cui partire (cambio di qualità: si riprende da
/// dove si era). Il motore mpv apre direttamente lì; col ripiego FFmpeg resta un
/// seek pendente, applicato al primo `advanceVideo`. Prima la sessione nuova
/// partiva da zero e in riproduzione: si vedeva il primo fotogramma del video e
/// se ne sentiva l'inizio sopra lo stream vecchio, poi il salto.
pub fn setupStream(vs: *VideoState, video_url: []const u8, audio_url: []const u8, start_s: f64, gpa: std.mem.Allocator) !VideoFirst {
    if (comptime !@import("build_options").video) return error.NoVideo;
    const vurl_z = try gpa.dupeSentinel(u8, video_url, 0);
    defer gpa.free(vurl_z);
    const aurl_z = try gpa.dupeSentinel(u8, audio_url, 0);
    defer gpa.free(aurl_z);

    // mpv apre entrambe le tracce in una sessione sola (l'audio con
    // `audio-add`): due connessioni, il minimo per un DASH, un solo clock.
    const r = try VideoDecoder.start(vurl_z.ptr, gpa, video_max_dim, .{ .audio_url = audio_url, .start_s = start_s, .paused = true, .pitch = pitch_now.load(.monotonic) });
    errdefer r.dec.stopAndDestroy();

    vs.dur_s = r.dec.durationSeconds();
    vs.pos_s = r.pts_s;
    vs.playing = true;
    vs.decoder = r.dec;
    if (!r.dec.audio_inside) {
        // Ripiego FFmpeg: audio dal SUO URL con `AudioPlayer`. null se non si
        // apre: video muto. Loop coordinato dal present (vedi `loop`).
        // Stessa origine dei tempi del video: sono due container, e ognuno
        // togliendo il proprio inizio sposterebbe l'audio della differenza.
        vs.audio = AudioPlayer.startPausedAt(aurl_z.ptr, gpa, r.dec.originSeconds());
        if (vs.audio) |a| a.loop.store(false, .monotonic);
        // FFmpeg apre sempre dall'inizio: la posizione si raggiunge con un seek.
        if (start_s > 0.05) vs.seek_to = start_s;
    }
    return .{ .rgba = r.rgba, .w = r.w, .h = r.h };
}

/// Apre SOLO l'audio di un file (mp3, wav, flac, ogg…) e mette `vs` in modalità
/// visualizzatore: nessun player video, l'oscilloscopio viene disegnato dai
/// campioni live in `advanceAudio`+`drawOscilloscope`. Ritorna un canvas iniziale
/// (→ `static_rgba`) così la finestra nasce già dimensionata come un video. Usato
/// da `nav.openVideo` come fallback quando `setupVideo` non trova stream video.
pub fn setupAudio(vs: *VideoState, path: []const u8, gpa: std.mem.Allocator) !VideoFirst {
    if (comptime @import("build_options").video) {
        const clean = pathfrag.strip(path);
        const path_z = try gpa.dupeSentinel(u8, clean, 0);
        defer gpa.free(path_z);

        const a = AudioPlayer.startPaused(path_z.ptr, gpa) orelse return error.NoAudio;
        errdefer a.stopAndDestroy();

        const w: u32 = layout.audio_win_w;
        const h: u32 = layout.audio_win_h;
        // 4-byte aligned: drawOscBackground riempie le righe come parole u32
        // (stesso pattern del framebuffer del worker in gui.zig).
        const rgba = try gpa.alignedAlloc(u8, .@"4", @as(usize, w) * h * 4);
        drawOscBackground(rgba, w, h);

        vs.audio = a;
        vs.audio_only = true;
        vs.decoder = null;
        vs.dur_s = a.duration_s;
        vs.pos_s = 0;
        vs.playing = true;
        return .{ .rgba = rgba, .w = w, .h = h };
    }
    return error.NoAudio;
}

/// Il motore (mpv) possiede audio, clock, seek e loop: qui si inoltrano solo i
/// comandi e si legge la sua posizione. mpv consegna i frame quando sono dovuti,
/// quindi si presenta sempre l'ultimo arrivato; dopo un seek il primo della
/// posizione nuova (anche in pausa).
fn advanceEngineClock(sink: FrameSink, vs: *VideoState, dec: *VideoDecoder) bool {
    // Piano dmabuf: i frame vanno a schermo dal thread del motore; qui solo
    // comandi, clock e chiusura del settle (seek arrivato a schermo).
    if (dec.gpuPresenting()) {
        if (vs.seek_to >= 0) {
            dec.seekAndFlush(vs.seek_to);
            vs.pos_s = vs.seek_to;
            vs.settle_seek = true;
            vs.seek_to = -1;
        }
        dec.setPlaying(vs.playing);
        const dg = dec.durationSeconds();
        if (dg > 0) vs.dur_s = dg;
        if (vs.settle_seek and dec.settled()) vs.settle_seek = false;
        if (!vs.settle_seek) vs.pos_s = dec.clockSeconds();
        return false;
    }
    if (vs.seek_to >= 0) {
        dec.seekAndFlush(vs.seek_to);
        vs.pos_s = vs.seek_to;
        vs.settle_seek = true;
        vs.seek_to = -1;
    }
    dec.setPlaying(vs.playing);
    const d = dec.durationSeconds();
    if (d > 0) vs.dur_s = d;
    // Durante il settle la testina resta sul target (il clock di mpv salta lì
    // solo a seek finito): niente salto all'indietro sulla timeline.
    if (!vs.settle_seek) vs.pos_s = dec.clockSeconds();
    const picked = dec.pickInto(std.math.inf(f64), vs.settle_seek, sink.gpa, sink.rgba, sink.w, sink.h);
    if (picked.presented and vs.settle_seek) {
        vs.settle_seek = false;
        vs.pos_s = dec.clockSeconds();
    }
    return picked.presented;
}

/// Avanza la riproduzione di `dt` secondi: applica un seek pendente, fa avanzare
/// `pos_s` agganciandolo al clock audio master, gestisce il loop a fine video e
/// SCEGLIE dalla coda del decoder il frame all'altezza di `pos_s` (scartando i
/// più vecchi). NON decodifica qui: il thread del decoder produce in anticipo,
/// quindi uno stallo di rete/decode non blocca il present — che intanto tiene
/// l'ultimo frame — e il video si riaggancia scartando i frame in ritardo invece
/// di accumularlo. Ritorna `true` se ha aggiornato il frame in `sink.rgba`.
pub fn advanceVideo(sink: FrameSink, vs: *VideoState, dt: f32) bool {
    const dec = vs.decoder orelse return false;
    if (comptime @import("build_options").video) {
        if (dec.audio_inside) return advanceEngineClock(sink, vs, dec);
    }

    // 1. Seek richiesto dall'input: svuota la coda del decoder e riposiziona
    // decoder e audio. `audio_clk_prev` a sentinella così la drift riparte pulita.
    // `settle_seek` fa presentare il frame di destinazione anche in pausa.
    if (vs.seek_to >= 0) {
        dec.seekAndFlush(vs.seek_to);
        if (comptime @import("build_options").video) {
            if (vs.audio) |a| a.seek(vs.seek_to);
        }
        vs.pos_s = vs.seek_to;
        vs.audio_clk_prev = -1;
        vs.settle_seek = true;
        vs.seek_to = -1;
    }

    // 2. `pos_s` avanza col wall-clock (`dt`) — cadenza regolare, non eredita gli
    // scatti da ~20 ms del clock audio — e, se l'audio DRENA davvero, si corregge
    // verso di esso (clock master): deriva grande (avvio/seek/loop) → snap duro,
    // piccola → nudge impercettibile. Audio fermo o assente → puro wall-clock, così
    // il video non si congela mai per colpa dell'audio.
    var drained = false;
    var audio_pos: f64 = 0;
    if (comptime @import("build_options").video) {
        if (vs.audio) |a| {
            a.setPlaying(vs.playing);
            const ac = a.clockSeconds();
            if (ac > vs.audio_clk_prev + 0.0005) drained = true;
            vs.audio_clk_prev = ac;
            audio_pos = ac;
        }
    }
    // Durante il settle post-seek `pos_s` resta fermo al target finché il frame di
    // destinazione non è pronto (poi vi si aggancia): niente avanzamento wall-clock
    // che si accumulerebbe come fast-forward alla ripresa.
    if (vs.playing and !vs.settle_seek) {
        vs.pos_s += dt;
        if (drained) {
            const threshold: f64 = if (dec.frame_rate > 30.0) 0.035 else 0.065;
            const err = audio_pos - vs.pos_s;
            if (@abs(err) > threshold) {
                vs.pos_s = audio_pos;
            } else vs.pos_s += err * 0.05;
        }
    }

    // 3. Loop a fine video, coordinato con l'audio: durata nota → `pos_s >= dur_s`;
    // ignota → coda del decoder esaurita a EOF. Riavvolge entrambi e riparte da 0;
    // la coda è vuota, niente da presentare finché il decoder non la ripopola.
    // Terzo caso: dopo un seek lo stream è finito senza un frame all'altezza del
    // punto chiesto (seek negli ultimi istanti, traccia video più corta del
    // container). Il settle non si chiuderebbe mai — `pos_s` fermo sotto `dur_s`,
    // immagine e timeline congelate fino al seek successivo.
    const at_end = (vs.dur_s > 0 and vs.pos_s >= vs.dur_s) or
        (vs.dur_s <= 0 and vs.playing and dec.drained()) or
        (vs.settle_seek and dec.drained());
    if (at_end) {
        // Il settle finisce qui comunque: se da zero non arrivasse nessun frame
        // (sorgente illeggibile) resterebbe acceso, e ogni tick rifarebbe il seek.
        // Spento, la posizione riparte col tempo e il giro dura quanto il file.
        vs.settle_seek = false;
        dec.seekAndFlush(0);
        if (comptime @import("build_options").video) {
            if (vs.audio) |a| a.seek(0);
        }
        vs.pos_s = 0;
        vs.audio_clk_prev = -1;
        return false;
    }

    // 4. In riproduzione (o durante un settle post-seek) presenta dalla coda il
    // frame più recente con `pts <= pos_s`, scartando i più vecchi. In PAUSA senza
    // settle NON si presenta: si tiene fermo il frame corrente all'istante — così
    // premere spazio ferma davvero il video invece di lasciarlo "recuperare" i
    // frame arretrati che il decoder continua a produrre.
    if (vs.playing or vs.settle_seek) {
        const picked = dec.pickInto(vs.pos_s, vs.settle_seek, sink.gpa, sink.rgba, sink.w, sink.h);
        if (picked.presented) {
            if (vs.settle_seek) {
                // Aggancia `pos_s` al frame di destinazione e chiudi il settle: da
                // qui la riproduzione (se attiva) riparte da questo pts.
                vs.pos_s = @max(vs.pos_s, picked.pts_s);
                vs.settle_seek = false;
            }
            return true;
        }
    }
    return false;
}

/// Apre un file MIDI nel player solo-audio: synth TinySoundFont al posto
/// dell'`AudioPlayer`, poi tutto come per gli mp3 (oscilloscopio, controlli,
/// seek, loop). error.NoMidi se manca un SoundFont o il file non è valido.
pub fn setupMidi(vs: *VideoState, path: []const u8, gpa: std.mem.Allocator) !VideoFirst {
    const clean = pathfrag.strip(path);
    const m = MidiPlayer.startPaused(clean, gpa) orelse return error.NoMidi;
    errdefer m.stopAndDestroy();

    const w: u32 = layout.audio_win_w;
    const h: u32 = layout.audio_win_h;
    const rgba = try gpa.alignedAlloc(u8, .@"4", @as(usize, w) * h * 4);
    drawOscBackground(rgba, w, h);

    vs.midi = m;
    vs.audio_only = true;
    vs.decoder = null;
    vs.dur_s = m.durationSeconds();
    vs.pos_s = 0;
    vs.playing = true;
    return .{ .rgba = rgba, .w = w, .h = h };
}

/// L'ultima tonalità portata da `applyPitch`: le sessioni mpv aperte dopo partono
/// già con quella (vedi `VideoDecoder.StartOptions.pitch`). Le scrive il render
/// worker, le leggono i thread che aprono.
var pitch_now = std.atomic.Value(i8).init(0);

/// Porta la tonalità `semis` (semitoni, 0 = originale) al player che suona adesso:
/// `AudioPlayer`, synth MIDI o motore mpv. Dal render worker a ogni giro, prima di
/// `advanceVideo`/`advanceAudio`, così vale anche per un player appena sostituito
/// (la tonalità resta da un file all'altro). Quando cambia, anche perché si è
/// aperto un file con la tonalità già spostata, rimostra i controlli, che la dicono.
pub fn applyPitch(vs: *VideoState, semis: i8) void {
    pitch_now.store(semis, .monotonic);
    if (vs.pitch != semis) {
        vs.pitch = semis;
        vs.idle_s = 0;
    }
    if (vs.midi) |m| m.setPitch(semis);
    if (comptime @import("build_options").video) {
        if (vs.audio) |a| a.setPitch(semis);
        if (vs.decoder) |d| d.setPitch(semis);
    }
}

/// Modalità audio-only: aggiorna la temporizzazione (posizione, seek, play/pausa)
/// dal clock audio. Non decodifica nulla — il "frame" è l'oscilloscopio, disegnato
/// a parte con `drawOscilloscope`. Ritorna true in riproduzione (il tracciato si
/// muove → il chiamante ripresenta) e false in pausa (frame congelato).
pub fn advanceAudio(vs: *VideoState, dt: f32) bool {
    if (comptime @import("build_options").video) {
        if (vs.midi) |m| {
            advanceSource(vs, m, dt);
        } else if (vs.audio) |a| {
            advanceSource(vs, a, dt);
        } else if (vs.seek_to >= 0) {
            vs.pos_s = vs.seek_to;
            vs.seek_to = -1;
        }
        if (vs.dur_s > 0 and vs.pos_s > vs.dur_s) vs.pos_s = vs.dur_s;
        return vs.playing;
    }
    return false;
}

/// Passo di `advanceAudio` su una sorgente (`*AudioPlayer` o `*MidiPlayer`: stessa
/// interfaccia di clock, play/pausa, seek e ring dell'oscilloscopio).
fn advanceSource(vs: *VideoState, src: anytype, dt: f32) void {
    const Src = @TypeOf(src.*);
    if (vs.seek_to >= 0) {
        src.seek(vs.seek_to);
        vs.pos_s = vs.seek_to;
        vs.seek_to = -1;
        vs.scope_head = 0; // fuori banda → il draw riaggancia al nuovo flusso
        return;
    }
    src.setPlaying(vs.playing);
    // Il clock audio è la verità: in pausa è fermo, a fine brano l'auto-loop
    // del thread audio lo riporta a 0 e la barra riparte da capo.
    if (vs.playing) {
        vs.pos_s = src.clockSeconds();
        // Testina al wall-clock: scorre di `dt·rate` campioni. In pausa NON
        // avanza (frame congelato). Il clamp entro la banda valida del ring
        // (e il riaggancio se ne esce) sta nel draw, che rilegge `scope_w`.
        vs.scope_head += @as(f64, dt) * Src.scope_rate;
    }
}
