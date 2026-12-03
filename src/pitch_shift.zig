//! Cambio di tonalità a durata invariata, in streaming: l'audio di `AudioPlayer`
//! (f32 stereo interleaved a 48 kHz) alzato o abbassato di semitoni. Più la mappa
//! delle note con cui `MidiPlayer` traspone i MIDI.
//!
//! Due stadi:
//! 1. **ricampionamento** (Catmull-Rom) che legge l'ingresso a passo
//!    `ratio = 2^(semitoni/12)`: tono × ratio, durata ÷ ratio;
//! 2. **WSOLA** (come il TDStretch di SoundTouch) con tempo `1/ratio`, che riporta
//!    la durata a quella di partenza senza toccare il tono. L'uscita è fatta di
//!    sequenze di 40-90 ms: ognuna parte dal punto, entro ±9 ms da quello nominale,
//!    che meglio continua la precedente (correlazione sul mono), e le due si
//!    sfumano su 8 ms.
//!
//! Un frame d'uscita vale un frame d'ingresso nel tempo del brano (a meno della
//! finestra di ricerca): chi conta i frame usciti per il suo orologio resta in
//! pari. Dentro restano ~100 ms d'ingresso, che a fine brano escono con `drain`.
//!
//! A 0 semitoni lo stadio 1 copia e lo stadio 2 sceglie sempre il punto nominale
//! (lì la correlazione è massima e la finestra non penalizza): l'uscita coincide
//! con l'ingresso, quindi tornare a 0 non richiede di smontare nulla.

const std = @import("std");

/// Escursione massima, in semitoni, in su e in giù: un'ottava.
pub const max_semitones: i8 = 12;

const sample_rate: f64 = 48_000;
const channels = 2;

/// Sovrapposizione fra due sequenze (8 ms).
const overlap: usize = 384;
/// Metà della finestra di ricerca attorno al punto nominale (9 ms).
const half_seek: usize = 432;

/// Rapporto di frequenza di `semis` semitoni temperati.
pub fn ratioOf(semis: i8) f64 {
    return std.math.pow(f64, 2.0, @as(f64, @floatFromInt(semis)) / 12.0);
}

