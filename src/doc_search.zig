//! Motore puro di ricerca testuale nel documento (#70): indipendente dalla GUI,
//! dai thread e dal layout visivo. Cerca nel CONTENUTO (testo/codice, Markdown
//! come testo leggibile senza sintassi, tabelle CSV/workbook per cella) e
//! restituisce coordinate stabili nel contenuto, tradotte poi sul layout corrente
//! anche dopo zoom o ridimensionamento.
//!
//! Semantica:
//! - **Smart-case Unicode**: se la query contiene almeno una lettera maiuscola
//!   (ASCII, accentate latine, greco, cirillico…) la ricerca è esatta;
//!   altrimenti ignora maiuscole/minuscole mantenendo gli offset byte reali del
//!   testo originale (anche quando maiuscolo e minuscolo differiscono in byte).
//! - **Match non sovrapposti**: dopo un match `[start, end)` la scansione riparte
//!   da `end` (es. `"aa"` in `"aaa"` trova 1 solo match `[0, 2)`), come browser,
//!   VS Code e ripgrep, così le evidenziazioni a schermo non si sovrappongono.
//! - **UTF-8 invalido**: gestito in modo lossy (byte non validi trattati come
//!   singoli byte non-carattere), mai crash.
//! - **Tetto e annullamento**: si ferma a `max_matches` (impostando `capped`) e
//!   controlla periodicamente un `cancel` atomico.

const std = @import("std");
const aspect_fit = @import("aspect_fit.zig");
const decoder_mod = @import("decoder_abi.zig");
const md = @import("md_parse.zig");

/// Tetto predefinito ai match conservati in RAM (mostrato come `100000+`).
pub const default_max_matches: usize = 100_000;

/// Rettangolo di un match in coordinate logiche del documento (px).
pub const MatchRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

/// Match nel testo o codice: offset byte `[start, end)` dentro `Decoded.text`.
pub const TextMatch = struct {
    start: u32,
    end: u32,
};

/// Match nel Markdown: `unit` è l'indice deterministico dell'unità di testo
/// leggibile (titolo, paragrafo, blocco codice, cella di tabella) nella visita
/// pre-order di `[]const md.Block`; `[start, end)` sono byte offset nel testo
/// leggibile di quella `unit`.
pub const MdMatch = struct {
    unit: u32,
    start: u32,
    end: u32,
};

/// Match in una tabella CSV o foglio attivo di workbook: `row = 0` è
/// l'intestazione, `row >= 1` è `csv.rows[row - 1]`; `[byte_start, byte_end)`
/// sono byte offset dentro la cella `(row, col)`. Mai a cavallo di due celle.
pub const TableMatch = struct {
    row: u32,
    col: u32,
    byte_start: u32,
    byte_end: u32,
};

/// Singolo rettangolo normalizzato in `[0, 1]` (origine in alto a sinistra, già
/// nell'orientamento della pagina PDF renderizzata).
pub const PdfRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

/// Un'occorrenza logica in una pagina PDF (`page` 1-based): può coprire uno o
/// più rettangoli contigui in `PdfResults.rects` (es. risultato PDFium spezzato
/// su più righe), contati come 1 solo risultato ed evidenziati insieme.
pub const PdfMatch = struct {
    page: u32,
    rect_start: u32,
    rect_len: u32,
};

/// Vista sui risultati PDF: occorrenze logiche + pool di rettangoli normalizzati.
pub const PdfResults = struct {
    matches: []PdfMatch = &.{},
    rects: []PdfRect = &.{},
};

/// Risultato di una ricerca (posseduto dal chiamante: liberare con `deinit`).
/// Nota: per `.pdf` le slice sono viste sui buffer dinamici gestiti da
/// `search_bar.State` (`pdf_buf` e `pdf_rects`), che li libera direttamente.
pub const Results = union(enum) {
    none,
    text: []TextMatch,
    markdown: []MdMatch,
    table: []TableMatch,
    pdf: PdfResults,

    pub fn len(self: Results) usize {
        return switch (self) {
            .none => 0,
            .text => |s| s.len,
            .markdown => |s| s.len,
            .table => |s| s.len,
            .pdf => |p| p.matches.len,
        };
    }

    pub fn deinit(self: *Results, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .none => {},
            .text => |s| gpa.free(s),
            .markdown => |s| gpa.free(s),
            .table => |s| gpa.free(s),
            .pdf => |p| {
                gpa.free(p.matches);
                gpa.free(p.rects);
            },
        }
        self.* = .none;
    }
};

pub const SearchOutcome = struct {
    results: Results = .none,
    capped: bool = false,
    cancelled: bool = false,

    pub fn deinit(self: *SearchOutcome, gpa: std.mem.Allocator) void {
        self.results.deinit(gpa);
        self.* = .{};
    }
};

// ── Case folding Unicode (smart-case) ────────────────────────────────────────

/// Vero se `cp` è una lettera maiuscola Unicode nei blocchi coperti (ASCII,
/// Latin-1 / italiano, Latin Extended-A/B comuni, Greco, Cirillico, simboli
/// lettera come `K` e `ẞ`).
pub fn isUpper(cp: u21) bool {
    if (cp >= 'A' and cp <= 'Z') return true;
    // Latin-1 Supplement: À..Ö, Ø..Þ
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return true;
    // Latin Extended-A
    if (cp >= 0x0100 and cp <= 0x017E) {
        if (cp <= 0x012E) return (cp & 1) == 0;
        if (cp == 0x0130) return true; // İ (I maiuscola con punto)
        if (cp >= 0x0132 and cp <= 0x0136) return (cp & 1) == 0;
        if (cp >= 0x0139 and cp <= 0x0147) return (cp & 1) == 1;
        if (cp >= 0x014A and cp <= 0x0177) return (cp & 1) == 0;
        if (cp == 0x0178) return true; // Ÿ
        if (cp >= 0x0179 and cp <= 0x017E) return (cp & 1) == 1;
    }
    if (cp == 0x1E9E) return true; // ẞ (sharp S maiuscola)
    if (cp == 0x212A) return true; // K (segno Kelvin → k)
    // Greco: ΄Α..΄Ω, Α..Ρ, Σ..Ϋ
    if (cp == 0x0386 or (cp >= 0x0388 and cp <= 0x038A) or cp == 0x038C or cp == 0x038E or cp == 0x038F) return true;
    if ((cp >= 0x0391 and cp <= 0x03A1) or (cp >= 0x03A3 and cp <= 0x03AB)) return true;
    // Cirillico: Ѐ..Џ, А..Я, coppie estese 0x0460..0x052E
    if (cp >= 0x0400 and cp <= 0x042F) return true;
    if (cp >= 0x0460 and cp <= 0x0481) return (cp & 1) == 0;
    if (cp >= 0x048A and cp <= 0x04BF) return (cp & 1) == 0;
    if (cp >= 0x04C1 and cp <= 0x04CE) return (cp & 1) == 1;
    if (cp >= 0x04D0 and cp <= 0x052F) return (cp & 1) == 0;
    return false;
}

