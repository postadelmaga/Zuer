//! Motore video basato su FFmpeg (`decoders/player.zig`): ripiego quando manca
//! libmpv o l'init EGL/mpv fallisce, e motore principale su Windows e macOS.
//! Importato solo a livello di TIPO quando `build_options.video` (`-Dffmpeg`) è
//! attivo, così `-Dffmpeg=false` non analizza `player.zig`.
//!
//! Un thread dedicato per sessione decodifica in anticipo nella coda SPSC di
//! `VideoDecoder` con il `pts` di ogni frame; alla chiusura `Player.interrupt()`
//! sblocca eventuali letture di rete prima del `join`.

const std = @import("std");
const builtin = @import("builtin");
const player_mod = @import("decoders/player.zig");
const vd = @import("video_decoder.zig");

const VideoDecoder = vd.VideoDecoder;
const CAP = vd.CAP;

/// Pausa dopo un errore di decodifica (packet corrotto) prima di riprovare.
const ERROR_RETRY_MS: u64 = 4;

/// Stato specifico della sessione FFmpeg dentro `VideoDecoder`.
pub const Session = struct {
    player: player_mod.Player,
    thread: ?std.Thread = null,
    /// Copiata all'avvio così il present la legge senza toccare il motore.
    duration_s: f64,
    // Fine stream (FFmpeg): il thread smette di produrre e attende un seek. Il
    // LOOP è guidato dal consumatore (che deve riavvolgere anche l'audio).
    eof: std.atomic.Value(bool) = .init(false),
    /// Epoca (`gen`) in cui il produttore ha visto la fine. `eof` da solo non
    /// basta: fra un `seekAndFlush` e il momento in cui il produttore lo esegue,
    /// può ancora arrivare (o restare) la fine della posizione VECCHIA.
    eof_gen: std.atomic.Value(u32) = .init(0),

    /// Ferma e joina il thread di decodifica, poi chiude il `Player`.
    pub fn stop(self: *Session) void {
        // Una lettura ferma sulla rete torna subito invece di bloccare il join.
        self.player.interrupt();
        if (self.thread) |t| t.join();
        self.thread = null;
        self.player.deinit();
    }

    pub fn originSeconds(self: *const Session) f64 {
        return self.player.origin_s;
    }

    pub fn durationSeconds(self: *const Session) f64 {
        return self.duration_s;
    }

    pub fn clearEof(self: *Session) void {
        self.eof.store(false, .monotonic);
    }

    /// True quando lo stream è finito e la coda (dei frame ancora validi) è vuota:
    /// il consumatore usa questo per il loop quando la durata è ignota.
    pub fn drained(self: *const Session, dec: *const VideoDecoder) bool {
        if (!self.eof.load(.monotonic)) return false;
        if (self.eof_gen.load(.monotonic) != dec.gen.load(.monotonic)) return false;
        return dec.head.load(.monotonic) == dec.tail.load(.acquire);
    }
};

/// Apre la sorgente con FFmpeg, decodifica il primo frame (poster), semina lo
/// slot 0 della coda e avvia il thread produttore.
pub fn start(path_z: [*:0]const u8, gpa: std.mem.Allocator, max_dim: usize) !VideoDecoder.StartResult {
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

    const self = try gpa.create(VideoDecoder);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .max_dim = max_dim,
        .frame_rate = p.frame_rate,
        .src_w = @intCast(@max(p.codec_ctx.*.width, 0)),
        .src_h = @intCast(@max(p.codec_ctx.*.height, 0)),
        .engine = .{ .ffmpeg = .{
            .player = p,
            .duration_s = p.duration_s,
        } },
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