pub const PitchShifter = struct {
    semis: i8 = 0,
    ratio: f64 = 1,

    /// Stadio 1: frame d'ingresso non ancora consumati e posizione di lettura (in
    /// frame, frazionaria) dentro di essi.
    rs_in: std.ArrayListUnmanaged(f32) = .empty,
    rs_pos: f64 = 0,

    /// Stadio 2: ingresso del WSOLA. I primi `half_seek` frame sono storia (il punto
    /// nominale della prossima sequenza sta lì dopo).
    st_in: std.ArrayListUnmanaged(f32) = .empty,
    /// Gli `overlap` frame che continuano l'ultima sequenza uscita: la prossima ci si
    /// sfuma sopra.
    mid: [overlap * channels]f32 = @splat(0),
    mid_mono: [overlap]f32 = @splat(0),
    beginning: bool = true,
    skip_fract: f64 = 0,

    /// Frame entrati e usciti dall'ultimo `reset`, in tempo del brano: `drain` fa
    /// uscire la differenza.
    in_total: u64 = 0,
    out_total: u64 = 0,

    pub fn deinit(self: *PitchShifter, gpa: std.mem.Allocator) void {
        self.rs_in.deinit(gpa);
        self.st_in.deinit(gpa);
        self.* = undefined;
    }

    /// Svuota tutto (dopo un seek o un riavvolgimento): la prossima uscita parte dal
    /// prossimo ingresso. Tiene la tonalità e la memoria già presa.
    pub fn reset(self: *PitchShifter) void {
        self.rs_in.clearRetainingCapacity();
        self.rs_pos = 0;
        self.st_in.clearRetainingCapacity();
        self.beginning = true;
        self.skip_fract = 0;
        self.in_total = 0;
        self.out_total = 0;
    }

    /// Cambia tonalità al volo, senza svuotare: la sequenza successiva usa già quella
    /// nuova.
    pub fn setSemitones(self: *PitchShifter, semis: i8) void {
        const s = std.math.clamp(semis, -max_semitones, max_semitones);
        if (s == self.semis) return;
        self.semis = s;
        self.ratio = ratioOf(s);
    }

    /// Accoda `in` (frame stereo interleaved) e appende a `out` ciò che è pronto:
    /// spesso niente, a volte una sequenza intera.
    pub fn process(self: *PitchShifter, gpa: std.mem.Allocator, in: []const f32, out: *std.ArrayListUnmanaged(f32)) !void {
        self.in_total += in.len / channels;
        self.out_total += try self.run(gpa, in, out);
    }

    /// Fine del brano: spinge fuori con del silenzio ciò che è rimasto dentro, fino a
    /// pareggiare i frame entrati.
    pub fn drain(self: *PitchShifter, gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(f32)) !void {
        if (self.out_total >= self.in_total) return;
        const want: usize = @intCast(self.in_total - self.out_total);
        const start = out.items.len;
        const zeros: [1024 * channels]f32 = @splat(0);
        // Ogni giro fa uscire in media 1024 frame: il tetto è solo una cintura.
        var rounds: usize = 0;
        while ((out.items.len - start) / channels < want and rounds < 64) : (rounds += 1) {
            _ = try self.run(gpa, &zeros, out);
        }
        const got = @min(want, (out.items.len - start) / channels);
        out.shrinkRetainingCapacity(start + got * channels);
        self.out_total += got;
    }

    /// I due stadi su `in`; ritorna i frame appesi a `out`.
    fn run(self: *PitchShifter, gpa: std.mem.Allocator, in: []const f32, out: *std.ArrayListUnmanaged(f32)) !usize {
        if (self.st_in.items.len == 0) {
            // Storia vuota davanti al primo punto nominale: la ricerca può guardare indietro.
            try self.st_in.appendNTimes(gpa, 0, half_seek * channels);
        }
        try self.rs_in.appendSlice(gpa, in);
        try self.resample(gpa);
        return self.stretch(gpa, out);
    }

    /// Stadio 1: da `rs_in` a `st_in`, letto a passo `ratio`.
    fn resample(self: *PitchShifter, gpa: std.mem.Allocator) !void {
        const x = self.rs_in.items;
        const frames = x.len / channels;
        const ahead = @as(f64, @floatFromInt(frames)) - self.rs_pos;
        if (ahead > 0) try self.st_in.ensureUnusedCapacity(gpa, (@as(usize, @intFromFloat(ahead / self.ratio)) + 2) * channels);
        while (true) {
            const i: usize = @intFromFloat(@floor(self.rs_pos));
            if (i + 2 >= frames) break;
            const t: f32 = @floatCast(self.rs_pos - @as(f64, @floatFromInt(i)));
            const im1 = if (i == 0) 0 else i - 1;
            inline for (0..channels) |ch| {
                const x0 = x[im1 * channels + ch];
                const x1 = x[i * channels + ch];
                const x2 = x[(i + 1) * channels + ch];
                const x3 = x[(i + 2) * channels + ch];
                try self.st_in.append(gpa, catmullRom(x0, x1, x2, x3, t)); // capacità già presa
            }
            self.rs_pos += self.ratio;
        }
        // Si tiene un frame prima di quello corrente (serve a Catmull-Rom).
        const cur: usize = @intFromFloat(@floor(self.rs_pos));
        const drop = @min(if (cur > 0) cur - 1 else 0, frames);
        if (drop > 0) {
            std.mem.copyForwards(f32, x[0 .. x.len - drop * channels], x[drop * channels ..]);
            self.rs_in.shrinkRetainingCapacity(x.len - drop * channels);
            self.rs_pos -= @floatFromInt(drop);
        }
    }

    /// Stadio 2: da `st_in` a `out`, tempo `1/ratio`. Ritorna i frame usciti.
    fn stretch(self: *PitchShifter, gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(f32)) !usize {
        const tempo = 1.0 / self.ratio;
        const seq = sequenceFrames(tempo);
        const nominal_skip = tempo * @as(f64, @floatFromInt(seq - overlap));
        var emitted: usize = 0;
        while (true) {
            const x = self.st_in.items;
            const frames = x.len / channels;
            const skip_need: usize = @intFromFloat(@ceil(self.skip_fract + nominal_skip));
            if (frames < @max(2 * half_seek + seq, skip_need + 1)) break;

            var s: usize = half_seek;
            if (self.beginning) {
                self.beginning = false;
                try out.appendSlice(gpa, x[s * channels .. (s + overlap) * channels]);
            } else {
                s = self.bestStart(x);
                const dst = try out.addManyAsSlice(gpa, overlap * channels);
                for (0..overlap) |k| {
                    const w: f32 = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(overlap));
                    inline for (0..channels) |ch| {
                        const a = self.mid[k * channels + ch];
                        const b = x[(s + k) * channels + ch];
                        dst[k * channels + ch] = a + (b - a) * w;
                    }
                }
            }
            try out.appendSlice(gpa, x[(s + overlap) * channels .. (s + seq - overlap) * channels]);
            emitted += seq - overlap;
            @memcpy(&self.mid, x[(s + seq - overlap) * channels .. (s + seq) * channels]);
            for (&self.mid_mono, 0..) |*m, k| m.* = self.mid[k * channels] + self.mid[k * channels + 1];

            self.skip_fract += nominal_skip;
            const skip: usize = @intFromFloat(@floor(self.skip_fract));
            self.skip_fract -= @floatFromInt(skip);
            std.mem.copyForwards(f32, x[0 .. x.len - skip * channels], x[skip * channels ..]);
            self.st_in.shrinkRetainingCapacity(x.len - skip * channels);
        }
        return emitted;
    }

    /// Inizio della prossima sequenza, in `[0, 2·half_seek)`: dove l'ingresso somiglia
    /// di più (correlazione normalizzata sul mono) alla continuazione dell'ultima
    /// sequenza. Il punto nominale `half_seek` vince i pari; lontano da lui si
    /// penalizza fino al 25%, per non saltare senza motivo.
    fn bestStart(self: *const PitchShifter, x: []const f32) usize {
        const V = @Vector(8, f32);
        var mono: [2 * half_seek + overlap]f32 = undefined;
        for (&mono, 0..) |*m, k| m.* = x[k * channels] + x[k * channels + 1];

        const half_f: f32 = @floatFromInt(half_seek);
        var best: usize = half_seek;
        var best_score: f32 = -std.math.inf(f32);
        // Energia della finestra che scorre: aggiornata di un campione per passo.
        var energy: f32 = 0;
        for (mono[0..overlap]) |v| energy += v * v;
        for (0..2 * half_seek) |s| {
            if (s > 0) {
                const gone = mono[s - 1];
                const came = mono[s + overlap - 1];
                energy = @max(0, energy - gone * gone + came * came);
            }
            var acc: V = @splat(0);
            var k: usize = 0;
            while (k < overlap) : (k += 8) {
                const a: V = self.mid_mono[k..][0..8].*;
                const b: V = mono[s + k ..][0..8].*;
                acc += a * b;
            }
            const corr = @reduce(.Add, acc);
            const off = (@as(f32, @floatFromInt(s)) - half_f) / half_f;
            const score = corr / @sqrt(energy + 1e-9) * (1.0 - 0.25 * off * off);
            if (score > best_score or (score == best_score and s == half_seek)) {
                best_score = score;
                best = s;
            }
        }
        return best;
    }
};