/// Converte `cp` alla sua forma canonica minuscola per il confronto
/// case-insensitive (inclusi `ς` finale → `σ`, `İ` → `i`, `ſ` → `s`, `K` → `k`,
/// `ẞ` → `ß`, tutte le accentate italiane, greco e cirillico).
pub fn toLower(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return cp + 32;
    if (cp >= 0x0100 and cp <= 0x017F) {
        if (cp == 0x0130) return 'i'; // İ → i (2 byte → 1 byte)
        if (cp == 0x0178) return 0x00FF; // Ÿ → ÿ
        if (cp == 0x017F) return 's'; // ſ → s (2 byte → 1 byte)
        if (cp <= 0x012E) return if ((cp & 1) == 0) cp + 1 else cp;
        if (cp >= 0x0132 and cp <= 0x0136) return if ((cp & 1) == 0) cp + 1 else cp;
        if (cp >= 0x0139 and cp <= 0x0147) return if ((cp & 1) == 1) cp + 1 else cp;
        if (cp >= 0x014A and cp <= 0x0177) return if ((cp & 1) == 0) cp + 1 else cp;
        if (cp >= 0x0179 and cp <= 0x017E) return if ((cp & 1) == 1) cp + 1 else cp;
    }
    if (cp == 0x1E9E) return 0x00DF; // ẞ (3 byte) → ß (2 byte)
    if (cp == 0x212A) return 'k'; // K (3 byte) → k (1 byte)
    // Greco
    if (cp == 0x0386) return 0x03AC; // Ά → ά
    if (cp >= 0x0388 and cp <= 0x038A) return cp + 0x25; // ΈΉΊ → έήί
    if (cp == 0x038C) return 0x03CC; // Ό → ό
    if (cp == 0x038E) return 0x03CD; // Ύ → ύ
    if (cp == 0x038F) return 0x03CE; // Ώ → ώ
    if ((cp >= 0x0391 and cp <= 0x03A1) or (cp >= 0x03A3 and cp <= 0x03AB)) return cp + 0x20;
    if (cp == 0x03C2) return 0x03C3; // ς finale → σ
    // Cirillico
    if (cp >= 0x0400 and cp <= 0x040F) return cp + 0x50; // Ѐ..Џ → ѐ..џ (incl. Ё → ё)
    if (cp >= 0x0410 and cp <= 0x042F) return cp + 0x20; // А..Я → а..я (incl. Ж → ж)
    if (cp >= 0x0460 and cp <= 0x0481) return if ((cp & 1) == 0) cp + 1 else cp;
    if (cp >= 0x048A and cp <= 0x04BF) return if ((cp & 1) == 0) cp + 1 else cp;
    if (cp >= 0x04C1 and cp <= 0x04CE) return if ((cp & 1) == 1) cp + 1 else cp;
    if (cp >= 0x04D0 and cp <= 0x052F) return if ((cp & 1) == 0) cp + 1 else cp;
    return cp;
}

/// Decodifica un codepoint UTF-8 da `s[pos]`, avanzando `pos`. Su byte non
/// valido ritorna `null` e avanza di 1 byte (mai crash su UTF-8 rotto).
const Step = struct {
    /// Codepoint valido, o `null` per un byte UTF-8 non valido.
    cp: ?u21,
    /// Byte grezzo (usato per confrontare byte invalidi solo se identici).
    raw: u8,
    len: usize,
};

inline fn nextStep(s: []const u8, pos: usize) Step {
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .raw = b0, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = null, .raw = b0, .len = 1 };
    if (pos + n > s.len) return .{ .cp = null, .raw = b0, .len = 1 };
    const cp = std.unicode.utf8Decode(s[pos .. pos + n]) catch return .{ .cp = null, .raw = b0, .len = 1 };
    return .{ .cp = cp, .raw = b0, .len = n };
}

/// Query compilata una volta sola prima della scansione: smart-case deciso
/// subito, codepoint minuscoli precalcolati per il percorso Unicode, più flag
/// per il fast-path ASCII.
pub const CompiledQuery = struct {
    raw: []const u8,
    case_sensitive: bool,
    ascii_only: bool,
    /// Versione minuscola ASCII (valida se `ascii_only and !case_sensitive`).
    ascii_lower_buf: [256]u8 = undefined,
    ascii_lower_len: usize = 0,
    /// Codepoint piegati in minuscolo (fino a 256 step: la barra è `LineEdit(256)`).
    steps_buf: [256]QStep = undefined,
    steps_len: usize = 0,
    /// Tutti e soli i possibili primi byte UTF-8 con cui può iniziare un match
    /// (1 per ricerca esatta, 1..3 per ricerca case-insensitive Unicode).
    lead_buf: [3]u8 = .{ 0, 0, 0 },
    lead_len: u8 = 0,

    const QStep = struct { cp: ?u21, raw: u8 };

    pub fn compile(query: []const u8) CompiledQuery {
        var cq: CompiledQuery = .{
            .raw = query,
            .case_sensitive = false,
            .ascii_only = true,
        };
        var pos: usize = 0;
        while (pos < query.len) {
            const st = nextStep(query, pos);
            pos += st.len;
            if (st.len > 1 or st.cp == null) cq.ascii_only = false;
            if (st.cp) |cp| {
                if (isUpper(cp)) cq.case_sensitive = true;
            }
        }
        if (cq.ascii_only and !cq.case_sensitive and query.len <= cq.ascii_lower_buf.len) {
            for (query, 0..) |b, i| {
                cq.ascii_lower_buf[i] = if (b >= 'A' and b <= 'Z') b + 32 else b;
            }
            cq.ascii_lower_len = query.len;
        }
        if (!cq.case_sensitive) {
            var p2: usize = 0;
            while (p2 < query.len and cq.steps_len < cq.steps_buf.len) {
                const st = nextStep(query, p2);
                p2 += st.len;
                cq.steps_buf[cq.steps_len] = .{
                    .cp = if (st.cp) |cp| toLower(cp) else null,
                    .raw = st.raw,
                };
                cq.steps_len += 1;
            }
        }
        if (query.len > 0) {
            if (cq.case_sensitive) {
                cq.lead_buf[0] = query[0];
                cq.lead_len = 1;
            } else if (cq.steps_len > 0) {
                const lb = collectLeadBytes(cq.steps_buf[0]);
                cq.lead_buf = lb.bytes;
                cq.lead_len = lb.len;
            }
        }
        return cq;
    }

    pub fn isEmpty(self: *const CompiledQuery) bool {
        return self.raw.len == 0;
    }

    /// Vero se esiste una corrispondenza case-insensitive a partire da `hay[start]`;
    /// in caso affermativo ritorna l'offset byte di fine dentro `hay`.
    fn matchAtUnicode(self: *const CompiledQuery, hay: []const u8, start: usize) ?usize {
        var pos = start;
        for (self.steps_buf[0..self.steps_len]) |qs| {
            if (pos >= hay.len) return null;
            const hs = nextStep(hay, pos);
            if (qs.cp) |qcp| {
                const hcp = hs.cp orelse return null;
                if (toLower(hcp) != qcp) return null;
            } else {
                if (hs.cp != null or hs.raw != qs.raw) return null;
            }
            pos += hs.len;
        }
        return pos;
    }
};

inline fn utf8LeadByte(cp: u21) u8 {
    if (cp < 0x80) return @intCast(cp);
    if (cp < 0x800) return @intCast(0xC0 | (cp >> 6));
    if (cp < 0x10000) return @intCast(0xE0 | (cp >> 12));
    return @intCast(0xF0 | (cp >> 18));
}

fn addLeadByte(buf: *[3]u8, len: *u8, b: u8) void {
    for (buf[0..len.*]) |x| {
        if (x == b) return;
    }
    buf[len.*] = b;
    len.* += 1;
}

