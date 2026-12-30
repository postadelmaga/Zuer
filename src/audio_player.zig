//! Riproduzione audio del player video di zuer. Apre lo stream audio del file
//! (handle libav separato da quello video), lo decodifica e ricampiona a
//! **f32 interleaved 48 kHz stereo** (swresample), e lo suona su un `DeviceOut`
//! di zicro in un **thread dedicato**. La scrittura sul device è bloccante
//! (backpressure) → il thread avanza a tempo reale e mantiene un **clock**
//! (secondi riprodotti) che `video.zig` usa come master per sincronizzare il
//! video (oggi il video avanza a wall-clock; con audio presente segue questo).
//!
//! Handle separato apposta: il container si legge da un solo thread, e tenere
//! l'audio su un proprio `AVFormatContext` evita di intrecciare il pull dei frame
//! video (nel worker) con il pacing audio (real-time). Costo: il file è aperto
//! due volte — trascurabile per un viewer, in cambio di zero contese sul demux.

const std = @import("std");
const builtin = @import("builtin");
const player = @import("decoders/player.zig");
const c = player.c;
const av = player.av;
const zicro = @import("zicro");
const DeviceOut = zicro.audio_device.DeviceOut;
const PitchShifter = @import("pitch_shift.zig").PitchShifter;

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

/// Attesa fra due tentativi dopo un errore di lettura, e quanti prima di arrendersi
/// (100 × 50 ms = 5 s).
const read_retry_ms: u32 = 50;
const max_read_errors: u32 = 100;
/// Attesa prima di riavvolgere quando il giro precedente non ha dato frame.
const empty_loop_ms: u32 = 250;

