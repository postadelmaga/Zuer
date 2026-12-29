//! Logica pura degli indicatori HUD e del salto a pagina PDF (#89):
//! - formattazione compatta di zoom, tonalità audio, pagina PDF e campo salto;
//! - parsing e clamp del numero di pagina (`[1, total_pages]`);
//! - curva di dissolvenza a riposo zero-CPU (`needsRedraw` solo durante il fade);
//! - rettangoli cliccabili atomici (etichetta file, badge incompleto, pagina PDF).

const std = @import("std");

/// Durata della dissolvenza finale di un indicatore HUD (secondi).
pub const fade_s: f32 = 0.5;
/// Durata predefinita degli indicatori rapidi (zoom, tonalità, «Copiato»).
pub const status_dur_s: f32 = 1.8;
/// Durata dell'indicatore pagina PDF «N / Tot» dopo apertura, cambio pagina o
/// movimento del puntatore.
pub const pdf_page_dur_s: f32 = 2.8;

/// Rettangolo in coordinate finestra impacchettato in 4 × u16 atomici
/// `(x | y<<16 | w<<32 | h<<48)`; 0 = assente / non cliccabile.
pub const RectAtom = struct {
    raw: std.atomic.Value(u64) = .init(0),

    pub fn clear(self: *RectAtom) void {
        self.raw.store(0, .monotonic);
    }

    pub fn store(self: *RectAtom, x: i32, y: i32, w: i32, h: i32) void {
        self.raw.store(packRect(x, y, w, h), .monotonic);
    }

    pub fn hit(self: *const RectAtom, x: f32, y: f32) bool {
        return rectHit(self.raw.load(.monotonic), x, y);
    }
};

pub fn packRect(x: i32, y: i32, w: i32, h: i32) u64 {
    if (w <= 0 or h <= 0) return 0;
    const cx: u64 = @intCast(std.math.clamp(x, 0, 65535));
    const cy: u64 = @intCast(std.math.clamp(y, 0, 65535));
    const cw: u64 = @intCast(std.math.clamp(w, 1, 65535));
    const ch: u64 = @intCast(std.math.clamp(h, 1, 65535));
    return cx | (cy << 16) | (cw << 32) | (ch << 48);
}

pub fn rectHit(packed_rect: u64, x: f32, y: f32) bool {
    if (packed_rect == 0) return false;
    const rx: f32 = @floatFromInt(packed_rect & 0xFFFF);
    const ry: f32 = @floatFromInt((packed_rect >> 16) & 0xFFFF);
    const rw: f32 = @floatFromInt((packed_rect >> 32) & 0xFFFF);
    const rh: f32 = @floatFromInt((packed_rect >> 48) & 0xFFFF);
    return x >= rx and x < rx + rw and y >= ry and y < ry + rh;
}

/// Opacità dell'indicatore HUD dati i secondi residui: 1 finché resta più di
/// `fade_s`, rampa lineare negli ultimi `fade_s`, 0 quando è scaduto.
pub fn fadeAlpha(remaining_s: f32) f32 {
    if (remaining_s <= 0) return 0;
    if (remaining_s >= fade_s) return 1;
    return remaining_s / fade_s;
}

/// True solo mentre l'opacità sta effettivamente cambiando (finestra di fade):
/// prima di `fade_s` la pillola è ferma a opacità 1 e non richiede ridisegni;
/// scaduto `<= 0` si pulisce in un solo fotogramma e poi resta ferma a CPU 0.
pub fn isFading(remaining_s: f32) bool {
    return remaining_s > 0 and remaining_s <= fade_s;
}

/// Parsa il numero digitato nel salto a pagina PDF e lo clampa in `[1, total]`.
/// Restituisce `null` se l'input è vuoto, contiene caratteri non numerici o
/// `total == 0`. Numeri minori di 1 (es. `0`) vanno a 1; numeri oltre `total`
/// (compreso l'overflow di `u32`) vanno a `total`.
pub fn parseJumpPage(digits: []const u8, total: u32) ?u32 {
    if (digits.len == 0 or total == 0) return null;
    var val: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
        const d: u64 = c - '0';
        val = if (val > @as(u64, total)) @as(u64, total) + 1 else val * 10 + d;
    }
    if (val <= 1) return 1;
    if (val >= total) return total;
    return @intCast(val);
}

