//! Decoder in streaming per immagini animate GIF, WebP e APNG (#72).
//!
//! Principi e tetti di memoria dichiarati:
//! - Non si tengono mai tutti i fotogrammi in RAM: in memoria stanno soltanto
//!   i byte compressi del file (fino a `max_file_bytes` = 64 MiB), il canvas
//!   RGBA corrente (fino a `max_canvas_bytes` = 64 MiB, 4096×4096) e, solo se
//!   un fotogramma usa `dispose = previous`, una copia temporanea del canvas.
//! - Pixel in uscita: RGBA8 non premoltiplicato allineato a 4 (`[]align(4) u8`),
//!   stesso formato di `GuiAppState.Shared.static_rgba`, così zoom, rotazione
//!   (`r`), sfondi trasparenza (`v`) e `Ctrl+C` funzionano sul fotogramma
//!   correntemente visibile senza passare dal player video.
//! - Le durate `0` o minuscole sono portate a un minimo sensato (GIF `< 20 ms`
//!   → `100 ms` come i browser; WebP/APNG `0` → `100 ms`, `< 20 ms` → `20 ms`).

const std = @import("std");

/// Lato massimo ammesso per un'animazione (coerente con il limite della GUI).
pub const max_anim_dim: u32 = 4096;
/// Tetto sulla dimensione del file compresso letto in RAM (64 MiB).
pub const max_file_bytes: usize = 64 * 1024 * 1024;
/// Tetto sul singolo canvas RGBA (64 MiB = 4096×4096×4).
pub const max_canvas_bytes: usize = 64 * 1024 * 1024;

pub const min_delay_ms: u32 = 20;
pub const default_zero_delay_ms: u32 = 100;
pub const max_delay_ms: u32 = 60_000;

pub const Format = enum { gif, webp, apng };

pub const Frame = struct {
    rgba: []align(4) u8,
    width: u32,
    height: u32,
    delay_ms: u32,
    has_alpha: bool,

    pub fn deinit(self: *Frame, gpa: std.mem.Allocator) void {
        gpa.free(self.rgba);
        self.* = undefined;
    }
};

/// Normalizza la durata del fotogramma:
/// - GIF: valori `< 20 ms` (0 o 1 centesimo) diventano `100 ms` (convenzione
///   di Chrome/Firefox/WebKit);
/// - WebP/APNG: `0` diventa `100 ms`, valori in `1..19 ms` vengono portati a
///   `min_delay_ms` (20 ms);
/// - Tutti i formati sono limitati a `max_delay_ms` (60 s).
pub fn normalizeDelayMs(raw_ms: u32, format: Format) u32 {
    if (format == .gif) {
        if (raw_ms < min_delay_ms) return default_zero_delay_ms;
        return @min(raw_ms, max_delay_ms);
    }
    if (raw_ms == 0) return default_zero_delay_ms;
    return std.math.clamp(raw_ms, min_delay_ms, max_delay_ms);
}

/// Oltre questo ritardo (decoder lento, finestra nascosta) non si rincorre il tempo
/// perso: si riparte da adesso, senza raffiche di fotogrammi.
const max_lag_ns: i64 = 250 * std.time.ns_per_ms;

/// Scadenza del fotogramma seguente: dalla precedente, o da adesso se si è rimasti
/// troppo indietro.
pub fn nextDue(prev_due_ns: i64, delay_ns: i64, now_ns: i64) i64 {
    const base = if (now_ns - prev_due_ns > max_lag_ns) now_ns else prev_due_ns;
    return base + delay_ns;
}

/// Solo le estensioni che possono contenere immagini animate: JPEG, TIFF, SVG,
/// BMP, PDF e altri formati non aprono nemmeno il file (costo zero).
pub fn isCandidatePath(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    const ext = base[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "gif") or
        std.ascii.eqlIgnoreCase(ext, "webp") or
        std.ascii.eqlIgnoreCase(ext, "png") or
        std.ascii.eqlIgnoreCase(ext, "apng");
}

/// Rilevamento leggero dai soli header/struttura (senza decodificare pixel):
/// ritorna `null` per tutte le immagini ferme (GIF 1 frame, PNG senza acTL,
/// WebP senza flag ANIM).
pub fn probeFormat(data: []const u8) ?Format {
    if (data.len >= 14 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) {
        return if (gifHasMultipleFrames(data)) .gif else null;
    }
    if (data.len >= 24 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        return if (webpHasAnimation(data)) .webp else null;
    }
    if (data.len >= 33 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        return if (apngHasMultipleFrames(data)) .apng else null;
    }
    return null;
}

fn webpHasAnimation(data: []const u8) bool {
    var pos: usize = 12;
    var saw_anim = false;
    var anmf_count: u32 = 0;
    while (pos + 8 <= data.len) {
        const tag = data[pos..][0..4];
        const sz = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
        const body_start = pos + 8;
        const padded: usize = @as(usize, sz) + (sz & 1);
        if (body_start > data.len or padded > data.len - body_start) break;
        if (std.mem.eql(u8, tag, "VP8X") and sz >= 4) {
            if ((data[body_start] & 0x02) != 0) saw_anim = true;
        } else if (std.mem.eql(u8, tag, "ANIM")) {
            saw_anim = true;
        } else if (std.mem.eql(u8, tag, "ANMF")) {
            anmf_count += 1;
            if (saw_anim and anmf_count >= 2) return true;
        }
        pos = body_start + padded;
    }
    return saw_anim and anmf_count >= 2;
}

fn apngHasMultipleFrames(data: []const u8) bool {
    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const tag = data[pos + 4 ..][0..4];
        const body_start = pos + 8;
        if (len > data.len - body_start or data.len - body_start - len < 4) break;
        if (std.mem.eql(u8, tag, "acTL") and len == 8) {
            const num_frames = std.mem.readInt(u32, data[body_start..][0..4], .big);
            return num_frames > 1;
        }
        // Per specifica APNG, acTL deve precedere il primo IDAT.
        if (std.mem.eql(u8, tag, "IDAT")) return false;
        pos = body_start + len + 4;
    }
    return false;
}

fn gifSkipSubBlocks(data: []const u8, start: usize) usize {
    var pos = start;
    while (pos < data.len) {
        const n = data[pos];
        pos += 1;
        if (n == 0) return pos;
        if (n > data.len - pos) return data.len;
        pos += n;
    }
    return pos;
}

fn gifHasMultipleFrames(data: []const u8) bool {
    if (data.len < 13) return false;
    var pos: usize = 13;
    const packed_lsd = data[10];
    if ((packed_lsd & 0x80) != 0) {
        const gct_bytes = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((packed_lsd & 0x07) + 1)));
        if (gct_bytes > data.len - pos) return false;
        pos += gct_bytes;
    }
    var frames: u32 = 0;
    while (pos < data.len) {
        const b = data[pos];
        pos += 1;
        if (b == 0x3B) break; // Trailer
        if (b == 0x21) { // Extension
            if (pos >= data.len) break;
            pos += 1; // label
            pos = gifSkipSubBlocks(data, pos);
        } else if (b == 0x2C) { // Image Descriptor
            frames += 1;
            if (frames >= 2) return true;
            if (pos + 9 > data.len) break;
            const img_packed = data[pos + 8];
            pos += 9;
            if ((img_packed & 0x80) != 0) {
                const lct_bytes = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((img_packed & 0x07) + 1)));
                if (lct_bytes > data.len - pos) break;
                pos += lct_bytes;
            }
            if (pos >= data.len) break;
            pos += 1; // LZW minimum code size
            pos = gifSkipSubBlocks(data, pos);
        } else {
            break;
        }
    }
    return false;
}