/// Raccoglie tutti e soli i possibili primi byte UTF-8 di un codepoint `hcp`
/// tale che `toLower(hcp) == first.cp` (al più 3 in tutto Unicode).
fn collectLeadBytes(first: CompiledQuery.QStep) struct { bytes: [3]u8, len: u8 } {
    var buf: [3]u8 = .{ 0, 0, 0 };
    var len: u8 = 0;
    const qcp = first.cp orelse {
        addLeadByte(&buf, &len, first.raw);
        return .{ .bytes = buf, .len = len };
    };
    addLeadByte(&buf, &len, utf8LeadByte(qcp));
    if (qcp >= 'a' and qcp <= 'z') {
        addLeadByte(&buf, &len, @intCast(qcp - 32));
        if (qcp == 'i') addLeadByte(&buf, &len, utf8LeadByte(0x0130)); // İ (0xC4)
        if (qcp == 's') addLeadByte(&buf, &len, utf8LeadByte(0x017F)); // ſ (0xC5)
        if (qcp == 'k') addLeadByte(&buf, &len, utf8LeadByte(0x212A)); // K (0xE2)
    } else if (qcp == 0x00DF) {
        addLeadByte(&buf, &len, utf8LeadByte(0x1E9E)); // ẞ (0xE1)
    } else if (qcp == 0x00FF) {
        addLeadByte(&buf, &len, utf8LeadByte(0x0178)); // Ÿ (0xC5)
    } else if ((qcp >= 0x00E0 and qcp <= 0x00F6) or (qcp >= 0x00F8 and qcp <= 0x00FE)) {
        addLeadByte(&buf, &len, utf8LeadByte(qcp - 32));
    } else if (qcp >= 0x0100 and qcp <= 0x017F) {
        if (qcp > 0x0100) addLeadByte(&buf, &len, utf8LeadByte(qcp - 1));
    } else if (qcp >= 0x0386 and qcp <= 0x03CE) {
        if (qcp == 0x03AC) {
            addLeadByte(&buf, &len, utf8LeadByte(0x0386));
        } else if (qcp >= 0x03AD and qcp <= 0x03AF) {
            addLeadByte(&buf, &len, utf8LeadByte(qcp - 0x25));
        } else if (qcp == 0x03CC) {
            addLeadByte(&buf, &len, utf8LeadByte(0x038C));
        } else if (qcp == 0x03CD) {
            addLeadByte(&buf, &len, utf8LeadByte(0x038E));
        } else if (qcp == 0x03CE) {
            addLeadByte(&buf, &len, utf8LeadByte(0x038F));
        } else if (qcp >= 0x03B1 and qcp <= 0x03CB) {
            addLeadByte(&buf, &len, utf8LeadByte(qcp - 0x20));
            if (qcp == 0x03C3) addLeadByte(&buf, &len, utf8LeadByte(0x03C2)); // ς
        }
    } else if (qcp >= 0x0400 and qcp <= 0x052F) {
        if (qcp >= 0x0450 and qcp <= 0x045F) {
            addLeadByte(&buf, &len, utf8LeadByte(qcp - 0x50));
        } else if (qcp >= 0x0430 and qcp <= 0x044F) {
            addLeadByte(&buf, &len, utf8LeadByte(qcp - 0x20));
        } else if (qcp >= 0x0461) {
            addLeadByte(&buf, &len, utf8LeadByte(qcp - 1));
        }
    }
    return .{ .bytes = buf, .len = len };
}

inline fn asciiLower(b: u8) u8 {
    return if (b >= 'A' and b <= 'Z') b + 32 else b;
}

inline fn isCancelled(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |c| c.load(.monotonic) else false;
}

/// Verifica se `hay[pos..]` soddisfa `cq` sapendo già che `hay[pos]` appartiene
/// ai byte iniziali ammessi `cq.lead_buf[0..cq.lead_len]`.
inline fn verifyCandidate(hay: []const u8, pos: usize, cq: *const CompiledQuery) ?usize {
    if (cq.case_sensitive) {
        const q = cq.raw;
        if (pos + q.len > hay.len) return null;
        if (q.len == 1) return pos + 1;
        if (hay[pos + 1] != q[1]) return null;
        if (q.len == 2 or std.mem.eql(u8, hay[pos + 2 .. pos + q.len], q[2..])) return pos + q.len;
        return null;
    }
    if (cq.ascii_only and cq.ascii_lower_len == cq.raw.len and hay[pos] < 0x80) {
        const q = cq.ascii_lower_buf[0..cq.ascii_lower_len];
        if (pos + q.len <= hay.len) {
            var k: usize = 1;
            while (k < q.len) : (k += 1) {
                const hb = hay[pos + k];
                if (hb >= 0x80) return cq.matchAtUnicode(hay, pos);
                if (asciiLower(hb) != q[k]) return null;
            }
            return pos + q.len;
        }
        return cq.matchAtUnicode(hay, pos);
    }
    return cq.matchAtUnicode(hay, pos);
}

/// Scansione vettoriale a 32 byte/ciclo sui possibili byte iniziali (`n_leads`
/// in 1..3), seguita da `verifyCandidate` sui soli candidati trovati.
fn findNextVec(comptime n_leads: u8, hay: []const u8, from: usize, cq: *const CompiledQuery) ?TextMatch {
    const V = @Vector(32, u8);
    const b0 = cq.lead_buf[0];
    const b1 = if (n_leads >= 2) cq.lead_buf[1] else b0;
    const b2 = if (n_leads >= 3) cq.lead_buf[2] else b0;
    const v0: V = @splat(b0);
    const v1: V = @splat(b1);
    const v2: V = @splat(b2);

    var i = from;
    while (i + 32 <= hay.len) : (i += 32) {
        const chunk: V = hay[i..][0..32].*;
        var mask: u32 = @bitCast(chunk == v0);
        if (n_leads >= 2) mask |= @as(u32, @bitCast(chunk == v1));
        if (n_leads >= 3) mask |= @as(u32, @bitCast(chunk == v2));
        while (mask != 0) {
            const bit = @ctz(mask);
            mask &= mask - 1;
            const pos = i + bit;
            if (verifyCandidate(hay, pos, cq)) |end| {
                return .{ .start = @intCast(pos), .end = @intCast(end) };
            }
        }
    }
    while (i < hay.len) : (i += 1) {
        const b = hay[i];
        const hit = (b == b0) or (n_leads >= 2 and b == b1) or (n_leads >= 3 and b == b2);
        if (hit) {
            if (verifyCandidate(hay, i, cq)) |end| {
                return .{ .start = @intCast(i), .end = @intCast(end) };
            }
        }
    }
    return null;
}

/// Trova il prossimo match di `cq` in `hay` a partire da `from`, ritornando
/// `[start, end)` in byte offset di `hay`, oppure `null`.
pub fn findNext(hay: []const u8, from: usize, cq: *const CompiledQuery) ?TextMatch {
    if (cq.raw.len == 0 or cq.lead_len == 0 or from >= hay.len) return null;
    return switch (cq.lead_len) {
        1 => findNextVec(1, hay, from, cq),
        2 => findNextVec(2, hay, from, cq),
        else => findNextVec(3, hay, from, cq),
    };
}

// ── Ricerca in testo e codice ────────────────────────────────────────────────

/// Cerca `query` in `text` (max `max_matches` match non sovrapposti).
/// Se `text.len > std.math.maxInt(u32)` limita la scansione a 4 GiB − 1.
pub fn searchText(
    gpa: std.mem.Allocator,
    text: []const u8,
    query: []const u8,
    max_matches: usize,
    cancel: ?*const std.atomic.Value(bool),
) !SearchOutcome {
    const cq = CompiledQuery.compile(query);
    if (cq.isEmpty() or text.len == 0 or max_matches == 0) return .{};

    var list: std.ArrayList(TextMatch) = .empty;
    errdefer list.deinit(gpa);

    const limit = @min(text.len, std.math.maxInt(u32));
    const hay = text[0..limit];
    var pos: usize = 0;
    var check_at: usize = 4096;
    var capped = false;

    while (pos < hay.len) {
        if (pos >= check_at) {
            if (isCancelled(cancel)) {
                list.deinit(gpa);
                return .{ .cancelled = true };
            }
            check_at = pos + 4096;
        }
        // Cerca a fette da ~64 KiB quando è attivo `cancel` così anche su file
        // enormi senza match l'annullamento risponde entro pochi microsecondi.
        const slice_end = if (cancel != null and hay.len - pos > 65536) blk: {
            var e = pos + 65536;
            // Non spezzare una sequenza UTF-8 a metà.
            while (e < hay.len and (hay[e] & 0xC0) == 0x80) e += 1;
            break :blk e;
        } else hay.len;

        const m = findNext(hay[0..slice_end], pos, &cq) orelse {
            if (slice_end >= hay.len) break;
            // Sovrapposizione fra fette: almeno `cq.raw.len * 3` byte indietro
            // (un codepoint Unicode può occupare fino a 3 byte per 1 byte ASCII).
            const overlap = @min(slice_end - pos, @max(cq.raw.len * 4, 16));
            var next_p = slice_end - overlap;
            while (next_p < slice_end and (hay[next_p] & 0xC0) == 0x80) next_p += 1;
            pos = if (next_p > pos) next_p else slice_end;
            continue;
        };

        if (list.items.len >= max_matches) {
            capped = true;
            break;
        }
        try list.append(gpa, m);
        pos = m.end;
    }

    return .{
        .results = .{ .text = try list.toOwnedSlice(gpa) },
        .capped = capped,
    };
}