/// Formatta lo zoom corrente come percentuale intera (es. `125%`).
pub fn formatZoom(buf: []u8, zoom: f32) []const u8 {
    const pct: u32 = @intFromFloat(@round(std.math.clamp(zoom, 0.05, 100.0) * 100.0));
    return std.fmt.bufPrint(buf, "{d}%", .{pct}) catch "";
}

/// Formatta lo spostamento di tonalità audio (semitoni).
pub fn formatPitch(buf: []u8, semitones: i8) []const u8 {
    if (semitones == 0) return std.fmt.bufPrint(buf, "Tonalità originale", .{}) catch "";
    if (semitones > 0) return std.fmt.bufPrint(buf, "Tonalità +{d} st", .{semitones}) catch "";
    return std.fmt.bufPrint(buf, "Tonalità {d} st", .{semitones}) catch "";
}

/// Formatta l'indicatore pagina PDF `N / Tot`.
pub fn formatPdfPage(buf: []u8, page: u32, total: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d} / {d}", .{ page, total }) catch "";
}

/// Formatta la pillola di salto pagina durante la digitazione.
pub fn formatPdfJump(buf: []u8, digits: []const u8, total: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Pag. {s}  / {d}", .{ digits, total }) catch "";
}

test "parseJumpPage: valido, clamp agli estremi, overflow e input vuoto" {
    try std.testing.expectEqual(@as(?u32, null), parseJumpPage("", 60));
    try std.testing.expectEqual(@as(?u32, null), parseJumpPage("12", 0));
    try std.testing.expectEqual(@as(?u32, null), parseJumpPage("1a", 60));
    try std.testing.expectEqual(@as(?u32, 1), parseJumpPage("0", 60));
    try std.testing.expectEqual(@as(?u32, 1), parseJumpPage("000", 60));
    try std.testing.expectEqual(@as(?u32, 1), parseJumpPage("1", 60));
    try std.testing.expectEqual(@as(?u32, 40), parseJumpPage("40", 60));
    try std.testing.expectEqual(@as(?u32, 60), parseJumpPage("60", 60));
    try std.testing.expectEqual(@as(?u32, 60), parseJumpPage("999", 60));
    try std.testing.expectEqual(@as(?u32, 60), parseJumpPage("999999999999999999999999", 60));
}

test "formattazione zoom, tonalità e pagina PDF" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("100%", formatZoom(&buf, 1.0));
    try std.testing.expectEqualStrings("125%", formatZoom(&buf, 1.25));
    try std.testing.expectEqualStrings("Tonalità originale", formatPitch(&buf, 0));
    try std.testing.expectEqualStrings("Tonalità +2 st", formatPitch(&buf, 2));
    try std.testing.expectEqualStrings("Tonalità -3 st", formatPitch(&buf, -3));
    try std.testing.expectEqualStrings("3 / 60", formatPdfPage(&buf, 3, 60));
    try std.testing.expectEqualStrings("Pag. 40  / 60", formatPdfJump(&buf, "40", 60));
}

test "dissolvenza HUD: nessun ridisegno fuori dalla finestra di fade" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), fadeAlpha(2.0), 1e-6);
    try std.testing.expect(!isFading(2.0));
    try std.testing.expect(isFading(0.5));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fadeAlpha(0.25), 1e-6);
    try std.testing.expect(isFading(0.25));
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), fadeAlpha(0.0), 1e-6);
    try std.testing.expect(!isFading(0.0));
    try std.testing.expect(!isFading(-0.1));
}

test "RectAtom: pack, hit e clear" {
    var r: RectAtom = .{};
    try std.testing.expect(!r.hit(10, 10));
    r.store(10, 660, 80, 26);
    try std.testing.expect(r.hit(10, 660));
    try std.testing.expect(r.hit(89.9, 685.9));
    try std.testing.expect(!r.hit(90, 660));
    try std.testing.expect(!r.hit(10, 686));
    r.clear();
    try std.testing.expect(!r.hit(20, 670));
}