// ── Decoder WebP animato (via src/c/webp_anim.c / libwebp) ───────────────────

extern fn zuer_webp_anim_open(
    data: [*]const u8,
    len: usize,
    max_dim: u32,
    max_canvas_bytes: usize,
    out_w: *u32,
    out_h: *u32,
    out_frames: *u32,
    out_loops: *u32,
    out_has_alpha: *c_int,
) ?*anyopaque;
extern fn zuer_webp_anim_next(ctx: *anyopaque, dst_rgba: [*]u8, dst_cap: usize, out_delay_ms: *u32) c_int;
extern fn zuer_webp_anim_reset(ctx: *anyopaque) void;
extern fn zuer_webp_anim_close(ctx: *anyopaque) void;

const WebpAnim = struct {
    data: []u8,
    ctx: *anyopaque,
    width: u32,
    height: u32,
    frame_count: u32,
    loop_count: u32, // 0 = infinito, N > 0 = N cicli totali
    loops_done: u32 = 0,
    has_alpha: bool,
    finished: bool = false,

    fn open(data_owned: []u8) !WebpAnim {
        var w: u32 = 0;
        var h: u32 = 0;
        var frames: u32 = 0;
        var loops: u32 = 0;
        var alpha: c_int = 0;
        const ctx = zuer_webp_anim_open(
            data_owned.ptr,
            data_owned.len,
            max_anim_dim,
            max_canvas_bytes,
            &w,
            &h,
            &frames,
            &loops,
            &alpha,
        ) orelse return error.InvalidWebpAnim;
        return .{
            .data = data_owned,
            .ctx = ctx,
            .width = w,
            .height = h,
            .frame_count = frames,
            .loop_count = loops,
            .has_alpha = alpha != 0,
        };
    }

    fn deinit(self: *WebpAnim, gpa: std.mem.Allocator) void {
        zuer_webp_anim_close(self.ctx);
        gpa.free(self.data);
    }

    fn nextFrame(self: *WebpAnim, gpa: std.mem.Allocator) !?Frame {
        if (self.finished) return null;
        const nbytes: usize = @as(usize, self.width) * @as(usize, self.height) * 4;
        const buf = try gpa.alignedAlloc(u8, .@"4", nbytes);
        errdefer gpa.free(buf);

        var raw_delay: u32 = 0;
        var rc = zuer_webp_anim_next(self.ctx, buf.ptr, buf.len, &raw_delay);
        if (rc == 0) {
            self.loops_done += 1;
            if (self.loop_count > 0 and self.loops_done >= self.loop_count) {
                self.finished = true;
                gpa.free(buf);
                return null;
            }
            zuer_webp_anim_reset(self.ctx);
            rc = zuer_webp_anim_next(self.ctx, buf.ptr, buf.len, &raw_delay);
        }
        if (rc != 1) return error.InvalidWebpAnim;
        return .{
            .rgba = buf,
            .width = self.width,
            .height = self.height,
            .delay_ms = normalizeDelayMs(raw_delay, .webp),
            .has_alpha = self.has_alpha or hasAnyTransparent(buf),
        };
    }
};

// ── Decoder GIF in streaming (LZW puro Zig, 1 canvas in RAM) ─────────────────