/// Scansione incrementale per modalità `-f` (follow): cerca solo nella coda
/// accodata dopo `old_len`, partendo con un margine di sovrapposizione prima di
/// `old_len` per cogliere eventuali match a cavallo del confine, senza duplicare
/// match già trovati prima di `prev_last_end`. Accoda i nuovi match in `out`.
pub fn searchTextTail(
    gpa: std.mem.Allocator,
    text: []const u8,
    old_len: usize,
    prev_last_end: usize,
    query: []const u8,
    max_matches: usize,
    out: *std.ArrayList(TextMatch),
    cancel: ?*const std.atomic.Value(bool),
) !struct { added: usize, capped: bool, cancelled: bool } {
    const cq = CompiledQuery.compile(query);
    if (cq.isEmpty() or text.len <= old_len or max_matches == 0) {
        return .{ .added = 0, .capped = false, .cancelled = false };
    }
    const limit = @min(text.len, std.math.maxInt(u32));
    const hay = text[0..limit];

    // Margine a sinistra di `old_len`: sufficiente anche per match a cavallo con
    // caratteri multibyte (fino a 4 byte per codepoint della query).
    const back = @max(cq.raw.len * 4, 16);
    var pos = @max(prev_last_end, old_len -| back);
    // Allinea a confine UTF-8 (a sinistra se siamo su un byte di continuazione).
    while (pos > prev_last_end and pos < hay.len and (hay[pos] & 0xC0) == 0x80) pos -= 1;

    var added: usize = 0;
    var capped = false;
    var check_at = pos + 4096;

    while (pos < hay.len) {
        if (pos >= check_at) {
            if (isCancelled(cancel)) return .{ .added = added, .capped = false, .cancelled = true };
            check_at = pos + 4096;
        }
        const m = findNext(hay, pos, &cq) orelse break;
        pos = m.end;
        // Se termina tutto prima di `old_len` era già stato coperto dalla scansione precedente.
        if (m.end <= old_len) continue;
        if (m.start < prev_last_end) continue;
        if (out.items.len >= max_matches) {
            capped = true;
            break;
        }
        try out.append(gpa, m);
        added += 1;
    }
    return .{ .added = added, .capped = capped, .cancelled = false };
}

// ── Ricerca in Markdown (testo leggibile senza sintassi) ─────────────────────

/// Accoda in `out` il testo leggibile degli `spans` di un paragrafo/titolo/cella
/// Markdown: esattamente gli stessi caratteri che `md_layout.atomsOf` emette
/// (niente sintassi `**`, `*`, `` ` ``, URL dei link; immagini come `[alt]`,
/// `hard_break` come `\n` così le parole prima/dopo non si fondono).
pub fn appendMdSpansPlain(gpa: std.mem.Allocator, out: *std.ArrayList(u8), spans: []const md.Span) !void {
    for (spans) |s| {
        if (s.hard_break) {
            try out.append(gpa, '\n');
            continue;
        }
        if (s.image) {
            const alt = if (s.text.len > 0) s.text else std.fs.path.basename(s.url);
            try out.append(gpa, '[');
            try out.appendSlice(gpa, alt);
            try out.append(gpa, ']');
            continue;
        }
        try out.appendSlice(gpa, s.text);
    }
}

/// Cerca `query` nel testo leggibile dei blocchi Markdown (`md.parse`),
/// assegnando a ciascuna unità testuale (paragrafo, titolo, blocco codice, cella
/// di tabella) lo stesso `unit` progressivo usato da `md_layout`.
pub fn searchMarkdown(
    gpa: std.mem.Allocator,
    blocks: []const md.Block,
    query: []const u8,
    max_matches: usize,
    cancel: ?*const std.atomic.Value(bool),
) !SearchOutcome {
    const cq = CompiledQuery.compile(query);
    if (cq.isEmpty() or blocks.len == 0 or max_matches == 0) return .{};

    var ctx: MdSearchCtx = .{
        .gpa = gpa,
        .cq = &cq,
        .max_matches = max_matches,
        .cancel = cancel,
    };
    defer ctx.buf.deinit(gpa);
    errdefer ctx.out.deinit(gpa);

    try ctx.visitBlocks(blocks);
    if (ctx.cancelled) {
        ctx.out.deinit(gpa);
        return .{ .cancelled = true };
    }
    return .{
        .results = .{ .markdown = try ctx.out.toOwnedSlice(gpa) },
        .capped = ctx.capped,
    };
}

const MdSearchCtx = struct {
    gpa: std.mem.Allocator,
    cq: *const CompiledQuery,
    max_matches: usize,
    cancel: ?*const std.atomic.Value(bool),
    unit: u32 = 0,
    buf: std.ArrayList(u8) = .empty,
    out: std.ArrayList(MdMatch) = .empty,
    capped: bool = false,
    cancelled: bool = false,

    fn scanUnit(self: *MdSearchCtx, plain: []const u8) !void {
        const uid = self.unit;
        self.unit += 1;
        if (self.capped or self.cancelled or plain.len == 0) return;
        if ((uid & 63) == 0 and isCancelled(self.cancel)) {
            self.cancelled = true;
            return;
        }
        const limit = @min(plain.len, std.math.maxInt(u32));
        const hay = plain[0..limit];
        var pos: usize = 0;
        while (pos < hay.len) {
            const m = findNext(hay, pos, self.cq) orelse break;
            if (self.out.items.len >= self.max_matches) {
                self.capped = true;
                return;
            }
            try self.out.append(self.gpa, .{ .unit = uid, .start = m.start, .end = m.end });
            pos = m.end;
        }
    }

    fn visitSpansUnit(self: *MdSearchCtx, spans: []const md.Span) !void {
        self.buf.clearRetainingCapacity();
        try appendMdSpansPlain(self.gpa, &self.buf, spans);
        try self.scanUnit(self.buf.items);
    }

    fn visitBlocks(self: *MdSearchCtx, blocks: []const md.Block) anyerror!void {
        for (blocks) |blk| {
            if (self.capped or self.cancelled) return;
            switch (blk) {
                .paragraph => |spans| try self.visitSpansUnit(spans),
                .heading => |h| try self.visitSpansUnit(h.spans),
                .code => |c| try self.scanUnit(c.text),
                .rule => {},
                .quote => |inner| try self.visitBlocks(inner),
                .list => |list| {
                    for (list.items) |item| {
                        if (self.capped or self.cancelled) return;
                        if (item.blocks.len == 0) {
                            // Come `md_layout.listBlock`: un item vuoto emette una flow vuota.
                            self.unit += 1;
                        } else {
                            try self.visitBlocks(item.blocks);
                        }
                    }
                },
                .table => |t| {
                    const n = t.aligns.len;
                    if (n == 0) continue;
                    for (0..n) |c| {
                        if (self.capped or self.cancelled) return;
                        const cell = if (c < t.header.len) t.header[c] else &.{};
                        try self.visitSpansUnit(cell);
                    }
                    for (t.rows) |row| {
                        for (0..n) |c| {
                            if (self.capped or self.cancelled) return;
                            const cell = if (c < row.len) row[c] else &.{};
                            try self.visitSpansUnit(cell);
                        }
                    }
                },
            }
        }
    }
};

// ── Ricerca in tabelle CSV / foglio attivo workbook ──────────────────────────