comptime {
    if (overlap % 8 != 0) @compileError("overlap deve essere multiplo di 8 (vettori)");
}

/// Lunghezza delle sequenze secondo il tempo, come la tabella di SoundTouch: 90 ms
/// a tempo 0,5, 40 ms a tempo 2.
fn sequenceFrames(tempo: f64) usize {
    const ms = std.math.clamp(106.67 - 33.33 * tempo, 40.0, 90.0);
    return @intFromFloat(@round(ms * sample_rate / 1000.0));
}

fn catmullRom(x0: f32, x1: f32, x2: f32, x3: f32, t: f32) f32 {
    return x1 + 0.5 * t * (x2 - x0 + t * (2.0 * x0 - 5.0 * x1 + 4.0 * x2 - x3 + t * (3.0 * (x1 - x2) + x3 - x0)));
}

/// Trasposizione dei MIDI. Ricorda la nota suonata per ogni (canale, tasto)
/// premuto, così il note-off spegne quella giusta anche se nel frattempo la
/// tonalità è cambiata. Le percussioni (canale 10) non si traspongono.
pub const NoteMap = struct {
    on: [16][128]u8 = @splat(@as([128]u8, @splat(none))),

    const none: u8 = 0xFF;
    const drums: u8 = 9;

    /// La nota da suonare per un note-on, entro 0-127.
    pub fn noteOn(self: *NoteMap, channel: u8, key: u8, semis: i8) u8 {
        const ch = channel & 15;
        const k = key & 127;
        const played: u8 = if (ch == drums) k else @intCast(std.math.clamp(@as(i16, k) + semis, 0, 127));
        self.on[ch][k] = played;
        return played;
    }

    /// La nota da spegnere per un note-off: quella accesa da quel tasto.
    pub fn noteOff(self: *NoteMap, channel: u8, key: u8) u8 {
        const ch = channel & 15;
        const k = key & 127;
        const played = self.on[ch][k];
        self.on[ch][k] = none;
        return if (played == none) k else played;
    }

    pub fn clear(self: *NoteMap) void {
        self.* = .{};
    }
};

// ── Test ────────────────────────────────────────────────────────────────────

fn sine(gpa: std.mem.Allocator, freq: f64, frames: usize) ![]f32 {
    const buf = try gpa.alloc(f32, frames * channels);
    for (0..frames) |i| {
        const v: f32 = @floatCast(0.5 * @sin(2.0 * std.math.pi * freq * @as(f64, @floatFromInt(i)) / sample_rate));
        buf[i * channels] = v;
        buf[i * channels + 1] = v;
    }
    return buf;
}