const GifAnim = struct {
    data: []u8,
    width: u32,
    height: u32,
    gct: ?[]const u8,
    stream_start: usize,
    pos: usize,
    /// Numero di cicli totali (0 = infinito, 1 = una sola riproduzione).
    max_loops: u32,
    loops_done: u32 = 0,
    finished: bool = false,
    canvas: []align(4) u8,
    prev_canvas: ?[]u8 = null,
    // Stato di dispose del fotogramma precedente (applicato prima del nuovo).
    prev_dispose: u3 = 0,
    prev_x: u32 = 0,
    prev_y: u32 = 0,
    prev_w: u32 = 0,
    prev_h: u32 = 0,
    saw_alpha: bool = false,

    fn open(gpa: std.mem.Allocator, data_owned: []u8) !GifAnim {
        if (data_owned.len < 13) return error.InvalidGif;
        const w: u32 = std.mem.readInt(u16, data_owned[6..8], .little);
        const h: u32 = std.mem.readInt(u16, data_owned[8..10], .little);
        if (w == 0 or h == 0 or w > max_anim_dim or h > max_anim_dim) return error.ImageTooLarge;
        const nbytes: usize = @as(usize, w) * @as(usize, h) * 4;
        if (nbytes > max_canvas_bytes) return error.ImageTooLarge;

        var pos: usize = 13;
        var gct: ?[]const u8 = null;
        const packed_lsd = data_owned[10];
        if ((packed_lsd & 0x80) != 0) {
            const gct_bytes = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((packed_lsd & 0x07) + 1)));
            if (gct_bytes > data_owned.len - pos) return error.InvalidGif;
            gct = data_owned[pos .. pos + gct_bytes];
            pos += gct_bytes;
        }
        const max_loops = scanGifLoopCount(data_owned, pos);
        const canvas = try gpa.alignedAlloc(u8, .@"4", nbytes);
        @memset(canvas, 0);
        return .{
            .data = data_owned,
            .width = w,
            .height = h,
            .gct = gct,
            .stream_start = pos,
            .pos = pos,
            .max_loops = max_loops,
            .canvas = canvas,
        };
    }

    fn deinit(self: *GifAnim, gpa: std.mem.Allocator) void {
        if (self.prev_canvas) |p| gpa.free(p);
        gpa.free(self.canvas);
        gpa.free(self.data);
    }

    fn scanGifLoopCount(data: []const u8, start: usize) u32 {
        var pos = start;
        while (pos < data.len) {
            const b = data[pos];
            pos += 1;
            if (b == 0x3B) break;
            if (b == 0x21) {
                if (pos >= data.len) break;
                const label = data[pos];
                pos += 1;
                if (label == 0xFF and pos + 12 <= data.len and data[pos] == 11) {
                    const app = data[pos + 1 ..][0..11];
                    if (std.mem.eql(u8, app, "NETSCAPE2.0") or std.mem.eql(u8, app, "ANIMEXTS1.0")) {
                        const sub = pos + 12;
                        if (sub + 4 <= data.len and data[sub] >= 3 and data[sub + 1] == 1) {
                            const rep = std.mem.readInt(u16, data[sub + 2 ..][0..2], .little);
                            // 0 = loop infinito; N > 0 = N ripetizioni dopo il 1° giro (= N + 1 cicli).
                            return if (rep == 0) 0 else @as(u32, rep) + 1;
                        }
                    }
                }
                pos = gifSkipSubBlocks(data, pos);
            } else if (b == 0x2C) {
                if (pos + 9 > data.len) break;
                const img_packed = data[pos + 8];
                pos += 9;
                if ((img_packed & 0x80) != 0) {
                    const lct_bytes = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((img_packed & 0x07) + 1)));
                    if (lct_bytes > data.len - pos) break;
                    pos += lct_bytes;
                }
                if (pos >= data.len) break;
                pos += 1;
                pos = gifSkipSubBlocks(data, pos);
            } else break;
        }
        return 1; // Nessuna estensione Netscape: 1 sola riproduzione.
    }

    fn applyPreviousDispose(self: *GifAnim) void {
        if (self.prev_w == 0 or self.prev_h == 0) return;
        const x0 = @min(self.prev_x, self.width);
        const y0 = @min(self.prev_y, self.height);
        const x1 = @min(self.prev_x +| self.prev_w, self.width);
        const y1 = @min(self.prev_y +| self.prev_h, self.height);
        if (self.prev_dispose == 2) {
            self.saw_alpha = true;
            var y = y0;
            while (y < y1) : (y += 1) {
                const row_off = (@as(usize, y) * self.width + x0) * 4;
                const span = @as(usize, x1 - x0) * 4;
                @memset(self.canvas[row_off .. row_off + span], 0);
            }
        } else if (self.prev_dispose == 3) {
            if (self.prev_canvas) |prev| {
                var y = y0;
                while (y < y1) : (y += 1) {
                    const row_off = (@as(usize, y) * self.width + x0) * 4;
                    const span = @as(usize, x1 - x0) * 4;
                    @memcpy(self.canvas[row_off .. row_off + span], prev[row_off .. row_off + span]);
                }
            }
        }
    }

    fn nextFrame(self: *GifAnim, gpa: std.mem.Allocator) !?Frame {
        if (self.finished) return null;

        var restarted = false;
        while (true) {
            var delay_cs: u16 = 0;
            var dispose: u3 = 0;
            var trans_idx: ?u8 = null;

            while (self.pos < self.data.len) {
                const b = self.data[self.pos];
                self.pos += 1;
                if (b == 0x3B) { // Trailer: fine ciclo
                    self.pos = self.data.len;
                    break;
                } else if (b == 0x21) { // Extension
                    if (self.pos >= self.data.len) {
                        self.pos = self.data.len;
                        break;
                    }
                    const label = self.data[self.pos];
                    self.pos += 1;
                    if (label == 0xF9 and self.pos + 5 <= self.data.len and self.data[self.pos] == 4) {
                        const flags = self.data[self.pos + 1];
                        dispose = @truncate((flags >> 2) & 0x07);
                        delay_cs = std.mem.readInt(u16, self.data[self.pos + 2 ..][0..2], .little);
                        trans_idx = if ((flags & 0x01) != 0) self.data[self.pos + 4] else null;
                    }
                    self.pos = gifSkipSubBlocks(self.data, self.pos);
                } else if (b == 0x2C) { // Image Descriptor
                    if (self.pos + 9 > self.data.len) return error.InvalidGif;
                    const fx: u32 = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
                    const fy: u32 = std.mem.readInt(u16, self.data[self.pos + 2 ..][0..2], .little);
                    const fw: u32 = std.mem.readInt(u16, self.data[self.pos + 4 ..][0..2], .little);
                    const fh: u32 = std.mem.readInt(u16, self.data[self.pos + 6 ..][0..2], .little);
                    const img_packed = self.data[self.pos + 8];
                    self.pos += 9;

                    var table = self.gct;
                    if ((img_packed & 0x80) != 0) {
                        const lct_bytes = @as(usize, 3) * (@as(usize, 1) << @as(u4, @intCast((img_packed & 0x07) + 1)));
                        if (lct_bytes > self.data.len - self.pos) return error.InvalidGif;
                        table = self.data[self.pos .. self.pos + lct_bytes];
                        self.pos += lct_bytes;
                    }
                    const pal = table orelse return error.InvalidGif;
                    const interlaced = (img_packed & 0x40) != 0;

                    if (self.pos >= self.data.len) return error.InvalidGif;
                    const min_code_size = self.data[self.pos];
                    self.pos += 1;
                    if (min_code_size < 2 or min_code_size > 8) return error.InvalidGif;

                    // Raccoglie i sub-blocchi LZW e avanza `self.pos`.
                    const sub_start = self.pos;
                    self.pos = gifSkipSubBlocks(self.data, sub_start);

                    // Applica dispose del frame precedente prima di scrivere questo.
                    self.applyPreviousDispose();
                    if (dispose == 3) {
                        if (self.prev_canvas == null) {
                            self.prev_canvas = try gpa.alloc(u8, self.canvas.len);
                        }
                        @memcpy(self.prev_canvas.?, self.canvas);
                    }
                    if (trans_idx != null or fx > 0 or fy > 0 or fw < self.width or fh < self.height) {
                        self.saw_alpha = true;
                    }

                    // Decodifica LZW sul canvas.
                    const idx_count: usize = @as(usize, fw) * @as(usize, fh);
                    if (idx_count > 0 and idx_count <= @as(usize, max_anim_dim) * max_anim_dim) {
                        const indices = try gpa.alloc(u8, idx_count);
                        defer gpa.free(indices);
                        @memset(indices, trans_idx orelse 0);
                        gifLzwDecode(self.data[sub_start..self.pos], min_code_size, indices);
                        blitGifFrame(self.canvas, self.width, self.height, fx, fy, fw, fh, interlaced, pal, trans_idx, indices);
                    }

                    self.prev_dispose = dispose;
                    self.prev_x = fx;
                    self.prev_y = fy;
                    self.prev_w = fw;
                    self.prev_h = fh;

                    const out = try gpa.alignedAlloc(u8, .@"4", self.canvas.len);
                    @memcpy(out, self.canvas);
                    return .{
                        .rgba = out,
                        .width = self.width,
                        .height = self.height,
                        .delay_ms = normalizeDelayMs(@as(u32, delay_cs) * 10, .gif),
                        .has_alpha = self.saw_alpha and hasAnyTransparent(out),
                    };
                } else {
                    // Byte sconosciuto: interrompi il ciclo.
                    self.pos = self.data.len;
                    break;
                }
            }

            // Fine stream: verifica loop count.
            if (restarted) {
                self.finished = true;
                return null;
            }
            self.loops_done += 1;
            if (self.max_loops > 0 and self.loops_done >= self.max_loops) {
                self.finished = true;
                return null;
            }
            // Riavvia dal primo fotogramma azzerando il canvas.
            self.pos = self.stream_start;
            @memset(self.canvas, 0);
            self.prev_dispose = 0;
            self.prev_w = 0;
            self.prev_h = 0;
            restarted = true;
        }
    }
};

