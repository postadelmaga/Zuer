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

const needsSanitization = decoder.text_sanitize.needsSanitization;
const sanitizeToUtf8 = decoder.text_sanitize.sanitizeToUtf8;

pub fn decode(bytes: []const u8, allocator: std.mem.Allocator) Decoded {
    if (isBinary(bytes)) {
        allocator.free(bytes);
        return decoder.pluginError(allocator, .{
            .it = "Formato non riconosciuto o file binario non UTF-8.",
            .en = "Unrecognized format, or binary file that is not UTF-8.",
        }, .{});
    }

    // Se è già pulito (senza ANSI, senza controlli non stampabili, UTF-8 valido), ritorna senza allocare
    if (!needsSanitization(bytes)) {
        return .{ .text = bytes };
    }

    // Altrimenti sanifica in UTF-8 (rimuove ANSI/controlli, converte ISO-8859-1/non-UTF8 in UTF-8)
    const sanitized = sanitizeToUtf8(bytes, allocator) catch {
        allocator.free(bytes);
        return decoder.pluginError(allocator, .{
            .it = "Impossibile allocare memoria per la sanificazione del testo.",
            .en = "Cannot allocate memory to sanitize the text.",
        }, .{});
    };

    allocator.free(bytes);
    return .{ .text = sanitized };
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