/// Cerca `query` cella per cella in `csv` (intestazione = `row 0`, righe dati =
/// `row 1..`), mai a cavallo di due celle.
pub fn searchTable(
    gpa: std.mem.Allocator,
    csv: decoder_mod.CsvData,
    query: []const u8,
    max_matches: usize,
    cancel: ?*const std.atomic.Value(bool),
) !SearchOutcome {
    const cq = CompiledQuery.compile(query);
    if (cq.isEmpty() or csv.headers.len == 0 or max_matches == 0) return .{};

    var out: std.ArrayList(TableMatch) = .empty;
    errdefer out.deinit(gpa);
    var capped = false;

    // Riga 0: intestazioni.
    for (csv.headers, 0..) |cell, ci| {
        if (capped) break;
        if (try scanTableCell(gpa, &out, 0, @intCast(ci), cell, &cq, max_matches)) {
            capped = true;
            break;
        }
    }

    // Righe dati: 1..csv.rows.len.
    for (csv.rows, 0..) |row, ri| {
        if (capped) break;
        if ((ri & 255) == 0 and isCancelled(cancel)) {
            out.deinit(gpa);
            return .{ .cancelled = true };
        }
        const row_idx: u32 = @intCast(ri + 1);
        for (row, 0..) |cell, ci| {
            if (try scanTableCell(gpa, &out, row_idx, @intCast(ci), cell, &cq, max_matches)) {
                capped = true;
                break;
            }
        }
    }

    return .{
        .results = .{ .table = try out.toOwnedSlice(gpa) },
        .capped = capped,
    };
}

fn scanTableCell(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(TableMatch),
    row: u32,
    col: u32,
    cell: []const u8,
    cq: *const CompiledQuery,
    max_matches: usize,
) !bool {
    if (cell.len == 0) return false;
    const limit = @min(cell.len, std.math.maxInt(u32));
    const hay = cell[0..limit];
    var pos: usize = 0;
    while (pos < hay.len) {
        const m = findNext(hay, pos, cq) orelse break;
        if (out.items.len >= max_matches) return true;
        try out.append(gpa, .{
            .row = row,
            .col = col,
            .byte_start = m.start,
            .byte_end = m.end,
        });
        pos = m.end;
    }
    return false;
}

// ── Ricerca binaria per viewport e primo match visibile ──────────────────────

/// Indice del primo `TextMatch` con `end > offset` (ricerca binaria).
pub fn firstTextMatchAfter(matches: []const TextMatch, offset: u32) usize {
    var lo: usize = 0;
    var hi: usize = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].end <= offset) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Indice del primo `TextMatch` con `start >= offset` (per scegliere il match
/// attivo dal punto visibile; ritorna 0 se nessuno segue → wrap-around).
pub fn firstTextMatchFrom(matches: []const TextMatch, offset: u32) usize {
    if (matches.len == 0) return 0;
    var lo: usize = 0;
    var hi: usize = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].start < offset) lo = mid + 1 else hi = mid;
    }
    return if (lo < matches.len) lo else 0;
}

/// Indice del primo `MdMatch` con `unit >= min_unit` (ricerca binaria).
pub fn firstMdMatchFromUnit(matches: []const MdMatch, min_unit: u32) usize {
    var lo: usize = 0;
    var hi: usize = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].unit < min_unit) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Indice del primo `TableMatch` con `row >= min_row` (ricerca binaria).