fn gifLzwDecode(sub_blocks: []const u8, min_code_size: u8, out: []u8) void {
    const clear_code: u16 = @as(u16, 1) << @as(u4, @intCast(min_code_size));
    const eoi_code: u16 = clear_code + 1;

    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var stack: [4096]u8 = undefined;

    for (0..clear_code) |i| {
        prefix[i] = 0;
        suffix[i] = @truncate(i);
    }

    var code_size: u5 = @as(u5, @intCast(min_code_size)) + 1;
    var next_code: u16 = eoi_code + 1;
    var prev_code: u16 = 0xFFFF;
    var first_char: u8 = 0;
    var out_pos: usize = 0;

    // Lettore bit-level sui sub-blocchi GIF.
    var s_pos: usize = 0;
    var blk_rem: usize = 0;
    var bit_buf: u32 = 0;
    var bit_cnt: u5 = 0;

    while (out_pos < out.len) {
        while (bit_cnt < code_size) {
            if (blk_rem == 0) {
                if (s_pos >= sub_blocks.len) return;
                blk_rem = sub_blocks[s_pos];
                s_pos += 1;
                if (blk_rem == 0 or blk_rem > sub_blocks.len - s_pos) return;
            }
            bit_buf |= @as(u32, sub_blocks[s_pos]) << bit_cnt;
            s_pos += 1;
            blk_rem -= 1;
            bit_cnt += 8;
        }
        const mask: u32 = (@as(u32, 1) << code_size) - 1;
        const code: u16 = @truncate(bit_buf & mask);
        bit_buf >>= code_size;
        bit_cnt -= code_size;

        if (code == clear_code) {
            code_size = @as(u5, @intCast(min_code_size)) + 1;
            next_code = eoi_code + 1;
            prev_code = 0xFFFF;
            continue;
        }
        if (code == eoi_code) return;

        var sp: usize = 0;
        var cur: u16 = code;
        if (cur >= next_code) {
            if (prev_code == 0xFFFF or cur > next_code) return;
            stack[sp] = first_char;
            sp += 1;
            cur = prev_code;
        }
        var guard: usize = 0;
        while (cur >= clear_code and sp < stack.len and guard < 4096) : (guard += 1) {
            stack[sp] = suffix[cur];
            sp += 1;
            cur = prefix[cur];
        }
        if (cur >= clear_code) return;
        first_char = suffix[cur];
        if (sp < stack.len) {
            stack[sp] = first_char;
            sp += 1;
        }

        while (sp > 0 and out_pos < out.len) {
            sp -= 1;
            out[out_pos] = stack[sp];
            out_pos += 1;
        }

        if (prev_code != 0xFFFF and next_code < 4096) {
            prefix[next_code] = prev_code;
            suffix[next_code] = first_char;
            next_code += 1;
            if (next_code == (@as(u16, 1) << @as(u4, @intCast(code_size))) and code_size < 12) {
                code_size += 1;
            }
        }
        prev_code = code;
    }
}

fn blitGifFrame(
    canvas: []u8,
    cw: u32,
    ch: u32,
    fx: u32,
    fy: u32,
    fw: u32,
    fh: u32,
    interlaced: bool,
    pal: []const u8,
    trans_idx: ?u8,
    indices: []const u8,
) void {
    const pal_entries = pal.len / 3;
    const starts = [4]u32{ 0, 4, 2, 1 };
    const steps = [4]u32{ 8, 8, 4, 2 };

    if (!interlaced) {
        var row: u32 = 0;
        while (row < fh) : (row += 1) {
            const dy = fy + row;
            if (dy >= ch) break;
            blitGifRow(canvas, cw, dy, fx, fw, pal, pal_entries, trans_idx, indices[@as(usize, row) * fw ..][0..fw]);
        }
    } else {
        var src_row: u32 = 0;
        for (0..4) |pass| {
            var y: u32 = starts[pass];
            while (y < fh and src_row < fh) : ({
                y += steps[pass];
                src_row += 1;
            }) {
                const dy = fy + y;
                if (dy < ch) {
                    blitGifRow(canvas, cw, dy, fx, fw, pal, pal_entries, trans_idx, indices[@as(usize, src_row) * fw ..][0..fw]);
                }
            }
        }
    }
}

fn blitGifRow(
    canvas: []u8,
    cw: u32,
    dy: u32,
    fx: u32,
    fw: u32,
    pal: []const u8,
    pal_entries: usize,
    trans_idx: ?u8,
    row_idx: []const u8,
) void {
    var col: u32 = 0;
    while (col < fw) : (col += 1) {
        const dx = fx + col;
        if (dx >= cw) break;
        const idx = row_idx[col];
        if (trans_idx != null and idx == trans_idx.?) continue;
        if (idx >= pal_entries) continue;
        const off = (@as(usize, dy) * cw + dx) * 4;
        const p = @as(usize, idx) * 3;
        canvas[off] = pal[p];
        canvas[off + 1] = pal[p + 1];
        canvas[off + 2] = pal[p + 2];
        canvas[off + 3] = 255;
    }
}

// ── Decoder APNG in streaming (zlib + PNG unfilter + blend/dispose) ──────────

