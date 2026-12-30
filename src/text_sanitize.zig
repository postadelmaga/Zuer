//! Pulizia del testo prima di mostrarlo: via le sequenze ANSI e i caratteri di
//! controllo, `\r` normalizzati, byte non UTF-8 letti come Latin-1.
//!
//! La usano il decoder del testo (file intero) e `follow.zig` (coda di un log che
//! cresce): il testo mostrato può essere più corto o più lungo del file, quindi
//! `sanitizePrefix` dice anche quanti byte del FILE ha consumato.

const std = @import("std");

/// Controlla se il buffer contiene sequenze di escape ANSI, caratteri di controllo non stampabili o byte non UTF-8.
pub fn needsSanitization(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x1B or b < 0x20 or b == 0x7F) {
            if (b == '\n' or b == '\t') {
                i += 1;
                continue;
            }
            return true;
        }
        if (b >= 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return true;
            if (seq_len == 0 or i + seq_len > bytes.len) return true;
            if (!std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) return true;
            i += seq_len;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Oltre questa lunghezza una sequenza in coda non terminata non si aspetta più:
/// un `ESC ]` senza fine non deve fermare per sempre un log seguito con `-f`.
const max_pending: usize = 4096;

/// Come `sanitizePrefix` su tutto il file: ciò che è in coda è definitivo.
pub fn sanitizeToUtf8(bytes: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    _ = try sanitizePrefix(allocator, &out, bytes, true, std.math.maxInt(usize));
    return out.toOwnedSlice(allocator);
}

/// Accoda a `out` la versione pulita di `bytes` e ritorna quanti byte di ingresso
/// ha consumato.
/// - Sequenze di escape ANSI e caratteri di controllo spariscono (restano `\n` e
///   `\t`; un `\r` non seguito da `\n` diventa `\n`).
/// - L'UTF-8 valido resta com'è, gli altri byte alti si leggono come Latin-1.
/// Con `final == false` si ferma prima di una sequenza incompleta in coda (UTF-8,
/// ANSI, `\r`): il chiamante la ripresenta quando arriva il resto. Si ferma anche
/// prima di superare `limit` byte in `out`.
pub fn sanitizePrefix(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, final: bool, limit: usize) !usize {
    var i: usize = 0;
    while (i < bytes.len and out.items.len < limit) {
        const b = bytes[i];
        const wait = !final and bytes.len - i <= max_pending;

        if (b == 0x1B) {
            if (i + 1 >= bytes.len) {
                if (wait) return i;
                i += 1;
                continue;
            }
            const next = bytes[i + 1];
            if (next == '[') {
                // CSI: ESC [ … byte finale (0x40..0x7E)
                var j: usize = i + 2;
                var done = false;
                while (j < bytes.len) : (j += 1) {
                    const cb = bytes[j];
                    if (cb >= 0x40 and cb <= 0x7E) {
                        j += 1;
                        done = true;
                        break;
                    }
                    if (cb < 0x20 or cb > 0x7E) {
                        done = true;
                        break;
                    }
                }
                if (!done and wait) return i;
                i = j;
            } else if (next == ']') {
                // OSC: ESC ] … BEL oppure ESC barra rovesciata
                var j: usize = i + 2;
                var done = false;
                while (j < bytes.len) : (j += 1) {
                    if (bytes[j] == 0x07) {
                        j += 1;
                        done = true;
                        break;
                    }
                    if (bytes[j] == 0x1B and j + 1 < bytes.len and bytes[j + 1] == '\\') {
                        j += 2;
                        done = true;
                        break;
                    }
                }
                if (!done and wait) return i;
                i = j;
            } else if (next >= 0x40 and next <= 0x5F) {
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }

        if (b < 0x20) {
            if (b == '\n' or b == '\t') {
                try out.append(allocator, b);
            } else if (b == '\r') {
                if (i + 1 >= bytes.len and wait) return i;
                if (i + 1 >= bytes.len or bytes[i + 1] != '\n') try out.append(allocator, '\n');
            }
            i += 1;
            continue;
        }

        if (b == 0x7F) {
            i += 1;
            continue;
        }

        if (b < 0x80) {
            try out.append(allocator, b);
            i += 1;
            continue;
        }

        const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (seq_len > 0 and i + seq_len <= bytes.len) {
            if (std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                if (out.items.len + seq_len > limit) return i;
                try out.appendSlice(allocator, bytes[i .. i + seq_len]);
                i += seq_len;
                continue;
            }
        } else if (seq_len > 0 and wait) {
            // Carattere a metà: si aspetta il resto, se finora è plausibile.
            for (bytes[i + 1 ..]) |c| {
                if (c & 0xC0 != 0x80) break;
            } else return i;
        }
        // Byte alto non UTF-8: Latin-1 (ISO-8859-1) → UTF-8.
        if (out.items.len + 2 > limit) return i;
        try out.appendSlice(allocator, &.{ 0xC0 | (b >> 6), 0x80 | (b & 0x3F) });
        i += 1;
    }
    return i;
}

test "sanitizePrefix a pezzi dà lo stesso testo del file intero" {
    const gpa = std.testing.allocator;
    const src = "\x1b[32mINFO\x1b[0m caffè\r\nuno\rdue\x07 \x1b]0;titolo\x1b\\tre 日本 \xe8 latin\n\x1b[1;31mERR\x1b[0m 🚀\n";
    const whole = try sanitizeToUtf8(src, gpa);
    defer gpa.free(whole);
    try std.testing.expect(std.unicode.utf8ValidateSlice(whole));

    var prng = std.Random.DefaultPrng.init(82);
    for (0..200) |_| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var done: usize = 0; // byte consumati
        var avail: usize = 0; // byte «arrivati» nel file
        while (avail < src.len) {
            avail = @min(src.len, avail + prng.random().intRangeAtMost(usize, 1, 9));
            done += try sanitizePrefix(gpa, &out, src[done..avail], false, std.math.maxInt(usize));
        }
        try std.testing.expectEqual(src.len, done);
        try std.testing.expectEqualStrings(whole, out.items);
    }
}

test "sanitizePrefix: una sequenza senza fine non blocca, e il limite non spezza un carattere" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const long = "\x1b]" ++ @as([max_pending + 1]u8, @splat('x'));
    try std.testing.expectEqual(@as(usize, 0), try sanitizePrefix(gpa, &out, long[0..100], false, 1000));
    try std.testing.expectEqual(long.len, try sanitizePrefix(gpa, &out, long[0..], false, 1000));
    try std.testing.expectEqual(@as(usize, 1), try sanitizePrefix(gpa, &out, "aè", false, 2));
    try std.testing.expectEqualStrings("a", out.items);
}
