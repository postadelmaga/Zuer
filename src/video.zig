//! Player video nativo per zuer-gui: apertura, chiusura e avanzamento della
//! sessione di riproduzione (video tramite `VideoDecoder`, solo-audio tramite
//! `AudioPlayer` o `MidiPlayer`) e riesportazione dei controlli overlay di
//! `video_ui.zig`.
//!
//! È la controparte a finestra del decoder `media` (poster). I motori video
//! vivono in `video_decoder.zig` (`engine_mpv.zig`, `engine_ffmpeg.zig`),
//! importati **solo** quando il player video è abilitato (`build_options.video`);
//! altrimenti restano stub vuoti e ogni funzione reale resta non-analizzata perché
//! gui.zig la chiama solo sotto `if (has_video)`.

const std = @import("std");
const pathfrag = @import("fragment.zig");
const layout = @import("layout.zig");
const ui = @import("video_ui.zig");

// Riesporta le primitive di disegno/hit-test estratte in `video_ui.zig` (#66):
// i chiamanti (`gui.zig`, `render_worker.zig`, `input.zig`) continuano a raggiungerle via `videomod.*`.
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

// Audio per la modalità solo-audio (mp3, oscilloscopio, tasto `v`). Solo con
// video attivo; altrimenti uno stub, mai usato.
pub const AudioPlayer = if (@import("build_options").video) @import("audio_player.zig").AudioPlayer else struct {};

// Sessione video dietro l'interfaccia comune dei due motori (`video_decoder.zig`).
pub const VideoDecoder = if (@import("build_options").video) @import("video_decoder.zig").VideoDecoder else struct {};

// Synth MIDI (TinySoundFont, vendorizzato): non dipende da libav, ma il player che
// lo mostra (oscilloscopio + controlli) è questo, raggiunto solo con `has_video`.
const MidiPlayer = @import("midi_player.zig").MidiPlayer;

/// Frame video decodificato al massimo a questa dimensione per lato (limita memoria
/// e tempo di rasterizzazione: i 4K si riscalano a 1920 sul lato lungo).
const video_max_dim: usize = 1920;