const ApngAnim = struct {
    data: []u8,
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
    plte: []const u8 = &.{},
    trns: []const u8 = &.{},
    num_frames: u32,
    num_plays: u32, // 0 = infinito
    plays_done: u32 = 0,
    finished: bool = false,
    pos: usize,
    start_pos: usize,
    canvas: []align(4) u8,
    prev_canvas: ?[]u8 = null,
    prev_dispose: u8 = 0,
    prev_x: u32 = 0,
    prev_y: u32 = 0,
    prev_w: u32 = 0,
    prev_h: u32 = 0,
    saw_alpha: bool = false,

    const Fctl = struct {
        w: u32,
        h: u32,
        x: u32,
        y: u32,
        delay_num: u16,
        delay_den: u16,
        dispose_op: u8,
        blend_op: u8,
    };

    fn open(gpa: std.mem.Allocator, data_owned: []u8) !ApngAnim {
        if (data_owned.len < 33 or !std.mem.eql(u8, data_owned[0..8], "\x89PNG\r\n\x1a\n")) return error.InvalidApng;
        var w: u32 = 0;
        var h: u32 = 0;
        var bit_depth: u8 = 0;
        var color_type: u8 = 0;
        var interlace: u8 = 0;
        var plte: []const u8 = &.{};
        var trns: []const u8 = &.{};
        var num_frames: u32 = 0;
        var num_plays: u32 = 0;
        var first_fctl_pos: ?usize = null;

        var pos: usize = 8;
        while (pos + 12 <= data_owned.len) {
            const len = std.mem.readInt(u32, data_owned[pos..][0..4], .big);
            const tag = data_owned[pos + 4 ..][0..4];
            const body_start = pos + 8;
            if (len > data_owned.len - body_start or data_owned.len - body_start - len < 4) break;
            const body = data_owned[body_start .. body_start + len];
            if (std.mem.eql(u8, tag, "IHDR") and len == 13) {
                w = std.mem.readInt(u32, body[0..4], .big);
                h = std.mem.readInt(u32, body[4..8], .big);
                bit_depth = body[8];
                color_type = body[9];
                interlace = body[12];
            } else if (std.mem.eql(u8, tag, "PLTE")) {
                plte = body;
            } else if (std.mem.eql(u8, tag, "tRNS")) {
                trns = body;
            } else if (std.mem.eql(u8, tag, "acTL") and len == 8) {
                num_frames = std.mem.readInt(u32, body[0..4], .big);
                num_plays = std.mem.readInt(u32, body[4..8], .big);
            } else if (std.mem.eql(u8, tag, "fcTL") and first_fctl_pos == null) {
                first_fctl_pos = pos;
            } else if (std.mem.eql(u8, tag, "IEND")) {
                break;
            }
            pos = body_start + len + 4;
        }
        if (w == 0 or h == 0 or w > max_anim_dim or h > max_anim_dim) return error.ImageTooLarge;
        if (num_frames <= 1 or first_fctl_pos == null) return error.InvalidApng;
        const nbytes: usize = @as(usize, w) * @as(usize, h) * 4;
        if (nbytes > max_canvas_bytes) return error.ImageTooLarge;
        if (!isSupportedPngFormat(bit_depth, color_type) or interlace > 1) return error.UnsupportedApngFormat;

        const canvas = try gpa.alignedAlloc(u8, .@"4", nbytes);
        @memset(canvas, 0);
        return .{
            .data = data_owned,
            .width = w,
            .height = h,
            .bit_depth = bit_depth,
            .color_type = color_type,
            .interlace = interlace,
            .plte = plte,
            .trns = trns,
            .num_frames = num_frames,
            .num_plays = num_plays,
            .pos = first_fctl_pos.?,
            .start_pos = first_fctl_pos.?,
            .canvas = canvas,
        };
    }

    fn deinit(self: *ApngAnim, gpa: std.mem.Allocator) void {
        if (self.prev_canvas) |p| gpa.free(p);
        gpa.free(self.canvas);
        gpa.free(self.data);
    }

    fn applyPreviousDispose(self: *ApngAnim) void {
        if (self.prev_w == 0 or self.prev_h == 0) return;
        const x0 = @min(self.prev_x, self.width);
        const y0 = @min(self.prev_y, self.height);
        const x1 = @min(self.prev_x +| self.prev_w, self.width);
        const y1 = @min(self.prev_y +| self.prev_h, self.height);
        if (self.prev_dispose == 1) { // APNG_DISPOSE_OP_BACKGROUND
            self.saw_alpha = true;
            var y = y0;
            while (y < y1) : (y += 1) {
                const off = (@as(usize, y) * self.width + x0) * 4;
                @memset(self.canvas[off .. off + @as(usize, x1 - x0) * 4], 0);
            }
        } else if (self.prev_dispose == 2) { // APNG_DISPOSE_OP_PREVIOUS
            if (self.prev_canvas) |prev| {
                var y = y0;
                while (y < y1) : (y += 1) {
                    const off = (@as(usize, y) * self.width + x0) * 4;
                    @memcpy(self.canvas[off .. off + @as(usize, x1 - x0) * 4], prev[off .. off + @as(usize, x1 - x0) * 4]);
                }
            }
        }
    }

    fn nextFrame(self: *ApngAnim, gpa: std.mem.Allocator) !?Frame {
        if (self.finished) return null;

        var restarted = false;
        while (true) {
            // Trova il prossimo fcTL + i suoi chunk IDAT / fdAT.
            var fctl_opt: ?Fctl = null;
            var zdata: std.ArrayList(u8) = .empty;
            defer zdata.deinit(gpa);

            while (self.pos + 12 <= self.data.len) {
                const chunk_start = self.pos;
                const len = std.mem.readInt(u32, self.data[chunk_start..][0..4], .big);
                const tag = self.data[chunk_start + 4 ..][0..4];
                const body_start = chunk_start + 8;
                if (len > self.data.len - body_start or self.data.len - body_start - len < 4) {
                    self.pos = self.data.len;
                    break;
                }
                const body = self.data[body_start .. body_start + len];
                const next_pos = body_start + len + 4;

                if (std.mem.eql(u8, tag, "fcTL")) {
                    if (fctl_opt != null) break; // Inizio del frame successivo: fermati PRIMA di consumarlo!
                    if (len != 26) return error.InvalidApng;
                    fctl_opt = .{
                        .w = std.mem.readInt(u32, body[4..8], .big),
                        .h = std.mem.readInt(u32, body[8..12], .big),
                        .x = std.mem.readInt(u32, body[12..16], .big),
                        .y = std.mem.readInt(u32, body[16..20], .big),
                        .delay_num = std.mem.readInt(u16, body[20..22], .big),
                        .delay_den = std.mem.readInt(u16, body[22..24], .big),
                        .dispose_op = body[24],
                        .blend_op = body[25],
                    };
                    self.pos = next_pos;
                } else if (std.mem.eql(u8, tag, "IDAT") and fctl_opt != null) {
                    try zdata.appendSlice(gpa, body);
                    self.pos = next_pos;
                } else if (std.mem.eql(u8, tag, "fdAT") and fctl_opt != null) {
                    if (len < 4) return error.InvalidApng;
                    try zdata.appendSlice(gpa, body[4..]); // salta 4 byte di sequence_number
                    self.pos = next_pos;
                } else if (std.mem.eql(u8, tag, "IEND")) {
                    self.pos = next_pos;
                    break;
                } else {
                    self.pos = next_pos;
                }
            }

            if (fctl_opt) |fc| {
                if (fc.w == 0 or fc.h == 0 or fc.x +| fc.w > self.width or fc.y +| fc.h > self.height)
                    return error.InvalidApng;
                if (zdata.items.len == 0) return error.InvalidApng;

                self.applyPreviousDispose();
                if (fc.dispose_op == 2) {
                    if (self.prev_canvas == null) self.prev_canvas = try gpa.alloc(u8, self.canvas.len);
                    @memcpy(self.prev_canvas.?, self.canvas);
                }

                const frame_rgba = try decodePngSubimage(
                    gpa,
                    zdata.items,
                    fc.w,
                    fc.h,
                    self.bit_depth,
                    self.color_type,
                    self.interlace,
                    self.plte,
                    self.trns,
                );
                defer gpa.free(frame_rgba);

                if (fc.blend_op == 0) { // APNG_BLEND_OP_SOURCE
                    var row: u32 = 0;
                    while (row < fc.h) : (row += 1) {
                        const dst_off = (@as(usize, fc.y + row) * self.width + fc.x) * 4;
                        const src_off = @as(usize, row) * fc.w * 4;
                        @memcpy(self.canvas[dst_off .. dst_off + @as(usize, fc.w) * 4], frame_rgba[src_off .. src_off + @as(usize, fc.w) * 4]);
                    }
                } else { // APNG_BLEND_OP_OVER (Porter-Duff straight alpha)
                    var row: u32 = 0;
                    while (row < fc.h) : (row += 1) {
                        var col: u32 = 0;
                        while (col < fc.w) : (col += 1) {
                            const s_off = (@as(usize, row) * fc.w + col) * 4;
                            const d_off = (@as(usize, fc.y + row) * self.width + (fc.x + col)) * 4;
                            blendOverPixel(self.canvas[d_off..][0..4], frame_rgba[s_off..][0..4]);
                        }
                    }
                }

                self.prev_dispose = fc.dispose_op;
                self.prev_x = fc.x;
                self.prev_y = fc.y;
                self.prev_w = fc.w;
                self.prev_h = fc.h;
                if (self.color_type == 4 or self.color_type == 6 or self.trns.len > 0 or fc.w < self.width or fc.h < self.height) {
                    self.saw_alpha = true;
                }

                const den: u32 = if (fc.delay_den == 0) 100 else fc.delay_den;
                const raw_ms: u32 = @intCast((@as(u64, fc.delay_num) * 1000 + den / 2) / den);
                const out = try gpa.alignedAlloc(u8, .@"4", self.canvas.len);
                @memcpy(out, self.canvas);
                return .{
                    .rgba = out,
                    .width = self.width,
                    .height = self.height,
                    .delay_ms = normalizeDelayMs(raw_ms, .apng),
                    .has_alpha = self.saw_alpha and hasAnyTransparent(out),
                };
            }

            // Fine ciclo APNG.
            if (restarted) {
                self.finished = true;
                return null;
            }
            self.plays_done += 1;
            if (self.num_plays > 0 and self.plays_done >= self.num_plays) {
                self.finished = true;
                return null;
            }
            self.pos = self.start_pos;
            @memset(self.canvas, 0);
            self.prev_dispose = 0;
            self.prev_w = 0;
            self.prev_h = 0;
            restarted = true;
        }
    }
};

fn isSupportedPngFormat(bit_depth: u8, color_type: u8) bool {
    return switch (color_type) {
        0 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8 or bit_depth == 16,
        2, 4, 6 => bit_depth == 8 or bit_depth == 16,
        3 => bit_depth == 1 or bit_depth == 2 or bit_depth == 4 or bit_depth == 8,
        else => false,
    };
}