pub fn firstTableMatchFromRow(matches: []const TableMatch, min_row: u32) usize {
    var lo: usize = 0;
    var hi: usize = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].row < min_row) lo = mid + 1 else hi = mid;
    }
    return lo;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "smart-case: minuscolo ignora maiuscole, maiuscola è esatta (italiano, greco, cirillico)" {
    const gpa = testing.allocator;

    // 1) Tutto minuscolo → case-insensitive anche su accenti italiani, greco, cirillico.
    const sample = "Perchè PERCHÈ È arrivato Σίγμα σίγμα ςίγμα Жизнь жизнь";
    {
        var r = try searchText(gpa, sample, "perchè", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len);
        try testing.expectEqualStrings("Perchè", sample[r.results.text[0].start..r.results.text[0].end]);
        try testing.expectEqualStrings("PERCHÈ", sample[r.results.text[1].start..r.results.text[1].end]);
    }
    {
        var r = try searchText(gpa, sample, "è", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 3), r.results.text.len);
        try testing.expectEqualStrings("È", sample[r.results.text[2].start..r.results.text[2].end]);
    }
    {
        var r = try searchText(gpa, sample, "σίγμα", 100, null);
        defer r.deinit(gpa);
        // Trova Σίγμα, σίγμα e anche ςίγμα (sigma finale).
        try testing.expectEqual(@as(usize, 3), r.results.text.len);
        try testing.expectEqualStrings("Σίγμα", sample[r.results.text[0].start..r.results.text[0].end]);
    }
    {
        var r = try searchText(gpa, sample, "жизнь", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len);
        try testing.expectEqualStrings("Жизнь", sample[r.results.text[0].start..r.results.text[0].end]);
        try testing.expectEqualStrings("жизнь", sample[r.results.text[1].start..r.results.text[1].end]);
    }

    // 2) Almeno una maiuscola → ricerca esatta (anche maiuscola accentata/greca/cirillica).
    {
        var r = try searchText(gpa, sample, "È", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len); // PERCHÈ + È
        try testing.expectEqualStrings("È", sample[r.results.text[0].start..r.results.text[0].end]);
    }
    {
        var r = try searchText(gpa, sample, "Σίγμα", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        try testing.expectEqualStrings("Σίγμα", sample[r.results.text[0].start..r.results.text[0].end]);
    }
    {
        var r = try searchText(gpa, sample, "Жизнь", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        try testing.expectEqualStrings("Жизнь", sample[r.results.text[0].start..r.results.text[0].end]);
    }
}

test "offset byte originali quando maiuscolo e minuscolo hanno lunghezze byte diverse" {
    const gpa = testing.allocator;
    // İ (U+0130, 2 byte: C4 B0) → 'i' (1 byte); K (U+212A, 3 byte: E2 84 AA) → 'k' (1 byte);
    // ẞ (U+1E9E, 3 byte: E1 BA 9E) → ß (U+00DF, 2 byte: C3 9F).
    const hay = "a\u{0130}b \u{212A}m stra\u{1E9E}e";
    {
        var r = try searchText(gpa, hay, "aib", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        const m = r.results.text[0];
        try testing.expectEqualStrings("a\u{0130}b", hay[m.start..m.end]);
        try testing.expectEqual(@as(u32, 4), m.end - m.start); // 1 + 2 + 1 byte
    }
    {
        var r = try searchText(gpa, hay, "km", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        const m = r.results.text[0];
        try testing.expectEqualStrings("\u{212A}m", hay[m.start..m.end]);
        try testing.expectEqual(@as(u32, 4), m.end - m.start); // 3 + 1 byte
    }
    {
        var r = try searchText(gpa, hay, "straße", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        const m = r.results.text[0];
        try testing.expectEqualStrings("stra\u{1E9E}e", hay[m.start..m.end]);
        try testing.expectEqual(@as(u32, 8), m.end - m.start); // 4 + 3 + 1 byte
    }
}

test "bordo inizio/fine, sovrapposti non sovrapposti, query vuota e UTF-8 rotto" {
    const gpa = testing.allocator;

    // Inizio e fine esatti.
    {
        var r = try searchText(gpa, "ciao mondo ciao", "ciao", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len);
        try testing.expectEqual(@as(u32, 0), r.results.text[0].start);
        try testing.expectEqual(@as(u32, 4), r.results.text[0].end);
        try testing.expectEqual(@as(u32, 11), r.results.text[1].start);
        try testing.expectEqual(@as(u32, 15), r.results.text[1].end);
    }

    // Sovrapposti: scelta non sovrapposti ("aa" in "aaa" = 1 match [0, 2); in "aaaa" = 2).
    {
        var r = try searchText(gpa, "aaa", "aa", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        try testing.expectEqual(@as(u32, 0), r.results.text[0].start);
        try testing.expectEqual(@as(u32, 2), r.results.text[0].end);
    }
    {
        var r = try searchText(gpa, "aaaa", "aa", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len);
        try testing.expectEqual(@as(u32, 2), r.results.text[1].start);
    }

    // Query vuota → 0 match.
    {
        var r = try searchText(gpa, "abc", "", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.results.len());
    }

    // UTF-8 invalido (byte isolati 0xFF, 0xC3 troncato, 0x80 continuazione orfana):
    // nessun crash e match trovati prima e dopo i byte rotti.
    const broken = "alfa\xff\xc3beta\x80ALFA\xe2\x82";
    {
        var r = try searchText(gpa, broken, "alfa", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.text.len);
        try testing.expectEqualStrings("alfa", broken[r.results.text[0].start..r.results.text[0].end]);
        try testing.expectEqualStrings("ALFA", broken[r.results.text[1].start..r.results.text[1].end]);
    }
    {
        // Anche con query non-ASCII contro buffer con UTF-8 rotto.
        var r = try searchText(gpa, "caff\xff\xc3\xa8\x80", "è", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.text.len);
        try testing.expectEqualStrings("è", "caff\xff\xc3\xa8\x80"[r.results.text[0].start..r.results.text[0].end]);
    }
}

test "tetto max_matches, annullamento e coda incrementale -f" {
    const gpa = testing.allocator;

    // Tetto: 50 'a' con limite 10 → 10 match e capped = true.
    {
        const hay: [50]u8 = @splat('a');
        var r = try searchText(gpa, &hay, "a", 10, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 10), r.results.text.len);
        try testing.expect(r.capped);
        try testing.expect(!r.cancelled);
    }

    // Annullamento tramite flag atomico.
    {
        const big = try gpa.alloc(u8, 200_000);
        defer gpa.free(big);
        @memset(big, 'x');
        var cancel = std.atomic.Value(bool).init(true);
        var r = try searchText(gpa, big, "z", 100, &cancel);
        defer r.deinit(gpa);
        try testing.expect(r.cancelled);
        try testing.expectEqual(@as(usize, 0), r.results.len());
    }

    // Coda incrementale -f: match a cavallo del confine `old_len` trovato senza duplicare i vecchi.
    {
        const full = "ciao err" ++ "ore qui e altro ERRORE dopo";
        const old_len: usize = 8; // taglia proprio a metà di "errore"
        var initial = try searchText(gpa, full[0..old_len], "errore", 100, null);
        defer initial.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), initial.results.text.len);

        var acc: std.ArrayList(TextMatch) = .empty;
        defer acc.deinit(gpa);
        const tail = try searchTextTail(gpa, full, old_len, 0, "errore", 100, &acc, null);
        try testing.expectEqual(@as(usize, 2), tail.added);
        try testing.expect(!tail.capped);
        try testing.expectEqualStrings("errore", full[acc.items[0].start..acc.items[0].end]);
        try testing.expectEqualStrings("ERRORE", full[acc.items[1].start..acc.items[1].end]);

        // Un'altra coda con prefisso identico non deve duplicare i match già trovati.
        const full2 = full ++ " fine";
        const tail2 = try searchTextTail(gpa, full2, full.len, acc.items[1].end, "errore", 100, &acc, null);
        try testing.expectEqual(@as(usize, 0), tail2.added);
        try testing.expectEqual(@as(usize, 2), acc.items.len);
    }
}

test "searchMarkdown: cerca testo leggibile senza sintassi (grassetto, link, codice, tabelle)" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const src =
        \\# Titolo **importante**
        \\
        \\**ciao** mondo con [un link](https://example.com) e `codice`.
        \\
        \\| ColA | ColB |
        \\| --- | --- |
        \\| uno | due |
    ;
    const blocks = try md.parse(arena_state.allocator(), src);

    // "**ciao** mondo" si trova cercando "ciao mondo".
    {
        var r = try searchMarkdown(gpa, blocks, "ciao mondo", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.markdown.len);
        try testing.expectEqual(@as(u32, 1), r.results.markdown[0].unit); // unit 0 = heading, unit 1 = paragraph
    }
    // La sintassi "**" o l'URL del link non sono testo leggibile.
    {
        var r = try searchMarkdown(gpa, blocks, "**", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.results.markdown.len);
    }
    {
        var r = try searchMarkdown(gpa, blocks, "example.com", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.results.markdown.len);
    }
    // Le celle della tabella Markdown non matchano a cavallo di due celle.
    {
        var r = try searchMarkdown(gpa, blocks, "uno due", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.results.markdown.len);
    }
    {
        var r = try searchMarkdown(gpa, blocks, "due", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.results.markdown.len);
    }
}

test "searchTable: intestazioni e righe dati, mai a cavallo di due celle" {
    const gpa = testing.allocator;
    var hdr = [_][]const u8{ "Nome", "Città", "Note" };
    var r0 = [_][]const u8{ "Mario", "Torino", "ok" };
    var r1 = [_][]const u8{ "città-vecchia", "Milano", "Mario Rossi" };
    var rows = [_][][]const u8{ &r0, &r1 };
    const csv: decoder_mod.CsvData = .{ .headers = &hdr, .rows = &rows };

    // "città" trova sia l'intestazione (row 0, col 1) sia la riga 2 (row 2, col 0).
    {
        var r = try searchTable(gpa, csv, "città", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.results.table.len);
        try testing.expectEqual(@as(u32, 0), r.results.table[0].row);
        try testing.expectEqual(@as(u32, 1), r.results.table[0].col);
        try testing.expectEqual(@as(u32, 2), r.results.table[1].row);
        try testing.expectEqual(@as(u32, 0), r.results.table[1].col);
    }
    // Mai a cavallo tra due celle ("MarioTorino" o "Mario\tTorino").
    {
        var r = try searchTable(gpa, csv, "MarioTorino", 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.results.table.len);
    }
}

// ── Geometria pura della barra di ricerca (#70) ──────────────────────────────
// Condivisa da `search_bar.zig` (disegno + hit-test mouse) e testabile qui
// senza dipendenze GUI.

pub const bar_h: i32 = 38;
pub const bar_margin: i32 = 12;

pub const ScreenRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const BarRect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    valid: bool = false,

    /// Vero se il punto `(px, py)` cade nel rettangolo esterno (bordo 1 px incluso).
    pub fn hit(self: BarRect, px: f32, py: f32) bool {
        if (!self.valid or self.w <= 0 or self.h <= 0) return false;
        return px >= @as(f32, @floatFromInt(self.x - 1)) and
            px < @as(f32, @floatFromInt(self.x + self.w + 1)) and
            py >= @as(f32, @floatFromInt(self.y - 1)) and
            py < @as(f32, @floatFromInt(self.y + self.h + 1));
    }
};

pub fn barWidth(W: u32) i32 {
    const wi: i32 = @intCast(W);
    if (wi <= 24) return wi;
    return std.math.clamp(wi - bar_margin * 2, @min(220, wi - bar_margin * 2), 380);
}

/// Calcola posizione e dimensioni della barra in una finestra `W×H`. Se il
/// rettangolo a schermo del match attivo `active_screen` si sovrappone alla
/// posizione normale in alto a destra, sposta la barra appena sotto il match.
pub fn computeBarRect(W: u32, H: u32, active_screen: ?ScreenRect) BarRect {
    if (W < 120 or H < 60) return .{};
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const bw = barWidth(W);
    const bx = @max(bar_margin, wi - bar_margin - bw);
    var by: i32 = bar_margin;

    if (active_screen) |mr| {
        const bxf: f32 = @floatFromInt(bx);
        const by1f: f32 = @floatFromInt(by + bar_h + 6);
        if (mr.y0 < by1f and mr.y1 > 0 and mr.x1 > bxf - 8 and mr.x0 < @as(f32, @floatFromInt(bx + bw))) {
            const shifted: i32 = @intFromFloat(@ceil(mr.y1) + 10.0);
            if (shifted + bar_h + bar_margin <= hi) by = shifted;
        }
    }
    return .{ .x = bx, .y = by, .w = bw, .h = bar_h, .valid = true };
}

/// Trova l'offset in byte del confine di codepoint più vicino a `mx`, date le
/// ascisse `char_xs` (relative all'inizio del testo) e i relativi offset byte
/// `char_bytes`, tenendo conto dello scorrimento orizzontale `text_shift`.
pub fn cursorByteAtX(in_x0: i32, text_shift: i32, char_xs: []const i32, char_bytes: []const u16, mx: f32) usize {
    if (char_xs.len == 0 or char_bytes.len != char_xs.len) return 0;
    const rel = mx - @as(f32, @floatFromInt(in_x0 - text_shift));
    var best_idx: usize = 0;
    var best_dist: f32 = @abs(rel - @as(f32, @floatFromInt(char_xs[0])));
    for (char_xs[1..], 1..) |cx, i| {
        const d = @abs(rel - @as(f32, @floatFromInt(cx)));
        if (d <= best_dist) {
            best_dist = d;
            best_idx = i;
        }
    }
    return char_bytes[best_idx];
}

test "geometria barra ricerca: posizione, spostamento anti-collisione, hit e cursore" {
    // 1) Finestra normale 1000x700 senza collisione: in alto a destra.
    const r0 = computeBarRect(1000, 700, null);
    try testing.expect(r0.valid);
    try testing.expectEqual(@as(i32, 380), r0.w);
    try testing.expectEqual(@as(i32, 1000 - 12 - 380), r0.x);
    try testing.expectEqual(@as(i32, 12), r0.y);
    try testing.expect(r0.hit(700, 25));
    try testing.expect(r0.hit(@floatFromInt(r0.x - 1), @floatFromInt(r0.y - 1)));
    try testing.expect(!r0.hit(500, 25));
    try testing.expect(!r0.hit(700, 60));

    // 2) Match attivo in alto a destra (y=8..26, x=800..900): la barra scende sotto.
    const r1 = computeBarRect(1000, 700, .{ .x0 = 800, .y0 = 8, .x1 = 900, .y1 = 26 });
    try testing.expect(r1.valid);
    try testing.expectEqual(r0.x, r1.x);
    try testing.expectEqual(@as(i32, 36), r1.y);
    // Il vecchio rettangolo in alto (y=20) non fa più hit, quello spostato (y=50) sì.
    try testing.expect(!r1.hit(700, 20));
    try testing.expect(r1.hit(700, 50));

    // 3) Finestra stretta 360x560: la barra si restringe con margini 12 px.
    const r2 = computeBarRect(360, 560, null);
    try testing.expectEqual(@as(i32, 336), r2.w);
    try testing.expectEqual(@as(i32, 12), r2.x);

    // 4) Posizionamento cursore su testo UTF-8 ("caffè": c=0, a=1, f=2, f=3, è=4..6).
    const xs = [_]i32{ 0, 8, 16, 22, 28, 36 };
    const bs = [_]u16{ 0, 1, 2, 3, 4, 6 };
    try testing.expectEqual(@as(usize, 0), cursorByteAtX(100, 0, &xs, &bs, 95));
    try testing.expectEqual(@as(usize, 2), cursorByteAtX(100, 0, &xs, &bs, 117));
    try testing.expectEqual(@as(usize, 4), cursorByteAtX(100, 0, &xs, &bs, 129));
    try testing.expectEqual(@as(usize, 6), cursorByteAtX(100, 0, &xs, &bs, 200));
    // Con text_shift = 10, mx=118 corrisponde a rel=28 → byte 4.
    try testing.expectEqual(@as(usize, 4), cursorByteAtX(100, 10, &xs, &bs, 118));
}

// ── Priorità di copia (`Ctrl+C`) a barra aperta (#70) ────────────────────────

pub const CopyTarget = enum { field_sel, doc_sel, query, none };

/// Regola di `Ctrl+C` con barra di ricerca aperta:
/// 1) se nel campo c'è una selezione, copia quella;
/// 2) altrimenti, se c'è una selezione nel documento, copia quella;
/// 3) altrimenti, se la query non è vuota, copia la query;
/// 4) altrimenti non copia nulla.
pub fn copyTarget(field_has_sel: bool, doc_has_sel: bool, query_non_empty: bool) CopyTarget {
    if (field_has_sel) return .field_sel;
    if (doc_has_sel) return .doc_sel;
    if (query_non_empty) return .query;
    return .none;
}

test "copyTarget: priorità selezione campo → selezione documento → query → niente" {
    try testing.expectEqual(CopyTarget.field_sel, copyTarget(true, true, true));
    try testing.expectEqual(CopyTarget.field_sel, copyTarget(true, false, true));
    try testing.expectEqual(CopyTarget.doc_sel, copyTarget(false, true, true));
    try testing.expectEqual(CopyTarget.doc_sel, copyTarget(false, true, false));
    try testing.expectEqual(CopyTarget.query, copyTarget(false, false, true));
    try testing.expectEqual(CopyTarget.none, copyTarget(false, false, false));
}

test "collectLeadBytes: completo su tutti i codepoint Unicode e sui confini dei blocchi" {
    // Verifica esaustiva: per OGNI codepoint Unicode valido `cp`, il primo byte
    // UTF-8 di `cp` deve sempre essere incluso nei lead byte di `toLower(cp)`.
    var cp_u: u32 = 0;
    while (cp_u <= 0x10FFFF) : (cp_u += 1) {
        if (cp_u >= 0xD800 and cp_u <= 0xDFFF) continue;
        const cp: u21 = @intCast(cp_u);
        const low = toLower(cp);
        const lb = collectLeadBytes(.{ .cp = low, .raw = 0 });
        const want = utf8LeadByte(cp);
        var found = false;
        for (lb.bytes[0..lb.len]) |b| {
            if (b == want) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    // Controlla anche la corrispondenza su tutti i confini multi-byte (İ, ſ, K, ẞ, Ÿ, ς)
    // attraverso il percorso vettoriale (> 32 byte di prefisso e suffisso).
    const gpa = testing.allocator;
    const pad: [40]u8 = @splat('x');
    const sample = pad ++ " İ ſ K ẞ Ÿ ς è È ж Ж Ciao " ++ pad;
    inline for (.{
        .{ "i", 2 }, // İ + i in "Ciao"
        .{ "s", 1 },
        .{ "k", 1 },
        .{ "ß", 1 },
        .{ "ÿ", 1 },
        .{ "σ", 1 },
        .{ "è", 2 },
        .{ "ж", 2 },
        .{ "Ciao", 1 },
        .{ "ciao", 1 },
    }) |pair| {
        var r = try searchText(gpa, sample, pair[0], 100, null);
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, pair[1]), r.results.len());
    }
}

// ── Ricerca nei PDF: ordine pagine e proiezione a schermo (#70) ──────────────

/// Restituisce il numero di pagina (1-based) al passo `step_idx` (`0..total-1`)
/// partendo da `start_page` (1-based) in avanti con wrap-around alla pagina 1.
pub fn pdfPageOrder(start_page: u32, total_pages: u32, step_idx: u32) u32 {
    if (total_pages == 0) return 1;
    const base = if (start_page >= 1 and start_page <= total_pages) start_page - 1 else 0;
    return ((base + step_idx) % total_pages) + 1;
}

/// Accoda in `matches_buf` e `rects_buf` i rettangoli restituiti dal plugin per
/// una pagina PDF, raggruppando rettangoli contigui con lo stesso `match_id` in
/// un SOLO `PdfMatch` (così un risultato PDFium spezzato su più righe conta come
/// 1 solo risultato ed è evidenziato per intero). Ritorna `true` se viene
/// raggiunto il tetto `max_matches` sul numero di risultati logici.
pub fn appendPdfPageRects(
    gpa: std.mem.Allocator,
    matches_buf: *std.ArrayList(PdfMatch),
    rects_buf: *std.ArrayList(PdfRect),
    page: u32,
    page_rects: []const decoder_mod.PdfSearchRect,
    max_matches: usize,
) !bool {
    var i: usize = 0;
    while (i < page_rects.len) {
        if (matches_buf.items.len >= max_matches) return true;
        const gid = page_rects[i].match_id;
        const r_start: u32 = @intCast(rects_buf.items.len);
        var r_len: u32 = 0;
        while (i < page_rects.len and page_rects[i].match_id == gid) : (i += 1) {
            const r = page_rects[i];
            try rects_buf.append(gpa, .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 });
            r_len += 1;
        }
        if (r_len > 0) {
            try matches_buf.append(gpa, .{ .page = page, .rect_start = r_start, .rect_len = r_len });
        }
    }
    return false;
}