/// Stato del player media in `GuiAppState`. In modalità video la sessione
/// (`decoder`) possiede il motore, il suo audio e il suo clock; `audio` e `midi`
/// sono usati solo nella modalità solo-audio (mp3, MIDI, video spento con `v`).
pub const VideoState = struct {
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
    // Specchio di `decoder.isSettling()`: true mentre un seek attende il primo
    // frame della posizione nuova (tiene sveglio il render worker anche in pausa).
    settle_seek: bool = false,
    /// Riproduzione solo-audio (mp3, wav, flac, o video spento col tasto `v`).
    /// null in modalità video (l'audio appartiene al motore dentro `decoder`).
    audio: ?*AudioPlayer = null,
    /// File MIDI: synth al posto di `audio`, stesso player solo-audio
    /// (`audio_only`, oscilloscopio, controlli, seek).
    midi: ?*MidiPlayer = null,
    /// Toggle 'v' da una sessione mpv: la sorgente audio (file o URL DASH) che
    /// `AudioPlayer` ha riaperto, per rimetterla nel motore quando il video torna.
    detached_audio_src: ?[:0]u8 = null,
    // Modalità audio-only (mp3, wav, flac, o video spento con `v`): nessun
    // `decoder` video, il frame è un oscilloscopio disegnato dai campioni live.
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

    /// Ferma la sessione (audio/MIDI o decoder video). Idempotente: azzera i
    /// puntatori così una seconda chiamata è un no-op e lo stato è pronto per
    /// un eventuale `setupVideo` successivo (navigazione).
    pub fn deinit(self: *VideoState) void {
        if (self.midi) |m| m.stopAndDestroy();
        self.midi = null;
        if (@import("build_options").video) {
            if (self.audio) |a| a.stopAndDestroy();
            self.audio = null;
            if (self.detached_audio_src) |s| std.heap.smp_allocator.free(s);
            self.detached_audio_src = null;
            if (self.decoder) |d| d.stopAndDestroy();
        }
        self.decoder = null;
        // Riporta a sentinella lo stato di riproduzione residuo: un seek o uno
        // scrubbing pendenti non devono applicarsi al PROSSIMO video aperto.
        self.seek_to = -1;
        self.scrubbing = false;
        self.settle_seek = false;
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

/// Apre il player video, decodifica il primo frame (poster) in RGBA e inizializza
/// `vs` (durata, posizione, `playing`). Il chiamante prende possesso di `.rgba`
/// (→ `static_rgba`) e del decoder in `vs.decoder` (fermato/chiuso da `deinit`).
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

    const r = try VideoDecoder.start(path_z.ptr, gpa, video_max_dim, .{
        .paused = true,
        .pitch = pitch_now.load(.monotonic),
    });

    vs.dur_s = r.dec.durationSeconds();
    vs.pos_s = r.pts_s;
    vs.playing = true;
    vs.decoder = r.dec;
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
/// che torna a fare auto-loop da sé (oscilloscopio, come per gli mp3). FFmpeg
/// consegna il suo `AudioPlayer` già in corsa; mpv indica la sorgente da
/// riaprire in un `AudioPlayer` alla stessa posizione. false se l'audio non si
/// riapre: il video resta com'è.
///
/// In un colpo solo (banco, test). La GUI apre l'audio FUORI dal lock
/// (`openDetachedAudio`, rete inclusa) e installa sotto (`installDetached`).
pub fn detachVideo(vs: *VideoState, gpa: std.mem.Allocator) bool {
    if (comptime !@import("build_options").video) return false;
    const dec = vs.decoder orelse return false;
    switch (dec.detachAudio()) {
        .handed => |a| {
            vs.audio = a;
            return installDetached(vs, null);
        },
        .reopen_src => |asrc| {
            const opened = openDetachedAudio(asrc, gpa) orelse return false;
            return installDetached(vs, opened);
        },
    }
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
/// decoder video si chiude. Con `opened` null l'audio è già stato ceduto dal
/// motore (`vs.audio`). false se non c'è più un video da staccare: allora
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
    vs.settle_seek = false;
    if (vs.audio) |a| a.loop.store(true, .monotonic);
    return true;
}

/// Decoder + poster per la RIACCENSIONE del video (toggle 'v' o ripartenza del
/// motore perso): apre `path` (file o URL) da `start_s`, passando SEMPRE anche
/// `audio_src` (la sorgente audio vera della sessione, che per un DASH è l'URL
/// audio). `need_audio` è false quando un `AudioPlayer` sta già suonando (FFmpeg
/// lo adotterà con `attachAudio` senza aprirne un secondo).
/// Il chiamante installa tutto in `VideoState` sotto `mutex`.
pub const VideoOnly = struct { dec: *VideoDecoder, rgba: []align(4) u8, w: u32, h: u32 };

pub fn openVideoOnly(path: []const u8, audio_src: []const u8, start_s: f64, need_audio: bool, gpa: std.mem.Allocator) !VideoOnly {
    if (comptime @import("build_options").video) {
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);
        const r = try VideoDecoder.start(path_z.ptr, gpa, video_max_dim, .{
            .audio_url = audio_src,
            .start_s = start_s,
            .paused = true,
            .pitch = pitch_now.load(.monotonic),
            .open_audio = need_audio,
        });
        return .{ .dec = r.dec, .rgba = r.rgba, .w = r.w, .h = r.h };
    }
    return error.NoVideo;
}

/// Come `setupVideo`, ma per uno stream remoto con URL video e URL audio
/// SEPARATI (yt-dlp risolve i formati DASH di YouTube su due URL distinti; con
/// un formato muxed i due URL coincidono). Nessuno stripping di frammenti `#`:
/// gli URL vanno passati così come sono. Usato dalla ricerca YouTube
/// (`yt_backend.openWorker`) su uno stato LOCALE, fuori dai lock.
///
/// `start_s` è la posizione da cui partire (cambio di qualità: si riprende da
/// dove si era). Ogni motore apre in pausa e con entrambe le tracce (mpv con
/// `audio-add`, FFmpeg col suo `AudioPlayer` sulla stessa origine del video).
pub fn setupStream(vs: *VideoState, video_url: []const u8, audio_url: []const u8, start_s: f64, gpa: std.mem.Allocator) !VideoFirst {
    if (comptime !@import("build_options").video) return error.NoVideo;
    const vurl_z = try gpa.dupeSentinel(u8, video_url, 0);
    defer gpa.free(vurl_z);

    const r = try VideoDecoder.start(vurl_z.ptr, gpa, video_max_dim, .{
        .audio_url = audio_url,
        .start_s = start_s,
        .paused = true,
        .pitch = pitch_now.load(.monotonic),
    });

    vs.dur_s = r.dec.durationSeconds();
    vs.pos_s = r.pts_s;
    vs.playing = true;
    vs.decoder = r.dec;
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
        // (stesso pattern del framebuffer del worker in render_worker.zig).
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

/// Avanza la riproduzione video di `dt` secondi: inoltra seek e play/pausa al
/// motore, gli chiede di avanzare (clock, loop, settle e presentazione frame) e
/// legge posizione, durata e stato di settle. Ritorna `true` se `sink.rgba` è
/// stato aggiornato con un nuovo frame.
pub fn advanceVideo(sink: FrameSink, vs: *VideoState, dt: f32) bool {
    if (comptime !@import("build_options").video) return false;
    const dec = vs.decoder orelse return false;
    if (vs.seek_to >= 0) {
        dec.seek(vs.seek_to);
        vs.seek_to = -1;
    }
    dec.setPlaying(vs.playing);
    const presented = dec.advance(dt, sink.gpa, sink.rgba, sink.w, sink.h);
    const d = dec.durationSeconds();
    if (d > 0) vs.dur_s = d;
    vs.pos_s = dec.positionSeconds();
    vs.settle_seek = dec.isSettling();
    return presented;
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

/// L'ultima tonalità portata da `applyPitch`: le sessioni aperte dopo partono
/// già con quella (vedi `VideoDecoder.StartOptions.pitch`). Le scrive il render
/// worker, le leggono i thread che aprono.
var pitch_now = std.atomic.Value(i8).init(0);

/// Porta la tonalità `semis` (semitoni, 0 = originale) al player che suona adesso:
/// `AudioPlayer` solo-audio, synth MIDI o motore video. Dal render worker a ogni
/// giro, prima di `advanceVideo`/`advanceAudio`, così vale anche per un player
/// appena sostituito (la tonalità resta da un file all'altro). Quando cambia,
/// anche perché si è aperto un file con la tonalità già spostata, rimostra i
/// controlli, che la dicono.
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