fn pngChannels(color_type: u8) usize {
    return switch (color_type) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => 1,
    };
}

fn decodePngSubimage(
    gpa: std.mem.Allocator,
    zdata: []const u8,
    w: u32,
    h: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
    plte: []const u8,
    trns: []const u8,
) ![]u8 {
    const ch = pngChannels(color_type);
    const bpp: usize = @max(@as(usize, 1), (ch * bit_depth + 7) / 8);

    const expected_raw = pngExpectedRawBytes(w, h, ch, bit_depth, interlace);
    if (expected_raw == 0 or expected_raw > max_canvas_bytes * 2) return error.ImageTooLarge;

    const raw = try gpa.alloc(u8, expected_raw);
    defer gpa.free(raw);

    var src = std.Io.Reader.fixed(zdata);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&src, .zlib, &window);
    dec.reader.readSliceAll(raw) catch return error.InvalidApng;

    const rgba = try gpa.alloc(u8, @as(usize, w) * h * 4);
    errdefer gpa.free(rgba);
    @memset(rgba, 0);

    if (interlace == 0) {
        const stride = (@as(usize, w) * ch * bit_depth + 7) / 8;
        try unfilterAndConvertPass(gpa, raw, stride, bpp, w, h, 0, 0, 1, 1, w, bit_depth, color_type, plte, trns, rgba);
    } else {
        const sx = [7]u32{ 0, 4, 0, 2, 0, 1, 0 };
        const sy = [7]u32{ 0, 0, 4, 0, 2, 0, 1 };
        const dx = [7]u32{ 8, 8, 4, 4, 2, 2, 1 };
        const dy = [7]u32{ 8, 8, 8, 4, 4, 2, 2 };
        var off: usize = 0;
        for (0..7) |p| {
            if (w <= sx[p] or h <= sy[p]) continue;
            const pw = (w - sx[p] + dx[p] - 1) / dx[p];
            const ph = (h - sy[p] + dy[p] - 1) / dy[p];
            const stride = (@as(usize, pw) * ch * bit_depth + 7) / 8;
            const pass_bytes = @as(usize, ph) * (1 + stride);
            if (off + pass_bytes > raw.len) return error.InvalidApng;
            try unfilterAndConvertPass(gpa, raw[off .. off + pass_bytes], stride, bpp, pw, ph, sx[p], sy[p], dx[p], dy[p], w, bit_depth, color_type, plte, trns, rgba);
            off += pass_bytes;
        }
    }
    return rgba;
}

fn pngExpectedRawBytes(w: u32, h: u32, ch: usize, bit_depth: u8, interlace: u8) usize {
    if (interlace == 0) {
        const stride = (@as(usize, w) * ch * bit_depth + 7) / 8;
        return @as(usize, h) * (1 + stride);
    }
    const sx = [7]u32{ 0, 4, 0, 2, 0, 1, 0 };
    const sy = [7]u32{ 0, 0, 4, 0, 2, 0, 1 };
    const dx = [7]u32{ 8, 8, 4, 4, 2, 2, 1 };
    const dy = [7]u32{ 8, 8, 8, 4, 4, 2, 2 };
    var total: usize = 0;
    for (0..7) |p| {
        if (w <= sx[p] or h <= sy[p]) continue;
        const pw = (w - sx[p] + dx[p] - 1) / dx[p];
        const ph = (h - sy[p] + dy[p] - 1) / dy[p];
        const stride = (@as(usize, pw) * ch * bit_depth + 7) / 8;
        total += @as(usize, ph) * (1 + stride);
    }
    return total;
}

fn unfilterAndConvertPass(
    gpa: std.mem.Allocator,
    raw: []const u8,
    stride: usize,
    bpp: usize,
    pw: u32,
    ph: u32,
    x0: u32,
    y0: u32,
    dx: u32,
    dy: u32,
    full_w: u32,
    bit_depth: u8,
    color_type: u8,
    plte: []const u8,
    trns: []const u8,
    rgba: []u8,
) !void {
    const prev = try gpa.alloc(u8, stride);
    defer gpa.free(prev);
    const cur = try gpa.alloc(u8, stride);
    defer gpa.free(cur);
    @memset(prev, 0);

    var row: u32 = 0;
    while (row < ph) : (row += 1) {
        const row_start = @as(usize, row) * (1 + stride);
        const flt = raw[row_start];
        const src = raw[row_start + 1 .. row_start + 1 + stride];
        for (0..stride) |i| {
            const a: u8 = if (i >= bpp) cur[i - bpp] else 0;
            const b: u8 = prev[i];
            const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
            cur[i] = switch (flt) {
                0 => src[i],
                1 => src[i] +% a,
                2 => src[i] +% b,
                3 => src[i] +% @as(u8, @truncate((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => src[i] +% paethPredictor(a, b, c),
                else => return error.InvalidApng,
            };
        }
        const out_y = y0 + row * dy;
        var col: u32 = 0;
        while (col < pw) : (col += 1) {
            const out_x = x0 + col * dx;
            const dst = rgba[(@as(usize, out_y) * full_w + out_x) * 4 ..][0..4];
            convertPngPixel(cur, col, bit_depth, color_type, plte, trns, dst);
        }
        @memcpy(prev, cur);
    }
}

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn convertPngPixel(scan: []const u8, col: u32, bit_depth: u8, color_type: u8, plte: []const u8, trns: []const u8, dst: *[4]u8) void {
    switch (color_type) {
        6 => { // RGBA
            if (bit_depth == 8) {
                const i = @as(usize, col) * 4;
                dst.* = .{ scan[i], scan[i + 1], scan[i + 2], scan[i + 3] };
            } else {
                const i = @as(usize, col) * 8;
                dst.* = .{ scan[i], scan[i + 2], scan[i + 4], scan[i + 6] };
            }
        },
        2 => { // RGB
            if (bit_depth == 8) {
                const i = @as(usize, col) * 3;
                const is_t = trns.len >= 6 and scan[i] == trns[1] and scan[i + 1] == trns[3] and scan[i + 2] == trns[5];
                dst.* = .{ scan[i], scan[i + 1], scan[i + 2], if (is_t) 0 else 255 };
            } else {
                const i = @as(usize, col) * 6;
                const is_t = trns.len >= 6 and std.mem.eql(u8, scan[i .. i + 6], trns[0..6]);
                dst.* = .{ scan[i], scan[i + 2], scan[i + 4], if (is_t) 0 else 255 };
            }
        },
        4 => { // Gray + Alpha
            if (bit_depth == 8) {
                const i = @as(usize, col) * 2;
                dst.* = .{ scan[i], scan[i], scan[i], scan[i + 1] };
            } else {
                const i = @as(usize, col) * 4;
                dst.* = .{ scan[i], scan[i], scan[i], scan[i + 2] };
            }
        },
        0 => { // Grayscale
            const v: u8 = if (bit_depth == 8)
                scan[col]
            else if (bit_depth == 16)
                scan[@as(usize, col) * 2]
            else blk: {
                const ppb: u32 = 8 / bit_depth;
                const byte = scan[col / ppb];
                const shift: u3 = @intCast((ppb - 1 - (col % ppb)) * bit_depth);
                const mask: u8 = @truncate((@as(u16, 1) << @as(u4, @intCast(bit_depth))) - 1);
                const raw_v = (byte >> shift) & mask;
                break :blk @truncate((@as(u16, raw_v) * 255) / mask);
            };
            const is_t = trns.len >= 2 and ((bit_depth == 8 and scan[col] == trns[1]) or (bit_depth == 16 and std.mem.eql(u8, scan[@as(usize, col) * 2 ..][0..2], trns[0..2])));
            dst.* = .{ v, v, v, if (is_t) 0 else 255 };
        },
        3 => { // Indexed
            const idx: usize = if (bit_depth == 8)
                scan[col]
            else blk: {
                const ppb: u32 = 8 / bit_depth;
                const byte = scan[col / ppb];
                const shift: u3 = @intCast((ppb - 1 - (col % ppb)) * bit_depth);
                const mask: u8 = @truncate((@as(u16, 1) << @as(u4, @intCast(bit_depth))) - 1);
                break :blk (byte >> shift) & mask;
            };
            const a: u8 = if (idx < trns.len) trns[idx] else 255;
            if (idx * 3 + 2 < plte.len) {
                dst.* = .{ plte[idx * 3], plte[idx * 3 + 1], plte[idx * 3 + 2], a };
            } else {
                dst.* = .{ 0, 0, 0, a };
            }
        },
        else => dst.* = .{ 0, 0, 0, 255 },
    }
}

fn blendOverPixel(dst: *[4]u8, src: *const [4]u8) void {
    const sa: u32 = src[3];
    if (sa == 0) return;
    if (sa == 255) {
        dst.* = src.*;
        return;
    }
    const da: u32 = dst[3];
    if (da == 0) {
        dst.* = src.*;
        return;
    }
    const inv_sa = 255 - sa;
    const out_a = sa * 255 + da * inv_sa; // scala 0..65025
    if (out_a == 0) {
        dst.* = .{ 0, 0, 0, 0 };
        return;
    }
    for (0..3) |c| {
        const num = @as(u32, src[c]) * sa * 255 + @as(u32, dst[c]) * da * inv_sa;
        dst[c] = @truncate((num + out_a / 2) / out_a);
    }
    dst[3] = @truncate((out_a + 127) / 255);
}

fn hasAnyTransparent(rgba: []const u8) bool {
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i] < 255) return true;
    }
    return false;
}