/// Sleep breve cross-platform senza `io` (il thread audio non ne ha uno).
fn sleepMs(ms: u32) void {
    if (builtin.os.tag == .windows) {
        Sleep(ms);
    } else {
        const req = std.c.timespec{ .sec = ms / 1000, .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        _ = std.c.nanosleep(&req, null);
    }
}

const OUT_RATE: c_int = 48_000;
const OUT_CH: c_int = 2;
// Il device bufferizza davanti al "consumato"; il clock è il "sottomesso" meno la
// latenza. Quando il backend la riporta (PipeWire: occupazione ring + un quanto,
// via `dev.latencyFrames`) si usa quella, viva e già allineata al fill adattivo.
// Questa costante è solo il FALLBACK per i backend muti (ALSA/waveOut).
const LATENCY_S: f64 = 0.03;

/// Campioni (mono) tenuti in coda per l'oscilloscopio del player audio (~170 ms a
/// 48 kHz). Potenza di 2 → il modulo sul ring è un semplice AND. Abbondante rispetto
/// alla finestra mostrata (~43 ms) così la testina di lettura ancorata al wall-clock
/// ha margine per scorrere senza uscire dai campioni validi.
const scope_len: usize = 8192;

pub const AudioPlayer = struct {
    fmt_ctx: [*c]c.AVFormatContext,
    /// Interruzione dell'I/O (vedi `player.Interrupt`): scattata da `stopAndDestroy`.
    intr: *player.Interrupt,
    codec_ctx: [*c]c.AVCodecContext,
    frame: [*c]c.AVFrame,
    packet: [*c]c.AVPacket,
    swr: ?*c.SwrContext,
    stream_idx: c_int,
    time_base: f64,
    in_rate: c_int,
    dev: DeviceOut,
    gpa: std.mem.Allocator,

    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    playing: std.atomic.Value(bool) = .init(true),
    // Auto-loop a EOF. true per l'audio-only (il thread riavvolge da sé). false
    // quando l'audio fa da clock master a un VIDEO: lì il loop è coordinato dal
    // present (`video.advanceVideo`), che riavvolge insieme video e audio; se
    // l'audio riavvolgesse da solo il suo clock salterebbe a ~0 prima che il
    // present rilevi la fine → il video si pianterebbe sull'ultimo frame.
    loop: std.atomic.Value(bool) = .init(true),
    seek_ms: std.atomic.Value(i64) = .init(-1), // richiesta di seek (ms), -1 = nessuna
    clock_ms: std.atomic.Value(i64) = .init(0), // posizione riprodotta stimata (ms)
    /// Tonalità chiesta, in semitoni (vedi `setPitch`).
    pitch: std.atomic.Value(i8) = .init(0),
    // Soglia post-seek in secondi (-1 = nessuna): av_seek_frame(BACKWARD) riparte
    // dal keyframe PRECEDENTE la posizione chiesta, quindi i primi frame decodificati
    // sono pre-seek. Vanno scartati finché pts < soglia, altrimenti si suonano
    // campioni vecchi col clock che dice la posizione nuova → offset A/V sistematico.
    // Toccata solo dal thread audio (la richiesta passa dall'atomico `seek_ms`).
    //
    // Parte a 0 (non -1): all'AVVIO ancora `submitted` al pts REALE del primo frame
    // decodificato invece di assumere che l'audio parta da pts 0. Necessario per gli
    // stream DASH di YouTube, dove audio e video sono container separati e il primo
    // pts dell'audio può non essere 0: contarlo da 0 sfaserebbe il clock rispetto al
    // video (ancorato al suo pts reale) → offset A/V costante. Con 0 nessuno scarto
    // (niente pts < 0) e il primo frame buono riallinea `submitted` sul suo pts.
    skip_until_s: f64 = 0,
    /// Inizio del container (vedi `player.containerOrigin`): clock e seek sono
    /// riportati a zero come quelli del video.
    origin_s: f64 = 0,
    /// Errori di lettura consecutivi (non fine file): vedi `decodeOne`.
    read_errors: u32 = 0,
    /// Dall'ultimo riavvolgimento è uscito almeno un frame. Falso = il file non ha
    /// audio decodificabile: il giro seguente aspetta invece di girare a vuoto.
    produced: bool = false,

    // Durata totale del brano in secondi (0 se il container non la fornisce): usata
    // dal player audio-only per la timeline dei controlli.
    duration_s: f64 = 0,

    // Tap per il visualizzatore (oscilloscopio): ring degli ultimi campioni MONO
    // prodotti. Il thread audio scrive, il thread finestra legge con `copyScope`.
    // Nessun lock: un campione strappato è invisibile in un visualizzatore; solo
    // l'indice di scrittura `scope_w` usa un atomico per un avanzamento coerente.
    scope: [scope_len]f32 = @splat(0),
    scope_w: std.atomic.Value(usize) = .init(0),

    /// Apre l'audio del file e avvia il thread. `null` (senza errore) se il file
    /// non ha stream audio o il device non si apre → il video va muto.
    pub fn start(path_z: [*:0]const u8, gpa: std.mem.Allocator) ?*AudioPlayer {
        if (!player.ensureAv()) return null; // libav assente o soname disallineato
        return startInner(path_z, gpa, true, null) catch null;
    }

    /// Come `start`, ma in pausa: non esce un campione finché `setPlaying(true)`.
    /// Per chi apre il player PRIMA di installarlo (loader, apertura di uno stream):
    /// partendo subito suonerebbe sopra ciò che è ancora aperto, e resterebbe a
    /// suonare se l'apertura venisse poi scartata.
    pub fn startPaused(path_z: [*:0]const u8, gpa: std.mem.Allocator) ?*AudioPlayer {
        if (!player.ensureAv()) return null;
        return startInner(path_z, gpa, false, null) catch null;
    }

    /// Come `startPaused`, con l'origine dei tempi decisa da chi apre: per l'audio
    /// che accompagna un video in un ALTRO container (stream con tracce separate).
    pub fn startPausedAt(path_z: [*:0]const u8, gpa: std.mem.Allocator, origin_s: f64) ?*AudioPlayer {
        if (!player.ensureAv()) return null;
        return startInner(path_z, gpa, false, origin_s) catch null;
    }

    /// Corpo di `start` con gestione errori esplicita: gli early-out sono errori
    /// veri (non `return null`) così gli `errdefer` scattano e liberano davvero
    /// format ctx (e il suo fd!), codec ctx, swr, frame, packet e device — un
    /// `return null` li salterebbe, leakando risorse per ogni video muto aperto.
    fn startInner(path_z: [*:0]const u8, gpa: std.mem.Allocator, playing: bool, origin: ?f64) anyerror!*AudioPlayer {
        // Apertura e letture interrompibili: con la rete ferma `stopAndDestroy` non
        // deve aspettare un `av_read_frame` che non torna (vedi `player.Interrupt`).
        const intr = player.Interrupt.create() orelse return error.AllocFailed;
        errdefer intr.destroy();
        var fmt_ctx: [*c]c.AVFormatContext = player.openInput(path_z, intr) orelse return error.OpenFailed;
        errdefer av.avformat_close_input(&fmt_ctx);

        var codec: [*c]const c.AVCodec = null;
        const idx = av.av_find_best_stream(fmt_ctx, c.AVMEDIA_TYPE_AUDIO, -1, -1, &codec, 0);
        if (idx < 0 or codec == null) return error.NoAudio; // nessun audio: video muto
        const stream = fmt_ctx.*.streams[@intCast(idx)];

        const codec_ctx = av.avcodec_alloc_context3(codec) orelse return error.AllocFailed;
        var cc_free = codec_ctx;
        errdefer av.avcodec_free_context(&cc_free);
        if (av.avcodec_parameters_to_context(codec_ctx, stream.*.codecpar) < 0) return error.CodecParamsFailed;
        if (av.avcodec_open2(codec_ctx, codec, null) < 0) return error.CodecOpenFailed;

        // swresample → f32 interleaved 48k stereo. Il layout di ingresso è quello
        // REALE del codec quando è valido (5.1(side) ≠ 5.1: il default sbaglierebbe
        // il mapping dei canali); il default per numero di canali è solo fallback.
        var in_layout: c.AVChannelLayout = undefined;
        if (av.av_channel_layout_check(&codec_ctx.*.ch_layout) != 0) {
            if (av.av_channel_layout_copy(&in_layout, &codec_ctx.*.ch_layout) < 0) return error.ChannelLayoutFailed;
        } else {
            const in_ch: c_int = if (codec_ctx.*.ch_layout.nb_channels > 0) codec_ctx.*.ch_layout.nb_channels else 2;
            av.av_channel_layout_default(&in_layout, in_ch);
        }
        // La copia può allocare (layout custom); swr ne fa una propria copia.
        defer av.av_channel_layout_uninit(&in_layout);
        var out_layout: c.AVChannelLayout = undefined;
        av.av_channel_layout_default(&out_layout, OUT_CH);
        var swr: ?*c.SwrContext = null;
        errdefer av.swr_free(&swr); // no-op se null; copre anche swr_init fallita
        if (av.swr_alloc_set_opts2(&swr, &out_layout, c.AV_SAMPLE_FMT_FLT, OUT_RATE, &in_layout, codec_ctx.*.sample_fmt, codec_ctx.*.sample_rate, 0, null) < 0) return error.SwrSetupFailed;
        if (swr == null or av.swr_init(swr) < 0) return error.SwrInitFailed;

        const frame = av.av_frame_alloc() orelse return error.AllocFailed;
        var f_free = frame;
        errdefer av.av_frame_free(&f_free);
        const packet = av.av_packet_alloc() orelse return error.AllocFailed;
        var p_free = packet;
        errdefer av.av_packet_free(&p_free);

        var dev = try DeviceOut.open(@intCast(OUT_RATE), @intCast(OUT_CH));
        errdefer dev.close();

        const tb = stream.*.time_base;
        const time_base: f64 = if (tb.den != 0) @as(f64, @floatFromInt(tb.num)) / @as(f64, @floatFromInt(tb.den)) else 0;

        // Durata: preferisci quella del container (AV_TIME_BASE = 1e6), poi lo stream
        // (nel suo time_base). 0 se ignota → timeline senza durata (solo posizione).
        var duration_s: f64 = 0;
        if (fmt_ctx.*.duration > 0) {
            duration_s = @as(f64, @floatFromInt(fmt_ctx.*.duration)) / 1_000_000.0;
        } else if (stream.*.duration > 0 and time_base > 0) {
            duration_s = @as(f64, @floatFromInt(stream.*.duration)) * time_base;
        }

        const self = try gpa.create(AudioPlayer);
        errdefer gpa.destroy(self); // spawn fallito → gli errdefer sopra liberano libav+dev
        self.* = .{
            .fmt_ctx = fmt_ctx,
            .intr = intr,
            .codec_ctx = codec_ctx,
            .frame = frame,
            .packet = packet,
            .swr = swr,
            .stream_idx = idx,
            .time_base = time_base,
            .in_rate = codec_ctx.*.sample_rate,
            .dev = dev,
            .gpa = gpa,
            .duration_s = duration_s,
            .origin_s = origin orelse player.containerOrigin(fmt_ctx),
        };
        self.playing.store(playing, .monotonic); // prima del thread: nessun campione sfugge
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        return self;
    }

    /// Posizione audio riprodotta in secondi (clock master per il video). Valore
    /// GREZZO: salta a passi di ~20 ms (un blocco audio per volta). Il video lo usa
    /// come riferimento ma avanza col wall-clock correggendo la deriva verso questo,
    /// così la cadenza dei frame resta regolare (vedi `advanceVideo`).
    pub fn clockSeconds(self: *const AudioPlayer) f64 {
        return @as(f64, @floatFromInt(self.clock_ms.load(.monotonic))) / 1000.0;
    }

    pub fn setPlaying(self: *AudioPlayer, on: bool) void {
        self.playing.store(on, .monotonic);
    }

    /// Alza o abbassa l'audio di `semis` semitoni a durata invariata (0 = originale),
    /// dal prossimo blocco. Vedi `pitch_shift.zig`.
    pub fn setPitch(self: *AudioPlayer, semis: i8) void {
        self.pitch.store(semis, .monotonic);
    }

    /// Capacità del ring dell'oscilloscopio e cadenza di uscita: servono al
    /// visualizzatore per ancorare la testina di lettura entro i campioni validi.
    pub const scope_capacity: usize = scope_len;
    pub const scope_rate: f64 = 48_000.0;

    /// Totale campioni (mono) scritti finora nel ring: indice assoluto del prossimo.
    pub fn scopeWritten(self: *const AudioPlayer) usize {
        return self.scope_w.load(.monotonic);
    }

    /// Copia `dst.len` campioni mono che TERMINANO all'indice assoluto `end_abs`
    /// (dal più vecchio al più recente). Le posizioni che precedono l'inizio del
    /// prodotto restano a 0. Il chiamante deve tenere `end_abs` entro la finestra
    /// valida del ring (`[scopeWritten - scope_capacity, scopeWritten]`); oltre, i
    /// campioni sarebbero già sovrascritti.
    pub fn copyScopeAt(self: *const AudioPlayer, dst: []f32, end_abs: usize) void {
        const n = dst.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const back = n - i; // 1 = campione a `end_abs`
            dst[i] = if (back > end_abs) 0 else self.scope[(end_abs - back) & (scope_len - 1)];
        }
    }

    pub fn seek(self: *AudioPlayer, seconds: f64) void {
        self.seek_ms.store(@intFromFloat(@max(0, seconds) * 1000.0), .monotonic);
    }

    /// Ferma il thread e libera tutto (idempotente lato chiamante: `video.zig`
    /// lo chiama una volta e azzera il puntatore).
    pub fn stopAndDestroy(self: *AudioPlayer) void {
        self.stop.store(true, .monotonic);
        self.intr.trigger(); // una lettura ferma sulla rete torna subito
        self.dev.interrupt(); // sblocca una playRaw ferma su PipeWire/WASAPI/CoreAudio/waveOut (#91)
        if (self.thread) |t| t.join();
        self.thread = null;
        self.teardown();
        self.gpa.destroy(self);
    }

    fn teardown(self: *AudioPlayer) void {
        self.dev.close();
        av.swr_free(&self.swr);
        av.av_packet_free(&self.packet);
        av.av_frame_free(&self.frame);
        av.avcodec_free_context(&self.codec_ctx);
        av.avformat_close_input(&self.fmt_ctx);
        self.intr.destroy();
    }

    fn threadMain(self: *AudioPlayer) void {
        var submitted: i64 = 0; // frame a 48k sottomessi al device
        // Buffer di conversione riusato (cresce al bisogno).
        var out: std.ArrayListUnmanaged(f32) = .empty;
        defer out.deinit(self.gpa);
        // Cambio di tonalità. Entra in gioco alla prima tonalità diversa da 0 e da lì
        // resta (a 0 l'uscita è l'ingresso, e tornarci non fa saltare nulla) fino al
        // seek o al riavvolgimento successivo, che lo svuotano comunque.
        var shifter: PitchShifter = .{};
        defer shifter.deinit(self.gpa);
        var shifting = false;
        var shifted: std.ArrayListUnmanaged(f32) = .empty;
        defer shifted.deinit(self.gpa);
        // Coda già spinta fuori a fine file (vedi sotto): una volta per giro.
        var drained = false;

        while (!self.stop.load(.monotonic)) {
            const sk = self.seek_ms.swap(-1, .monotonic);
            if (sk >= 0) {
                // Da zero si va all'inizio del file, non a `origin_s` (vedi `Player.seek`).
                const ts: i64 = if (self.time_base > 0 and sk > 0) @intFromFloat((@as(f64, @floatFromInt(sk)) / 1000.0 + self.origin_s) / self.time_base) else 0;
                _ = av.av_seek_frame(self.fmt_ctx, self.stream_idx, ts, c.AVSEEK_FLAG_BACKWARD);
                av.avcodec_flush_buffers(self.codec_ctx);
                // `submitted` qui è provvisorio: si riallinea sul pts reale del primo
                // frame valido (>= soglia) più sotto, scartando i frame pre-seek.
                self.skip_until_s = @as(f64, @floatFromInt(sk)) / 1000.0;
                submitted = @divTrunc(sk * OUT_RATE, 1000);
                self.clock_ms.store(sk, .monotonic);
                shifter.reset();
                shifting = false;
                drained = false;
            }
            if (!self.playing.load(.monotonic)) {
                sleepMs(10);
                continue;
            }
            // Legge/decodifica un frame audio; a EOF fa loop (come il video).
            const got = self.decodeOne() catch |e| {
                // Errore di lettura (rete): si riprova da dove si era, con calma.
                sleepMs(if (e == error.Read) read_retry_ms else 5);
                continue;
            };
            if (!got) {
                // Fine file: ciò che è ancora dentro il cambio di tonalità (~100 ms)
                // esce adesso, prima del riavvolgimento o dell'attesa.
                if (shifting and !drained) {
                    drained = true;
                    shifted.clearRetainingCapacity();
                    shifter.drain(self.gpa, &shifted) catch {};
                    if (shifted.items.len > 0) submitted = self.play(shifted.items, submitted);
                }
                // Clock master di un video (loop=false): NON riavvolgere da soli —
                // tieni il clock all'ultimo valore e attendi il seek(0) coordinato
                // dal present. Altrimenti il video si pianta (vedi campo `loop`).
                if (!self.loop.load(.monotonic)) {
                    sleepMs(8);
                    continue;
                }
                // Un giro intero senza un solo frame (WAV di solo header, download
                // troncato, lettura che fallisce sempre): senza attesa questo ciclo
                // teneva un core al 100%, o martellava di richieste uno stream remoto.
                if (!self.produced) sleepMs(empty_loop_ms);
                self.produced = false;
                _ = av.av_seek_frame(self.fmt_ctx, self.stream_idx, 0, c.AVSEEK_FLAG_BACKWARD);
                av.avcodec_flush_buffers(self.codec_ctx);
                // Come all'avvio: riancora `submitted` al pts reale del primo frame
                // dopo il riavvolgimento (0 provvisorio), non assumere pts 0.
                submitted = 0;
                self.skip_until_s = 0;
                shifter.reset();
                shifting = false;
                drained = false;
                continue;
            }
            self.produced = true;
            // Post-seek: scarta i frame del keyframe precedente (pts < soglia) e
            // riallinea `submitted` al pts reale del primo frame buono, così il
            // clock conta solo campioni davvero riprodotti.
            if (self.skip_until_s >= 0) {
                const pts_s = self.framePtsSeconds();
                if (pts_s >= 0 and pts_s < self.skip_until_s) continue;
                // Dall'inizio (avvio, riavvolgimento, seek a 0) vale l'inizio dello
                // stream secondo il demuxer, cioè il pts del primo packet: un decoder
                // con ritardo dà al suo primo frame (che contiene l'audio da 0) il pts
                // di un packet successivo (WMA: 0,086 s), e l'orologio partiva avanti.
                const start_s = if (self.skip_until_s == 0) self.streamStartSeconds() else -1;
                const base_s: f64 = if (start_s >= 0) start_s else if (pts_s >= 0) pts_s else self.skip_until_s;
                submitted = @intFromFloat(base_s * @as(f64, @floatFromInt(OUT_RATE)));
                self.skip_until_s = -1;
            }
            const n = self.convert(&out) catch continue;
            if (n == 0) continue;
            var block = out.items[0 .. n * @as(usize, OUT_CH)];
            const semis = self.pitch.load(.monotonic);
            if (semis != 0 and !shifting) {
                shifter.reset();
                shifting = true;
            }
            if (shifting) {
                shifter.setSemitones(semis);
                shifted.clearRetainingCapacity();
                if (shifter.process(self.gpa, block, &shifted)) {
                    block = shifted.items;
                } else |_| {
                    // Memoria finita: si suona il blocco così com'è e si riparte da capo.
                    shifter.reset();
                    shifting = false;
                }
                if (block.len == 0) continue; // il cambio di tonalità sta ancora accumulando
            }
            submitted = self.play(block, submitted);
        }
    }

    /// Suona `block` (frame stereo interleaved, già alla tonalità voluta), lo passa
    /// all'oscilloscopio e aggiorna il clock. Ritorna `submitted` più i frame suonati.
    fn play(self: *AudioPlayer, block: []const f32, submitted_before: i64) i64 {
        const n = block.len / @as(usize, OUT_CH);
        // Tap oscilloscopio: downmix mono di questo blocco nel ring PRIMA del play
        // bloccante, così il visualizzatore vede i campioni appena decodificati.
        {
            var w = self.scope_w.load(.monotonic);
            var si: usize = 0;
            while (si < n) : (si += 1) {
                const l = block[si * @as(usize, OUT_CH)];
                const r = block[si * @as(usize, OUT_CH) + 1];
                self.scope[w & (scope_len - 1)] = (l + r) * 0.5;
                w += 1;
            }
            self.scope_w.store(w, .monotonic);
        }

        // Sottomissione diretta dal buffer: bloccante → pacing real-time
        // (backpressure), senza alloc+copy di un blocco per giro.
        self.dev.playRaw(block);

        // Un frame suonato vale un frame del brano anche col cambio di tonalità
        // (durata invariata): il conto resta in tempo del brano.
        const submitted = submitted_before + @as(i64, @intCast(n));
        // Latenza reale dal backend quando disponibile (letta DOPO il play,
        // quindi già comprensiva del blocco appena accodato), stima altrimenti.
        const lat_frames: i64 = if (self.dev.latencyFrames()) |lf|
            @intCast(lf)
        else
            @intFromFloat(LATENCY_S * @as(f64, @floatFromInt(OUT_RATE)));
        const played_ms = @divTrunc((submitted - lat_frames) * 1000, OUT_RATE);
        self.clock_ms.store(@max(0, played_ms), .monotonic);
        return submitted;
    }

    /// Pts del frame corrente in secondi, -1 se il container non lo fornisce
    /// (in quel caso il filtro post-seek non può scartare: si ripiega sulla soglia).
    /// Inizio dello stream audio secondo il demuxer (pts del primo packet), in
    /// secondi, mai negativo (un edit list AAC lo porta poco sotto 0); -1 se ignoto.
    fn streamStartSeconds(self: *const AudioPlayer) f64 {
        const ts = self.fmt_ctx.*.streams[@intCast(self.stream_idx)].*.start_time;
        if (ts == c.AV_NOPTS_VALUE or self.time_base <= 0) return -1;
        return @max(0, @as(f64, @floatFromInt(ts)) * self.time_base - self.origin_s);
    }

    fn framePtsSeconds(self: *const AudioPlayer) f64 {
        const ts = self.frame.*.best_effort_timestamp;
        if (ts == c.AV_NOPTS_VALUE or self.time_base <= 0) return -1;
        return @max(0, @as(f64, @floatFromInt(ts)) * self.time_base - self.origin_s);
    }

    /// Decodifica il prossimo frame audio in `self.frame`. `false` a fine file.
    fn decodeOne(self: *AudioPlayer) !bool {
        while (true) {
            const r = av.avcodec_receive_frame(self.codec_ctx, self.frame);
            if (r == 0) return true;
            if (r != c.AVERROR(c.EAGAIN) and r != c.AVERROR_EOF) return error.Decode;
            // Serve un altro packet.
            const rr = av.av_read_frame(self.fmt_ctx, self.packet);
            if (rr < 0) {
                // Solo AVERROR_EOF è la fine del file. Un altro errore (rete che
                // cade un attimo) si riprova senza riavvolgere: prima faceva
                // ripartire il brano da zero. Se dura (`max_read_errors` tentativi,
                // qualche secondo) il flusso è perso e vale come fine.
                if (rr != c.AVERROR_EOF and !self.stop.load(.monotonic)) {
                    self.read_errors += 1;
                    if (self.read_errors < max_read_errors) return error.Read;
                }
                self.read_errors = 0;
                _ = av.avcodec_send_packet(self.codec_ctx, null); // flush
                const r2 = av.avcodec_receive_frame(self.codec_ctx, self.frame);
                return r2 == 0;
            }
            defer av.av_packet_unref(self.packet);
            self.read_errors = 0;
            if (self.packet.*.stream_index != self.stream_idx) continue;
            _ = av.avcodec_send_packet(self.codec_ctx, self.packet);
        }
    }

    /// Ricampiona `self.frame` in `out` (f32 interleaved). Ritorna i frame/canale.
    fn convert(self: *AudioPlayer, out: *std.ArrayListUnmanaged(f32)) !usize {
        const max_out: usize = @intCast(@divTrunc(@as(i64, self.frame.*.nb_samples) * OUT_RATE, @max(self.in_rate, 1)) + 256);
        try out.resize(self.gpa, max_out * @as(usize, OUT_CH));
        var out_ptr: [*c]u8 = @ptrCast(out.items.ptr);
        const n = av.swr_convert(self.swr, &out_ptr, @intCast(max_out), @ptrCast(self.frame.*.extended_data), self.frame.*.nb_samples);
        if (n < 0) return error.Resample;
        return @intCast(n);
    }
};