/// Frequenza dominante del canale sinistro, dagli attraversamenti dello zero in
/// salita (su un seno puro basta).
fn zeroCrossFreq(x: []const f32) f64 {
    const frames = x.len / channels;
    var first: ?usize = null;
    var last: usize = 0;
    var n: usize = 0;
    for (1..frames) |i| {
        if (x[(i - 1) * channels] < 0 and x[i * channels] >= 0) {
            if (first == null) first = i else n += 1;
            last = i;
        }
    }
    const f = first orelse return 0;
    if (n == 0) return 0;
    return @as(f64, @floatFromInt(n)) * sample_rate / @as(f64, @floatFromInt(last - f));
}

/// Fa passare `in` a blocchi di `block` frame, come i frame decodificati di
/// `AudioPlayer`, poi `drain`.
fn runBlocks(gpa: std.mem.Allocator, ps: *PitchShifter, in: []const f32, block: usize, out: *std.ArrayListUnmanaged(f32)) !void {
    var i: usize = 0;
    while (i < in.len) : (i += block * channels) {
        try ps.process(gpa, in[i..@min(in.len, i + block * channels)], out);
    }
    try ps.drain(gpa, out);
}

test "a 0 semitoni l'uscita è l'ingresso" {
    const gpa = std.testing.allocator;
    const in = try sine(gpa, 437.0, 48_000);
    defer gpa.free(in);
    // Rumore deterministico sopra il seno: la correlazione non ha periodi esatti.
    var prng = std.Random.DefaultPrng.init(7);
    for (in) |*v| v.* += (prng.random().float(f32) - 0.5) * 0.1;
    var ps: PitchShifter = .{};
    defer ps.deinit(gpa);
    var out: std.ArrayListUnmanaged(f32) = .empty;
    defer out.deinit(gpa);
    try runBlocks(gpa, &ps, in, 1152, &out);
    try std.testing.expectEqual(in.len, out.items.len);
    for (in, out.items) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-5);
}

test "un'ottava su e un semitono giù: tono giusto, durata uguale" {
    const gpa = std.testing.allocator;
    const in = try sine(gpa, 440.0, 96_000);
    defer gpa.free(in);
    for ([_]i8{ 12, -1, 3, -12 }) |semis| {
        var ps: PitchShifter = .{};
        defer ps.deinit(gpa);
        ps.setSemitones(semis);
        var out: std.ArrayListUnmanaged(f32) = .empty;
        defer out.deinit(gpa);
        try runBlocks(gpa, &ps, in, 1024, &out);
        try std.testing.expectEqual(in.len, out.items.len);
        // Lontano dai bordi (inizio e coda di silenzio del drain).
        const f = zeroCrossFreq(out.items[9600 * channels .. 86_400 * channels]);
        const want = 440.0 * ratioOf(semis);
        try std.testing.expectApproxEqRel(want, f, 0.01);
    }
}

test "cambio di tonalità a metà, senza svuotare" {
    const gpa = std.testing.allocator;
    const in = try sine(gpa, 440.0, 96_000);
    defer gpa.free(in);
    var ps: PitchShifter = .{};
    defer ps.deinit(gpa);
    ps.setSemitones(2);
    var out: std.ArrayListUnmanaged(f32) = .empty;
    defer out.deinit(gpa);
    const mid = in.len / 2;
    var i: usize = 0;
    while (i < in.len) : (i += 1024 * channels) {
        if (i >= mid) ps.setSemitones(-2);
        try ps.process(gpa, in[i..@min(in.len, i + 1024 * channels)], &out);
    }
    try ps.drain(gpa, &out);
    try std.testing.expectEqual(in.len, out.items.len);
    // Prima e dopo il cambio, lontano dal punto in cui avviene (~100 ms di ritardo).
    try std.testing.expectApproxEqRel(440.0 * ratioOf(2), zeroCrossFreq(out.items[4800 * channels .. 40_000 * channels]), 0.01);
    try std.testing.expectApproxEqRel(440.0 * ratioOf(-2), zeroCrossFreq(out.items[62_000 * channels .. 90_000 * channels]), 0.01);
    for (out.items) |v| try std.testing.expect(@abs(v) <= 0.6);
}

test "le note si spengono come si sono accese" {
    var m: NoteMap = .{};
    try std.testing.expectEqual(@as(u8, 62), m.noteOn(0, 60, 2));
    // La tonalità cambia mentre il tasto è giù: si spegne comunque il 62.
    try std.testing.expectEqual(@as(u8, 62), m.noteOff(0, 60));
    // Percussioni intatte, estremi entro 0-127.
    try std.testing.expectEqual(@as(u8, 36), m.noteOn(9, 36, 5));
    try std.testing.expectEqual(@as(u8, 127), m.noteOn(1, 125, 12));
    try std.testing.expectEqual(@as(u8, 0), m.noteOn(1, 3, -12));
    // Note-off senza note-on: il tasto stesso.
    try std.testing.expectEqual(@as(u8, 70), m.noteOff(2, 70));
}