// ── Facciata unificata ───────────────────────────────────────────────────────

pub const AnimDecoder = union(Format) {
    gif: GifAnim,
    webp: WebpAnim,
    apng: ApngAnim,

    /// Prende possesso di `data_owned` in caso di successo; in caso di errore il
    /// chiamante resta proprietario di `data_owned` (può liberarlo col proprio `defer`).
    pub fn open(gpa: std.mem.Allocator, data_owned: []u8) !AnimDecoder {
        const fmt = probeFormat(data_owned) orelse return error.NotAnimated;
        return switch (fmt) {
            .gif => .{ .gif = try GifAnim.open(gpa, data_owned) },
            .webp => .{ .webp = try WebpAnim.open(data_owned) },
            .apng => .{ .apng = try ApngAnim.open(gpa, data_owned) },
        };
    }

    pub fn deinit(self: *AnimDecoder, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .gif => |*g| g.deinit(gpa),
            .webp => |*w| w.deinit(gpa),
            .apng => |*a| a.deinit(gpa),
        }
    }

    pub fn nextFrame(self: *AnimDecoder, gpa: std.mem.Allocator) !?Frame {
        return switch (self.*) {
            .gif => |*g| g.nextFrame(gpa),
            .webp => |*w| w.nextFrame(gpa),
            .apng => |*a| a.nextFrame(gpa),
        };
    }
};

// ── Test unitari ─────────────────────────────────────────────────────────────

test "normalizeDelayMs e isCandidatePath" {
    try std.testing.expectEqual(@as(u32, 100), normalizeDelayMs(0, .gif));
    try std.testing.expectEqual(@as(u32, 100), normalizeDelayMs(10, .gif));
    try std.testing.expectEqual(@as(u32, 40), normalizeDelayMs(40, .gif));
    try std.testing.expectEqual(@as(u32, 60_000), normalizeDelayMs(999_999, .gif));

    try std.testing.expectEqual(@as(u32, 100), normalizeDelayMs(0, .webp));
    try std.testing.expectEqual(@as(u32, 20), normalizeDelayMs(5, .webp));
    try std.testing.expectEqual(@as(u32, 100), normalizeDelayMs(0, .apng));
    try std.testing.expectEqual(@as(u32, 20), normalizeDelayMs(1, .apng));

    try std.testing.expect(isCandidatePath("a.gif"));
    try std.testing.expect(isCandidatePath("/dir/B.WEBP"));
    try std.testing.expect(isCandidatePath("icon.png"));
    try std.testing.expect(!isCandidatePath("foto.jpg"));
    try std.testing.expect(!isCandidatePath("doc.pdf"));
}

/// Costruisce una GIF89a valida 2×1 con 2 fotogrammi:
/// - frame 0: rosso (idx 0) + verde (idx 1), delay 0 (→ 100 ms), dispose=background
/// - frame 1: trasparente (idx 2) + blu (idx 3), delay 5 cs (50 ms)
/// - Netscape loop count = 1 (→ 2 cicli totali, poi si ferma!)
fn buildTestGif(gpa: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Header + LSD (2x1, GCT 4 colori: rosso, verde, nero/trans, blu)
    try out.appendSlice(gpa, "GIF89a");
    try out.appendSlice(gpa, &.{ 2, 0, 1, 0, 0x91, 0, 0 });
    try out.appendSlice(gpa, &.{
        255, 0, 0, // 0: rosso
        0, 255, 0, // 1: verde
        0, 0, 0, // 2: trasparente
        0, 0, 255, // 3: blu
    });
    // Netscape 2.0 loop count = 1 (1 ripetizione extra -> 2 cicli totali)
    try out.appendSlice(gpa, &.{ 0x21, 0xFF, 11 });
    try out.appendSlice(gpa, "NETSCAPE2.0");
    try out.appendSlice(gpa, &.{ 3, 1, 1, 0, 0 });
    // Frame 0: GCE dispose=2 (background), delay=0, no trans
    try out.appendSlice(gpa, &.{ 0x21, 0xF9, 4, 0x08, 0, 0, 0, 0 });
    // Image Descriptor 2x1 at (0,0)
    try out.appendSlice(gpa, &.{ 0x2C, 0, 0, 0, 0, 2, 0, 1, 0, 0 });
    // LZW min_code_size=2 (clear=4, eoi=5, codes 3-bit): clear(4)=100, 0=000, 1=001, eoi(5)=101
    // bits LSB-first: 100 | 000 | 001 | 101 -> byte0=0b01_000_100=0x44, byte1=0b0000_1010=0x0A
    try out.appendSlice(gpa, &.{ 2, 2, 0x44, 0x0A, 0 });
    // Frame 1: GCE dispose=1 (none), delay=5 cs (50 ms), trans_idx=2
    try out.appendSlice(gpa, &.{ 0x21, 0xF9, 4, 0x05, 5, 0, 2, 0 });
    try out.appendSlice(gpa, &.{ 0x2C, 0, 0, 0, 0, 2, 0, 1, 0, 0 });
    // LZW: clear(4)=100, 2=010, 3=011, eoi(5)=101 -> byte0=0b11_010_100=0xD4, byte1=0b0000_1010=0x0A -> 3=011: bit6=1,bit7=1,bit8=0; eoi=101: bit9=1,bit10=0,bit11=1 -> byte1=0b0000_1010=0x0A
    try out.appendSlice(gpa, &.{ 2, 2, 0xD4, 0x0A, 0 });
    try out.append(gpa, 0x3B);
    return out.toOwnedSlice(gpa);
}

