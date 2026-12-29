const std = @import("std");
const decoder = @import("decoder");
const Decoded = decoder.Decoded;
const DecodedC = decoder.DecodedC;

/// Riconosce se un buffer di byte appartiene a un file binario (es. eseguibili, immagini, archivi).
/// Analizza i primi byte (fino a 8KB) contando byte NULL e caratteri di controllo non stampabili.
///
/// NOTA: l'host applica lo STESSO criterio (`probeLooksBinary` in decoder.zig)
/// agli 8 KB di probe che legge quando l'estensione è ignota, così un binario
/// senza estensione non viene più caricato per intero in RAM solo per essere
/// scartato qui. Le due implementazioni vanno tenute allineate; questa resta
/// comunque la rete di sicurezza (percorsi che non passano dal probe, Android).
fn isBinary(bytes: []const u8) bool {
    const sample_len = @min(bytes.len, 8192);
    if (sample_len == 0) return false;

    var null_count: usize = 0;
    var control_count: usize = 0;

    for (bytes[0..sample_len]) |b| {
        if (b == 0) {
            null_count += 1;
        } else if ((b < 0x09) or (b > 0x0D and b < 0x20 and b != 0x1B)) {
            control_count += 1;
        }
    }

    // Un file è considerato binario se nei primi 8KB ha più dell'1% di byte NULL (o >16 NULL),
    // oppure se la somma di byte NULL e caratteri di controllo supera il 10% del campione.
    if (null_count > sample_len / 100 or null_count > 16) return true;
    if ((null_count + control_count) > sample_len / 10) return true;

    return false;
}

/// Controlla se il buffer contiene sequenze di escape ANSI, caratteri di controllo non stampabili o byte non UTF-8.
fn needsSanitization(bytes: []const u8) bool {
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

/// Converte/sanifica una sequenza di byte in UTF-8 valido:
/// - Rimuove le sequenze di escape ANSI (es. \x1b[96m, \x1b[0m) che altrimenti verrebbero mostrate come testo grezzo o '□'.
/// - Rimuove i caratteri di controllo non stampabili (< 0x20 compreso NULL 0x00, BEL, BS ecc.), mantenendo solo \n e \t.
/// - Sequenze UTF-8 valide vengono mantenute intatte.
/// - Byte non UTF-8 (es. ISO-8859-1 / Windows-1252 come `è`, `à`, `°`) vengono convertiti in UTF-8.
pub fn sanitizeToUtf8(bytes: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];

        // Gestisci sequenze di escape ANSI (ESC = 0x1B)
        if (b == 0x1B) {
            if (i + 1 < bytes.len) {
                const next = bytes[i + 1];
                if (next == '[') {
                    // CSI sequence: \x1b[ ... final_byte (0x40..0x7E)
                    var j: usize = i + 2;
                    while (j < bytes.len) : (j += 1) {
                        const cb = bytes[j];
                        if (cb >= 0x40 and cb <= 0x7E) {
                            j += 1;
                            break;
                        }
                        if (cb < 0x20 or cb > 0x7E) {
                            break;
                        }
                    }
                    i = j;
                    continue;
                } else if (next == ']') {
                    // OSC sequence: \x1b] ... BEL (\x07) o ST (\x1b\)
                    var j: usize = i + 2;
                    while (j < bytes.len) : (j += 1) {
                        if (bytes[j] == 0x07) {
                            j += 1;
                            break;
                        }
                        if (bytes[j] == 0x1B and j + 1 < bytes.len and bytes[j + 1] == '\\') {
                            j += 2;
                            break;
                        }
                    }
                    i = j;
                    continue;
                } else if (next >= 0x40 and next <= 0x5F) {
                    i += 2;
                    continue;
                }
            }
            i += 1;
            continue;
        }

        // Caratteri di controllo non stampabili (< 0x20)
        if (b < 0x20) {
            if (b == '\n' or b == '\t') {
                try out.append(allocator, b);
            } else if (b == '\r') {
                if (i + 1 >= bytes.len or bytes[i + 1] != '\n') {
                    try out.append(allocator, '\n');
                }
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
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len > 0 and i + seq_len <= bytes.len) {
                if (std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                    try out.appendSlice(allocator, bytes[i .. i + seq_len]);
                    i += seq_len;
                    continue;
                }
            }
            // Byte >= 0x80 non UTF-8 valido: converti da Latin-1 (ISO-8859-1) a UTF-8
            const c1: u8 = 0xC0 | (b >> 6);
            const c2: u8 = 0x80 | (b & 0x3F);
            try out.appendSlice(allocator, &.{ c1, c2 });
            i += 1;
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn decode(bytes: []const u8, allocator: std.mem.Allocator) Decoded {
    if (isBinary(bytes)) {
        allocator.free(bytes);
        return decoder.pluginError(allocator, "Formato non riconosciuto o file binario non UTF-8.", .{});
    }

    // Se è già pulito (senza ANSI, senza controlli non stampabili, UTF-8 valido), ritorna senza allocare
    if (!needsSanitization(bytes)) {
        return .{ .text = .{ .content = bytes } };
    }

    // Altrimenti sanifica in UTF-8 (rimuove ANSI/controlli, converte ISO-8859-1/non-UTF8 in UTF-8)
    const sanitized = sanitizeToUtf8(bytes, allocator) catch {
        allocator.free(bytes);
        return decoder.pluginError(allocator, "Impossibile allocare memoria per la sanificazione del testo.", .{});
    };

    allocator.free(bytes);
    return .{ .text = .{ .content = sanitized } };
}

pub const plugin_name = "text";

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    return decode(req.content, req.allocator);
}

comptime {
    decoder.exportPlugin(@This());
}

test "decode: nessuna perdita se un'allocazione fallisce" {
    const Case = struct {
        fn run(text: []const u8, a: std.mem.Allocator) void {
            // `decode` prende possesso dei byte, come nel plugin.
            const bytes = a.dupe(u8, text) catch return;
            var d = decode(bytes, a);
            d.deinit(a);
        }
    };
    try decoder.expectNoLeakOnAllocFailure(@as([]const u8, "testo pulito\nsu due righe\n"), Case.run);
    try decoder.expectNoLeakOnAllocFailure(@as([]const u8, "byte non validi \xff\xfe e un \xc3\x28 a met\xc3\xa0\n"), Case.run);
    try decoder.expectNoLeakOnAllocFailure(@as([]const u8, "\xff\xfea\x00b\x00"), Case.run);
    try decoder.expectNoLeakOnAllocFailure(@as([]const u8, ""), Case.run);
}
