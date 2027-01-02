//! Formattazione dipendente dalla lingua per scheda informazioni ed esploratore:
//! - italiano: migliaia col punto (`1.234.567`), decimali con la virgola (`2,4`),
//!   data `GG/MM/AAAA  HH:MM`;
//! - inglese: migliaia con la virgola (`1,234,567`), decimali col punto (`2.4`),
//!   data `Apr 15, 2026  14:30`.

const std = @import("std");
const i18n = @import("i18n.zig");

/// Intero con separatore delle migliaia secondo `i18n.lang()`.
pub fn grouped(buf: []u8, v: u64) []const u8 {
    return groupedLang(i18n.lang(), buf, v);
}

pub fn groupedLang(l: i18n.Lang, buf: []u8, v: u64) []const u8 {
    const sep: u8 = switch (l) {
        .it => '.',
        .en => ',',
    };
    var tmp: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch return "?";
    var o: usize = 0;
    for (digits, 0..) |ch, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            if (o >= buf.len) return "?";
            buf[o] = sep;
            o += 1;
        }
        if (o >= buf.len) return "?";
        buf[o] = ch;
        o += 1;
    }
    return buf[0..o];
}

/// Un decimale secondo `i18n.lang()` (`2,4` in italiano, `2.4` in inglese);
/// senza decimale da 100 in su.
pub fn decimal(buf: []u8, v: f64) []const u8 {
    return decimalLang(i18n.lang(), buf, v);
}

pub fn decimalLang(l: i18n.Lang, buf: []u8, v: f64) []const u8 {
    if (v >= 100) return std.fmt.bufPrint(buf, "{d}", .{@as(u64, @intFromFloat(@round(v)))}) catch "?";
    const s = std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch return "?";
    if (l == .it) {
        if (std.mem.indexOfScalar(u8, s, '.')) |i| buf[i] = ',';
    }
    return s;
}

/// Peso in unità decimali (come Finder e i file manager): `2,4 MB` / `2.4 MB`.
pub fn humanSize(buf: []u8, n: u64) []const u8 {
    return humanSizeLang(i18n.lang(), buf, n);
}

pub fn humanSizeLang(l: i18n.Lang, buf: []u8, n: u64) []const u8 {
    const units = [_][]const u8{ "kB", "MB", "GB", "TB" };
    var v: f64 = @as(f64, @floatFromInt(n)) / 1000.0;
    var u: usize = 0;
    while (v >= 1000.0 and u < units.len - 1) : (u += 1) v /= 1000.0;
    var num: [16]u8 = undefined;
    const d = decimalLang(l, &num, v);
    return std.fmt.bufPrint(buf, "{s} {s}", .{ d, units[u] }) catch "?";
}

/// Peso compatto in unità binarie (esploratore): `512 B`, `3,4 MB` / `3.4 MB`, `12 MB`.
pub fn compactSize(buf: []u8, bytes: u64) []const u8 {
    return compactSizeLang(i18n.lang(), buf, bytes);
}

pub fn compactSizeLang(l: i18n.Lang, buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "";
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var v: f64 = @as(f64, @floatFromInt(bytes)) / 1024.0;
    var ui_: usize = 0;
    while (v >= 1024.0 and ui_ < units.len - 1) : (ui_ += 1) v /= 1024.0;
    if (v < 10.0) {
        var num: [16]u8 = undefined;
        const d = decimalLang(l, &num, v);
        return std.fmt.bufPrint(buf, "{s} {s}", .{ d, units[ui_] }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ v, units[ui_] }) catch "";
}

const en_months = [12][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Data e ora locale formattate secondo `i18n.lang()` (`month` 1..12, `day` 1..31).
pub fn dateTime(buf: []u8, year: u32, month: u32, day: u32, hour: u32, min: u32) []const u8 {
    return dateTimeLang(i18n.lang(), buf, year, month, day, hour, min);
}

pub fn dateTimeLang(l: i18n.Lang, buf: []u8, year: u32, month: u32, day: u32, hour: u32, min: u32) []const u8 {
    return switch (l) {
        .it => std.fmt.bufPrint(buf, "{d:0>2}/{d:0>2}/{d}  {d:0>2}:{d:0>2}", .{ day, month, year, hour, min }) catch "?",
        .en => blk: {
            const m_name = if (month >= 1 and month <= 12) en_months[month - 1] else "???";
            break :blk std.fmt.bufPrint(buf, "{s} {d}, {d}  {d:0>2}:{d:0>2}", .{ m_name, day, year, hour, min }) catch "?";
        },
    };
}

/// Lunghezza del prefisso di `s` che finisce su un carattere UTF-8 intero.
pub fn utf8Floor(s: []const u8) usize {
    var i = s.len;
    while (i > 0 and (s[i - 1] & 0xC0) == 0x80) i -= 1;
    if (i == 0) return 0;
    const lead = s[i - 1];
    const need: usize = std.unicode.utf8ByteSequenceLength(lead) catch return i - 1;
    return if (s.len - (i - 1) >= need) s.len else i - 1;
}

/// `s` in al più `cols` caratteri: se è più lungo, con "…" in mezzo (il nome di un
/// file conta all'inizio e alla fine, dove c'è l'estensione).
pub fn ellipsize(buf: []u8, s: []const u8, cols: usize) []const u8 {
    const n = std.unicode.utf8CountCodepoints(s) catch return s;
    if (n <= cols or cols < 5) return s;
    const keep_tail = (cols - 1) / 2;
    const keep_head = cols - 1 - keep_tail;
    const head_end = cpOffset(s, keep_head);
    const tail_start = cpOffset(s, n - keep_tail);
    const ell = "…";
    if (head_end + ell.len + (s.len - tail_start) > buf.len) return s[0..head_end];
    @memcpy(buf[0..head_end], s[0..head_end]);
    @memcpy(buf[head_end..][0..ell.len], ell);
    @memcpy(buf[head_end + ell.len ..][0 .. s.len - tail_start], s[tail_start..]);
    return buf[0 .. head_end + ell.len + s.len - tail_start];
}

/// Offset in byte del `cp`-esimo carattere di `s`.
fn cpOffset(s: []const u8, cp: usize) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (i < s.len and k < cp) : (k += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(@as(usize, len), s.len - i);
    }
    return i;
}

test "numeri, pesi e date in italiano e in inglese" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1.234.567", groupedLang(.it, &b, 1_234_567));
    try std.testing.expectEqualStrings("1,234,567", groupedLang(.en, &b, 1_234_567));
    try std.testing.expectEqualStrings("2,4", decimalLang(.it, &b, 2.4));
    try std.testing.expectEqualStrings("2.4", decimalLang(.en, &b, 2.4));
    try std.testing.expectEqualStrings("2,4 MB", humanSizeLang(.it, &b, 2_400_000));
    try std.testing.expectEqualStrings("2.4 MB", humanSizeLang(.en, &b, 2_400_000));
    try std.testing.expectEqualStrings("3,5 MB", compactSizeLang(.it, &b, 3_670_016));
    try std.testing.expectEqualStrings("3.5 MB", compactSizeLang(.en, &b, 3_670_016));
    try std.testing.expectEqualStrings("05/04/2026  09:07", dateTimeLang(.it, &b, 2026, 4, 5, 9, 7));
    try std.testing.expectEqualStrings("Apr 5, 2026  09:07", dateTimeLang(.en, &b, 2026, 4, 5, 9, 7));
}