test "GIF animata: pixel, dispose background, trasparenza, delay 0->100ms e loop count" {
    const gpa = std.testing.allocator;
    const raw = try buildTestGif(gpa);
    try std.testing.expectEqual(@as(?Format, .gif), probeFormat(raw));

    var dec = try AnimDecoder.open(gpa, raw);
    defer dec.deinit(gpa);

    // Ciclo 1, Frame 0: rosso, verde; delay 0 -> 100 ms
    var f0 = (try dec.nextFrame(gpa)).?;
    defer f0.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 100), f0.delay_ms);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, f0.rgba);

    // Ciclo 1, Frame 1: pixel 0 svuotato da dispose=2 + trasparente -> (0,0,0,0), pixel 1 blu; delay 50 ms
    var f1 = (try dec.nextFrame(gpa)).?;
    defer f1.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 50), f1.delay_ms);
    try std.testing.expect(f1.has_alpha);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 255, 255 }, f1.rgba);

    // Ciclo 2 (1 ripetizione extra): altri 2 fotogrammi, poi stop (null)
    var f2 = (try dec.nextFrame(gpa)).?;
    defer f2.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, f2.rgba);
    var f3 = (try dec.nextFrame(gpa)).?;
    defer f3.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 255, 255 }, f3.rgba);

    // Fine delle ripetizioni: null!
    try std.testing.expect((try dec.nextFrame(gpa)) == null);
}

test "WebP animato reale (tests/images/anim.webp): streaming frame e cambio pixel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, "tests/images/anim.webp", gpa, .limited(max_file_bytes));
    try std.testing.expectEqual(@as(?Format, .webp), probeFormat(raw));

    var dec = try AnimDecoder.open(gpa, raw);
    defer dec.deinit(gpa);

    var f0 = (try dec.nextFrame(gpa)).?;
    defer f0.deinit(gpa);
    var f1 = (try dec.nextFrame(gpa)).?;
    defer f1.deinit(gpa);
    try std.testing.expect(f0.width > 0 and f0.height > 0);
    try std.testing.expectEqual(f0.width, f1.width);
    try std.testing.expect(f0.delay_ms >= min_delay_ms);
    try std.testing.expect(!std.mem.eql(u8, f0.rgba, f1.rgba));
}

fn appendPngChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), tag: *const [4]u8, body: []const u8) !void {
    var len_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_b, @intCast(body.len), .big);
    try out.appendSlice(gpa, &len_b);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, body);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(body);
    var crc_b: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_b, crc.final(), .big);
    try out.appendSlice(gpa, &crc_b);
}

/// Codifica uno stream zlib stored (uncompressed DEFLATE) valido per i test APNG.
fn zlibStored(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0x78, 0x01 }); // zlib header
    try out.append(gpa, 0x01); // BFINAL=1, BTYPE=00 (stored)
    var len_le: [2]u8 = undefined;
    var nlen_le: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_le, @intCast(raw.len), .little);
    std.mem.writeInt(u16, &nlen_le, ~@as(u16, @intCast(raw.len)), .little);
    try out.appendSlice(gpa, &len_le);
    try out.appendSlice(gpa, &nlen_le);
    try out.appendSlice(gpa, raw);
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (raw) |b| {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    var adl: [4]u8 = undefined;
    std.mem.writeInt(u32, &adl, (s2 << 16) | s1, .big);
    try out.appendSlice(gpa, &adl);
    return out.toOwnedSlice(gpa);
}

test "APNG: acTL, fcTL, IDAT + fdAT, blend OVER, dispose e num_plays=1" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    // IHDR: 2x1 RGBA8
    var ihdr: [13]u8 = .{ 0, 0, 0, 2, 0, 0, 0, 1, 8, 6, 0, 0, 0 };
    try appendPngChunk(gpa, &out, "IHDR", &ihdr);
    // acTL: 2 frames, 1 play
    var actl: [8]u8 = .{ 0, 0, 0, 2, 0, 0, 0, 1 };
    try appendPngChunk(gpa, &out, "acTL", &actl);

    // Frame 0: fcTL 2x1 @(0,0), delay 60/1000 s, dispose=NONE(0), blend=SOURCE(0)
    var fctl0: [26]u8 = @splat(0);
    std.mem.writeInt(u32, fctl0[4..8], 2, .big);
    std.mem.writeInt(u32, fctl0[8..12], 1, .big);
    std.mem.writeInt(u16, fctl0[20..22], 60, .big);
    std.mem.writeInt(u16, fctl0[22..24], 1000, .big);
    try appendPngChunk(gpa, &out, "fcTL", &fctl0);
    const z0 = try zlibStored(gpa, &.{ 0, 255, 0, 0, 255, 0, 255, 0, 255 });
    defer gpa.free(z0);
    try appendPngChunk(gpa, &out, "IDAT", z0);

    // Frame 1: fcTL 1x1 @(1,0), delay 0/100 (-> 100 ms), dispose=NONE(0), blend=SOURCE(0)
    var fctl1: [26]u8 = @splat(0);
    std.mem.writeInt(u32, fctl1[0..4], 1, .big);
    std.mem.writeInt(u32, fctl1[4..8], 1, .big);
    std.mem.writeInt(u32, fctl1[8..12], 1, .big);
    std.mem.writeInt(u32, fctl1[12..16], 1, .big);
    try appendPngChunk(gpa, &out, "fcTL", &fctl1);
    const z1 = try zlibStored(gpa, &.{ 0, 0, 0, 255, 255 });
    defer gpa.free(z1);
    var fdat = try gpa.alloc(u8, 4 + z1.len);
    defer gpa.free(fdat);
    std.mem.writeInt(u32, fdat[0..4], 2, .big);
    @memcpy(fdat[4..], z1);
    try appendPngChunk(gpa, &out, "fdAT", fdat);
    try appendPngChunk(gpa, &out, "IEND", &.{});

    const bytes = try out.toOwnedSlice(gpa);
    try std.testing.expectEqual(@as(?Format, .apng), probeFormat(bytes));

    var dec = try AnimDecoder.open(gpa, bytes);
    defer dec.deinit(gpa);

    var f0 = (try dec.nextFrame(gpa)).?;
    defer f0.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 60), f0.delay_ms);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, f0.rgba);

    // Frame 1 aggiorna solo pixel (1,0) a blu, pixel (0,0) resta rosso!
    var f1 = (try dec.nextFrame(gpa)).?;
    defer f1.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 100), f1.delay_ms);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, f1.rgba);

    // num_plays=1 -> finisce subito!
    try std.testing.expect((try dec.nextFrame(gpa)) == null);
}

test "nextDue: il ritardo di decodifica non si accumula, ma una sosta lunga non si rincorre" {
    const ms = std.time.ns_per_ms;
    // Fotogrammi da 40 ms presentati con 15 ms di ritardo: scadenze esatte.
    var due: i64 = 1000 * ms;
    for (0..25) |_| due = nextDue(due, 40 * ms, due + 15 * ms);
    try std.testing.expectEqual(@as(i64, 2000 * ms), due);
    // Finestra rimasta nascosta 10 s: si riparte da adesso.
    try std.testing.expectEqual(@as(i64, 11_040 * ms), nextDue(1000 * ms, 40 * ms, 11_000 * ms));
}