/// Proietta un `PdfRect` (normalizzato `[0, 1]`, origine in alto a sinistra
/// nell'orientamento nativo della pagina PDF renderizzata) in coordinate
/// finestra `W×H`, tenendo conto della rotazione utente (`rotation`: quarti di
/// giro orari via tasto `r`), di `aspect_fit`, `zoom` e `pan_x/pan_y`.
pub fn pdfRectToScreen(
    r: PdfRect,
    W: u32,
    H: u32,
    src_w: u32,
    src_h: u32,
    rotation: u2,
    zoom: f32,
    pan_x: f32,
    pan_y: f32,
) ?ScreenRect {
    if (W == 0 or H == 0 or src_w == 0 or src_h == 0) return null;
    const rot_coords: [4]f32 = switch (rotation) {
        0 => .{ r.x0, r.y0, r.x1, r.y1 },
        1 => .{ 1.0 - r.y1, r.x0, 1.0 - r.y0, r.x1 },
        2 => .{ 1.0 - r.x1, 1.0 - r.y1, 1.0 - r.x0, 1.0 - r.y0 },
        3 => .{ r.y0, 1.0 - r.x1, r.y1, 1.0 - r.x0 },
    };
    const log_w = if (rotation == 1 or rotation == 3) src_h else src_w;
    const log_h = if (rotation == 1 or rotation == 3) src_w else src_h;
    const fit = aspect_fit.sizePx(log_w, log_h, W, H) orelse return null;
    const zs = aspect_fit.pixels(fit, zoom);
    const fit_w_f: f32 = @floatFromInt(zs[0]);
    const fit_h_f: f32 = @floatFromInt(zs[1]);
    const fit_x: f32 = @floatFromInt(@divFloor(@as(i32, @intCast(W)) - @as(i32, @intCast(zs[0])), 2) + @as(i32, @intFromFloat(pan_x)));
    const fit_y: f32 = @floatFromInt(@divFloor(@as(i32, @intCast(H)) - @as(i32, @intCast(zs[1])), 2) + @as(i32, @intFromFloat(pan_y)));
    return .{
        .x0 = fit_x + rot_coords[0] * fit_w_f,
        .y0 = fit_y + rot_coords[1] * fit_h_f,
        .x1 = fit_x + rot_coords[2] * fit_w_f,
        .y1 = fit_y + rot_coords[3] * fit_h_f,
    };
}

