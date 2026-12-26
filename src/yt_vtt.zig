//! Parser WebVTT minimale per i sottotitoli YouTube (inclusi gli auto-sub
//! rolling) e ricerca del cue attivo con cursore cacheato. Modulo puro senza
//! dipendenze dalla GUI, testabile in isolamento.

const std = @import("std");

/// Un sottotitolo: intervallo in secondi e testo (posseduto).
pub const SubCue = struct { start: f64, end: f64, text: []u8 };

pub fn freeCues(gpa: std.mem.Allocator, cues: []SubCue) void {
    for (cues) |c| gpa.free(c.text);
    gpa.free(cues);
}

/// Parser minimale del WebVTT di YouTube: cue "start --> end" seguito dal testo
/// su una o più righe. I tag inline (`<c>`, `<00:00:00.000>`) vengono strippati;
/// i cue "rolling" degli auto-sub (testo del cue precedente ripetuto in testa)
/// vengono deduplicati tenendo solo la parte nuova.
pub fn parse(gpa: std.mem.Allocator, raw: []const u8) ![]SubCue {
    var cues: std.ArrayList(SubCue) = .empty;
    errdefer {
        for (cues.items) |c| gpa.free(c.text);
        cues.deinit(gpa);
    }
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line0| {
        const line = std.mem.trimEnd(u8, line0, "\r");
        const arrow = std.mem.indexOf(u8, line, "-->") orelse continue;
        const start = parseTimestamp(std.mem.trim(u8, line[0..arrow], " \t")) orelse continue;
        var end_part = std.mem.trim(u8, line[arrow + 3 ..], " \t");
        // Dopo il timestamp possono esserci i cue settings (align:start …).
        if (std.mem.indexOfScalar(u8, end_part, ' ')) |sp| end_part = end_part[0..sp];
        const end = parseTimestamp(end_part) orelse continue;

        // Testo del cue: righe fino alla riga vuota, tag strippati, unite da spazio.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        while (lines.next()) |tl0| {
            const tl = std.mem.trimEnd(u8, tl0, "\r");
            if (tl.len == 0) break;
            if (text.items.len > 0) try text.append(gpa, ' ');
            try appendStripped(&text, gpa, tl);
        }
        const clean = std.mem.trim(u8, text.items, " ");
        if (clean.len == 0) continue;

        if (cues.items.len > 0) {
            const prev = &cues.items[cues.items.len - 1];
            if (std.mem.eql(u8, prev.text, clean)) {
                prev.end = @max(prev.end, end);
                continue;
            }
            // Auto-sub rolling: il cue nuovo ripete il precedente in testa.
            if (clean.len > prev.text.len and std.mem.startsWith(u8, clean, prev.text)) {
                const rest = std.mem.trim(u8, clean[prev.text.len..], " ");
                if (rest.len > 0) {
                    try cues.append(gpa, .{ .start = start, .end = end, .text = try gpa.dupe(u8, rest) });
                }
                continue;
            }
        }
        try cues.append(gpa, .{ .start = start, .end = end, .text = try gpa.dupe(u8, clean) });
        if (cues.items.len >= 20_000) break; // tetto di sanità
    }
    return cues.toOwnedSlice(gpa);
}

/// "HH:MM:SS.mmm" o "MM:SS.mmm" → secondi. null se malformato.
pub fn parseTimestamp(s: []const u8) ?f64 {
    var parts = std.mem.splitScalar(u8, s, ':');
    var vals: [3]f64 = .{ 0, 0, 0 };
    var n: usize = 0;
    while (parts.next()) |p| {
        if (n >= 3) return null;
        vals[n] = std.fmt.parseFloat(f64, p) catch return null;
        n += 1;
    }
    return switch (n) {
        2 => vals[0] * 60 + vals[1],
        3 => vals[0] * 3600 + vals[1] * 60 + vals[2],
        else => null,
    };
}

/// Appende `s` a `out` senza i tag `<…>` e con le entity HTML comuni decodificate.
fn appendStripped(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == '<') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, '>')) |e| {
                i = e + 1;
                continue;
            }
            break; // '<' senza chiusura: scarta il resto
        }
        if (ch == '&') {
            const ents = .{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&nbsp;", " " } };
            var matched = false;
            inline for (ents) |ent| {
                if (!matched and std.mem.startsWith(u8, s[i..], ent[0])) {
                    try out.appendSlice(gpa, ent[1]);
                    i += ent[0].len;
                    matched = true;
                }
            }
            if (matched) continue;
        }
        try out.append(gpa, ch);
        i += 1;
    }
}

/// Testo del sottotitolo attivo a `pos_s`, o null. Aggiorna `hint` così i frame
/// successivi ripartono dall'ultimo cue invece di scansionare dall'inizio.
pub fn findCue(cues: []const SubCue, hint: *usize, pos_s: f64) ?[]const u8 {
    if (cues.len == 0) return null;
    var i = @min(hint.*, cues.len - 1);
    while (i > 0 and cues[i].start > pos_s) i -= 1;
    while (i + 1 < cues.len and cues[i + 1].start <= pos_s) i += 1;
    hint.* = i;
    const c = cues[i];
    return if (pos_s >= c.start and pos_s <= c.end) c.text else null;
}

test "parse: WebVTT standard, tag inline, entity HTML e rolling auto-sub" {
    const gpa = std.testing.allocator;
    const raw =
        \\WEBVTT
        \\
        \\00:00:01.000 --> 00:00:03.500 align:start
        \\Ciao <c>mondo</c> &amp; amici&#39;
        \\
        \\00:00:03.500 --> 00:00:05.000
        \\Ciao mondo &amp; amici&#39; nuovi
        \\
        \\01:02.500 --> 01:05.000
        \\Seconda &lt;riga&gt;
        \\
    ;
    const cues = try parse(gpa, raw);
    defer freeCues(gpa, cues);
    try std.testing.expectEqual(@as(usize, 3), cues.len);
    try std.testing.expectEqualStrings("Ciao mondo & amici'", cues[0].text);
    try std.testing.expectEqualStrings("nuovi", cues[1].text);
    try std.testing.expectApproxEqAbs(@as(f64, 62.5), cues[2].start, 1e-6);
    try std.testing.expectEqualStrings("Seconda <riga>", cues[2].text);

    var hint: usize = 0;
    try std.testing.expect(findCue(cues, &hint, 0.5) == null);
    try std.testing.expectEqualStrings("Ciao mondo & amici'", findCue(cues, &hint, 2.0).?);
    try std.testing.expectEqualStrings("Seconda <riga>", findCue(cues, &hint, 63.0).?);
    // Seek indietro: il cursore torna al primo cue.
    try std.testing.expectEqualStrings("nuovi", findCue(cues, &hint, 4.0).?);
}