/// Rettangolo unione a schermo di tutti i rettangoli di un `PdfMatch` (usato per
/// lo scorrimento verso il match attivo e per evitare che la barra lo copra).
pub fn pdfMatchScreenRect(
    m: PdfMatch,
    rects: []const PdfRect,
    W: u32,
    H: u32,
    src_w: u32,
    src_h: u32,
    rotation: u2,
    zoom: f32,
    pan_x: f32,
    pan_y: f32,
) ?ScreenRect {
    const start: usize = m.rect_start;
    const end: usize = @min(start + m.rect_len, rects.len);
    if (start >= end) return null;
    var acc: ?ScreenRect = null;
    for (rects[start..end]) |r| {
        const sr = pdfRectToScreen(r, W, H, src_w, src_h, rotation, zoom, pan_x, pan_y) orelse continue;
        if (acc) |*a| {
            a.x0 = @min(a.x0, sr.x0);
            a.y0 = @min(a.y0, sr.y0);
            a.x1 = @max(a.x1, sr.x1);
            a.y1 = @max(a.y1, sr.y1);
        } else {
            acc = sr;
        }
    }
    return acc;
}

test "pdfPageOrder: parte dalla pagina corrente e fa wrap alla 1" {
    try testing.expectEqual(@as(u32, 3), pdfPageOrder(3, 5, 0));
    try testing.expectEqual(@as(u32, 4), pdfPageOrder(3, 5, 1));
    try testing.expectEqual(@as(u32, 5), pdfPageOrder(3, 5, 2));
    try testing.expectEqual(@as(u32, 1), pdfPageOrder(3, 5, 3));
    try testing.expectEqual(@as(u32, 2), pdfPageOrder(3, 5, 4));
}

test "appendPdfPageRects: un risultato PDFium multi-rettangolo conta come uno solo" {
    const gpa = testing.allocator;
    var matches: std.ArrayList(PdfMatch) = .empty;
    defer matches.deinit(gpa);
    var rects: std.ArrayList(PdfRect) = .empty;
    defer rects.deinit(gpa);

    const raw = [_]decoder_mod.PdfSearchRect{
        // Match 0 spezzato su 2 righe (stesso match_id = 0)
        .{ .x0 = 0.7, .y0 = 0.1, .x1 = 0.9, .y1 = 0.14, .match_id = 0 },
        .{ .x0 = 0.1, .y0 = 0.15, .x1 = 0.3, .y1 = 0.19, .match_id = 0 },
        // Match 1 singolo (match_id = 1)
        .{ .x0 = 0.2, .y0 = 0.4, .x1 = 0.5, .y1 = 0.44, .match_id = 1 },
    };
    const capped = try appendPdfPageRects(gpa, &matches, &rects, 7, &raw, 100);
    try testing.expect(!capped);
    try testing.expectEqual(@as(usize, 2), matches.items.len);
    try testing.expectEqual(@as(usize, 3), rects.items.len);
    try testing.expectEqual(@as(u32, 7), matches.items[0].page);
    try testing.expectEqual(@as(u32, 0), matches.items[0].rect_start);
    try testing.expectEqual(@as(u32, 2), matches.items[0].rect_len);
    try testing.expectEqual(@as(u32, 2), matches.items[1].rect_start);
    try testing.expectEqual(@as(u32, 1), matches.items[1].rect_len);

    // L'unione schermo del match 0 copre entrambi i rettangoli.
    const u = pdfMatchScreenRect(matches.items[0], rects.items, 1000, 1000, 1000, 1000, 0, 1.0, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f32, 100), u.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 900), u.x1, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 100), u.y0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 190), u.y1, 0.5);
}

test "pdfRectToScreen: rotazioni 0/90/180/270, zoom e pan" {
    // Pagina 400x800 in finestra 800x800: fit = 400x800, fit_x = 200, fit_y = 0.
    const m: PdfRect = .{ .x0 = 0.1, .y0 = 0.2, .x1 = 0.3, .y1 = 0.25 };
    const r0 = pdfRectToScreen(m, 800, 800, 400, 800, 0, 1.0, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f32, 240), r0.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 320), r0.x1, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 160), r0.y0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 200), r0.y1, 0.5);

    // Rotazione 90° oraria: dims ruotate = 800x400, fit = 800x400, fit_x = 0, fit_y = 200.
    // x' = [1 - 0.25, 1 - 0.2] = [0.75, 0.80] -> [600, 640]; y' = [0.1, 0.3] -> [240, 320].
    const r1 = pdfRectToScreen(m, 800, 800, 400, 800, 1, 1.0, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f32, 600), r1.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 640), r1.x1, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 240), r1.y0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 320), r1.y1, 0.5);

    // Rotazione 180°: fit = 400x800, fit_x = 200, fit_y = 0.
    // x' = [0.7, 0.9] -> [480, 560]; y' = [0.75, 0.80] -> [600, 640].
    const r2 = pdfRectToScreen(m, 800, 800, 400, 800, 2, 1.0, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f32, 480), r2.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 560), r2.x1, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 600), r2.y0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 640), r2.y1, 0.5);

    // Rotazione 270° oraria: dims ruotate = 800x400, fit_x = 0, fit_y = 200.
    // x' = [0.2, 0.25] -> [160, 200]; y' = [0.7, 0.9] -> [480, 560].
    const r3 = pdfRectToScreen(m, 800, 800, 400, 800, 3, 1.0, 0, 0).?;
    try testing.expectApproxEqAbs(@as(f32, 160), r3.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 200), r3.x1, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 480), r3.y0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 560), r3.y1, 0.5);

    // Zoom 2x + pan (50, -30) su rot=0: fit = 800x1600, fit_x = 50, fit_y = -430.
    const rz = pdfRectToScreen(m, 800, 800, 400, 800, 0, 2.0, 50, -30).?;
    try testing.expectApproxEqAbs(@as(f32, 50 + 80), rz.x0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, -430 + 320), rz.y0, 0.5);
}
