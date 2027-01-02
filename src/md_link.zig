//! Logica pura per i link cliccabili nei documenti Markdown (#76):
//! - classificazione sicura delle destinazioni (`http`/`https`/`mailto` verso il
//!   browser, rifiuto esplicito di tutti gli altri schemi e percorsi UNC `\\…`
//!   affinché `openBrowser` / `ShellExecute` non riceva mai altro);
//! - decodifica percent-encoding (`%20`, `%C3%A0`, `%23`…);
//! - generazione degli slug GitHub per i titoli (`#sezione`, con accenti
//!   conservati, punteggiatura rimossa e suffissi `-1`, `-2` sui doppioni);
//! - risoluzione dei percorsi locali relativi alla cartella del `.md` (gestendo
//!   `../`, spazi, accenti, `#` nel nome file, ancore `altro.md#sezione`,
//!   frammenti `fragment.zig`, cartelle e file mancanti);
//! - sanitizzazione dell'indirizzo per l'anteprima in basso a sinistra.
//!
//! Nessuna dipendenza dalla GUI: modulo testabile direttamente in `zig build test`.

const std = @import("std");
const i18n = @import("i18n.zig");
const doc_search = @import("doc_search.zig");
const fragment = @import("fragment.zig");
const unicode_path = @import("unicode_path.zig");
const utf8_lossy = @import("utf8_lossy.zig");

/// Classificazione sintattica di una destinazione di link Markdown.
pub const Destination = union(enum) {
    /// Solo `http://…`, `https://…` o `mailto:…` (schema confrontato senza
    /// badare alle maiuscole, nessun carattere di controllo). È l'UNICA variante
    /// autorizzata a raggiungere `crash_report.openBrowser`.
    external: []const u8,
    /// Ancora interna al documento corrente (`#sezione`, senza il `#` iniziale).
    anchor: []const u8,
    /// Percorso locale (relativo alla cartella del `.md` o assoluto locale;
    /// può ancora contenere `%XX` e/o `#sezione`).
    local: []const u8,
    /// Schema o formato rifiutato (`file:`, `javascript:`, `data:`, `smb:`,
    /// `\\server`, `//host`, `C:\…`, app personalizzate, caratteri di controllo,
    /// indirizzo vuoto).
    blocked: BlockReason,
};

pub const BlockReason = enum {
    empty,
    control_chars,
    network_path,
    disallowed_scheme,
    invalid_external,

    pub fn message(self: BlockReason) []const u8 {
        return switch (self) {
            .empty => i18n.tr().link_empty,
            .control_chars => i18n.tr().link_bad_address,
            .network_path => i18n.tr().link_network_path,
            .disallowed_scheme => i18n.tr().link_bad_scheme,
            .invalid_external => i18n.tr().link_bad_web,
        };
    }
};

/// True se `s` contiene caratteri di controllo ASCII (`< 0x20` o `0x7F`).
fn hasControlChars(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) return true;
    }
    return false;
}

/// True se `s` contiene spazi, controlli ASCII o virgolette doppie (`"`):
/// su Windows `ShellExecute` può interpretare `"` nel comando, quindi gli
/// indirizzi web con virgolette doppie non sono ammessi grezzi.
fn hasUnsafeExternalChars(s: []const u8) bool {
    for (s) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '"') return true;
    }
    return false;
}

/// Se `s` inizia con uno schema RFC 3986 (`ALPHA *(ALPHA / DIGIT / "+" / "-" / ".") ":"`)
/// PRIMA di qualsiasi `/`, `\`, `?` o `#`, restituisce l'indice del `:`.
/// Cattura anche i percorsi di unità Windows come `C:\foo` (`C:`), che non
/// devono mai finire a `openBrowser` né essere aperti come schemi.
fn schemeColonIndex(s: []const u8) ?usize {
    if (s.len < 2 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s[1..], 1..) |ch, i| {
        if (ch == ':') return i;
        if (ch == '/' or ch == '\\' or ch == '?' or ch == '#') return null;
        const ok = std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.';
        if (!ok) return null;
    }
    return null;
}

/// Classifica `raw_url` secondo le regole di sicurezza del visualizzatore.
/// La slice restituita punta dentro `raw_url` (trimmato degli spazi esterni).
pub fn classify(raw_url: []const u8) Destination {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    if (trimmed.len == 0) return .{ .blocked = .empty };
    if (hasControlChars(trimmed)) return .{ .blocked = .control_chars };

    // Percorsi UNC (`\\server\share`) o protocol-relative (`//host/path`):
    // rifiutati esplicitamente (mai a `openBrowser`, mai aperti come locali).
    if (trimmed.len >= 2 and ((trimmed[0] == '\\' and trimmed[1] == '\\') or (trimmed[0] == '/' and trimmed[1] == '/'))) {
        return .{ .blocked = .network_path };
    }

    // Controllo dello schema (prima di `/` o `\`): passano SOLO http, https, mailto.
    if (schemeColonIndex(trimmed)) |colon| {
        const scheme = trimmed[0..colon];
        const rest = trimmed[colon + 1 ..];
        if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
            if (!std.mem.startsWith(u8, rest, "//")) return .{ .blocked = .invalid_external };
            const after = rest[2..];
            if (after.len == 0 or after[0] == '/' or hasUnsafeExternalChars(trimmed)) {
                return .{ .blocked = .invalid_external };
            }
            return .{ .external = trimmed };
        }
        if (std.ascii.eqlIgnoreCase(scheme, "mailto")) {
            if (rest.len == 0 or hasUnsafeExternalChars(trimmed)) return .{ .blocked = .invalid_external };
            return .{ .external = trimmed };
        }
        return .{ .blocked = .disallowed_scheme };
    }

    if (trimmed[0] == '#') {
        return .{ .anchor = trimmed[1..] };
    }

    return .{ .local = trimmed };
}

/// Vero se `url` è un indirizzo esterno esplicitamente ammesso (`http`, `https`,
/// `mailto`). Guardia ulteriore da chiamare prima di `crash_report.openBrowser`.
pub fn isAllowedExternal(url: []const u8) bool {
    return switch (classify(url)) {
        .external => true,
        else => false,
    };
}

// ── Percent-decoding e normalizzazione percorsi ──────────────────────────────

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Decodifica le sequenze `%XX` (es. `%20` → spazio, `%C3%A0` → `à`, `%23` → `#`).
/// Le sequenze `%` non seguite da due cifre esadecimali restano invariate; un
/// eventuale byte NUL (`%00`) viene scartato per sicurezza sui percorsi C/OS.
pub fn percentDecodeAlloc(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (hexVal(s[i + 1])) |hi| {
                if (hexVal(s[i + 2])) |lo| {
                    const byte: u8 = (hi << 4) | lo;
                    if (byte != 0) try out.append(gpa, byte);
                    i += 3;
                    continue;
                }
            }
        }
        try out.append(gpa, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Normalizza e congiunge `base_dir` con `rel` (risolvendo `.` e `..` senza
/// toccare il filesystem). Se `rel` inizia con `/` (percorso assoluto locale),
/// ignora `base_dir`. Conserva il prefisso UNC `\\server\share` (e la lettera di
/// unità Windows `C:\`) quando `base_dir` è già un percorso di rete/unità aperto
/// dall'utente, impedendo a `..` di risalire oltre la radice.
pub fn resolveRelativePathAlloc(gpa: std.mem.Allocator, base_dir: []const u8, rel: []const u8) ![]u8 {
    const rel_abs = rel.len > 0 and rel[0] == '/';
    const base_unc = !rel_abs and base_dir.len >= 2 and base_dir[0] == '\\' and base_dir[1] == '\\';
    const base_drive = !rel_abs and !base_unc and base_dir.len >= 2 and std.ascii.isAlphabetic(base_dir[0]) and base_dir[1] == ':';
    const base_posix_abs = !rel_abs and !base_unc and !base_drive and base_dir.len > 0 and base_dir[0] == '/';
    const abs = rel_abs or base_unc or base_drive or base_posix_abs;

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(gpa);

    const pushSegs = struct {
        fn run(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), p: []const u8, is_absolute: bool, min_depth: usize) !void {
            var it = std.mem.tokenizeAny(u8, p, "/\\");
            while (it.next()) |seg| {
                if (std.mem.eql(u8, seg, ".")) continue;
                if (std.mem.eql(u8, seg, "..")) {
                    if (list.items.len > min_depth and !std.mem.eql(u8, list.items[list.items.len - 1], "..")) {
                        _ = list.pop();
                    } else if (!is_absolute) {
                        try list.append(alloc, "..");
                    }
                    continue;
                }
                try list.append(alloc, seg);
            }
        }
    }.run;

    var min_depth: usize = 0;
    if (base_unc) {
        // Conserva `\\server\share` come radice non risalibile con `..`.
        try pushSegs(gpa, &parts, base_dir[2..], true, 0);
        min_depth = @min(parts.items.len, 2);
    } else if (base_drive) {
        try parts.append(gpa, base_dir[0..2]);
        min_depth = 1;
        if (base_dir.len > 2) try pushSegs(gpa, &parts, base_dir[2..], true, min_depth);
    } else if (!rel_abs and base_dir.len > 0 and !std.mem.eql(u8, base_dir, ".")) {
        try pushSegs(gpa, &parts, base_dir, abs, 0);
    }
    try pushSegs(gpa, &parts, rel, abs, min_depth);

    const sep: u8 = if (base_unc or base_drive) '\\' else '/';
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (base_unc) {
        try out.appendSlice(gpa, "\\\\");
    } else if (rel_abs or base_posix_abs) {
        try out.append(gpa, '/');
    }
    for (parts.items, 0..) |seg, i| {
        if (i > 0) try out.append(gpa, sep);
        try out.appendSlice(gpa, seg);
    }
    if (base_drive and parts.items.len == 1) try out.append(gpa, '\\');
    if (out.items.len == 0) try out.append(gpa, '.');
    return out.toOwnedSlice(gpa);
}

/// Vero se `path` ha un'estensione Markdown (dove `#sezione` è un'ancora ai
/// titoli e non un frammento di `fragment.zig`).
pub fn isMarkdownExt(path: []const u8) bool {
    const ext = fragment.extension(path);
    return std.ascii.eqlIgnoreCase(ext, "md") or
        std.ascii.eqlIgnoreCase(ext, "markdown") or
        std.ascii.eqlIgnoreCase(ext, "mdown") or
        std.ascii.eqlIgnoreCase(ext, "mkd") or
        std.ascii.eqlIgnoreCase(ext, "mkdn");
}

// ── Risoluzione su disco di una destinazione locale ──────────────────────────

pub const LocalTarget = union(enum) {
    file: struct {
        path: []u8,
        /// Ancora `#sezione` (già decodificata) da raggiungere dopo l'apertura
        /// del file Markdown; null se assente. Mai inclusa in `path`.
        anchor: ?[]u8 = null,
    },
    dir: []u8,
    missing,

    pub fn deinit(self: *LocalTarget, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .file => |f| {
                gpa.free(f.path);
                if (f.anchor) |a| gpa.free(a);
            },
            .dir => |d| gpa.free(d),
            .missing => {},
        }
        self.* = .missing;
    }
};

const StatResult = struct {
    kind: std.Io.File.Kind,
    path: []u8,
};

fn statOrUnicode(io: std.Io, gpa: std.mem.Allocator, candidate: []const u8) !?StatResult {
    if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |st| {
        if (st.kind == .file or st.kind == .directory) {
            return .{ .kind = st.kind, .path = try gpa.dupe(u8, candidate) };
        }
        return null;
    } else |err| {
        if (err != error.FileNotFound) return null;
    }
    const eq = unicode_path.findEquivalent(io, gpa, candidate) catch return null;
    errdefer gpa.free(eq);
    const st = std.Io.Dir.cwd().statFile(io, eq, .{}) catch {
        gpa.free(eq);
        return null;
    };
    if (st.kind == .file or st.kind == .directory) {
        return .{ .kind = st.kind, .path = eq };
    }
    gpa.free(eq);
    return null;
}

/// Risolve `raw_local` (già classificato come `.local`) rispetto a `base_dir`
/// (cartella del Markdown aperto).
/// - Prima prova l'intero percorso percent-decodificato (così `nota%20%231.md`,
///   `nota #1.md` e `C#/main.md` funzionano senza tagliare sul `#` del nome);
/// - Supporta anche i frammenti nativi di `fragment.zig` (`doc.pdf#3`,
///   `conti.xlsx#sheet=2`, `arch.zip#voce`);
/// - Altrimenti prova a separare il `#` da destra verso sinistra (così anche
///   `nota #1.md#sezione` e `altro.md#sezione` funzionano e l'ancora non
///   finisce mai nel percorso passato a `nav.postLoad`).
pub fn resolveLocalTarget(io: std.Io, gpa: std.mem.Allocator, base_dir: []const u8, raw_local: []const u8) !LocalTarget {
    // 1) Percorso intero (con `%23` decodificato in `#`, nessuna separazione ancora).
    {
        const dec_full = try percentDecodeAlloc(gpa, raw_local);
        defer gpa.free(dec_full);
        const joined = try resolveRelativePathAlloc(gpa, base_dir, dec_full);
        defer gpa.free(joined);
        if (try statOrUnicode(io, gpa, joined)) |sr| {
            return switch (sr.kind) {
                .directory => .{ .dir = sr.path },
                else => .{ .file = .{ .path = sr.path, .anchor = null } },
            };
        }
        // Frammento Zuer su file esistente (`doc.pdf#3`, `conti.xlsx#sheet=2`, `a.zip#voce`).
        if (fragment.index(joined)) |hi| {
            const base = joined[0..hi];
            const frag = joined[hi + 1 ..];
            if (try statOrUnicode(io, gpa, base)) |sr| {
                if (sr.kind == .file) {
                    defer gpa.free(sr.path);
                    const full = if (frag.len > 0)
                        try std.fmt.allocPrint(gpa, "{s}#{s}", .{ sr.path, frag })
                    else
                        try gpa.dupe(u8, sr.path);
                    return .{ .file = .{ .path = full, .anchor = null } };
                }
                gpa.free(sr.path);
            }
        }
    }

    // 2) Separazione su `#` da destra verso sinistra: gestisce `altro.md#sezione`,
    //    `nota #1.md#sezione` e `C#/main.md#intro` senza perdere `#` nel nome.
    var search_end = raw_local.len;
    while (std.mem.lastIndexOfScalar(u8, raw_local[0..search_end], '#')) |hash_idx| {
        search_end = hash_idx;
        if (hash_idx == 0) break;
        const raw_base = raw_local[0..hash_idx];
        const raw_frag = raw_local[hash_idx + 1 ..];
        const dec_base = try percentDecodeAlloc(gpa, raw_base);
        defer gpa.free(dec_base);
        const joined_base = try resolveRelativePathAlloc(gpa, base_dir, dec_base);
        defer gpa.free(joined_base);
        if (try statOrUnicode(io, gpa, joined_base)) |sr| {
            if (sr.kind == .directory) return .{ .dir = sr.path };
            if (raw_frag.len == 0) return .{ .file = .{ .path = sr.path, .anchor = null } };
            const dec_frag = try percentDecodeAlloc(gpa, raw_frag);
            if (isMarkdownExt(sr.path)) {
                return .{ .file = .{ .path = sr.path, .anchor = dec_frag } };
            }
            // Se `fragment.zig` riconosce un frammento per questo formato (PDF/XLSX/archivio),
            // ricomponilo; altrimenti apri il file senza frammento.
            const probe = try std.fmt.allocPrint(gpa, "{s}#{s}", .{ sr.path, dec_frag });
            defer gpa.free(dec_frag);
            if (fragment.index(probe) != null) {
                gpa.free(sr.path);
                return .{ .file = .{ .path = probe, .anchor = null } };
            }
            gpa.free(probe);
            return .{ .file = .{ .path = sr.path, .anchor = null } };
        }
    }

    return .missing;
}

// ── Slug GitHub per i titoli (#sezione) ──────────────────────────────────────

/// Vero se `cp` è un carattere di punteggiatura/simbolo da rimuovere nello slug
/// GitHub (lettere, cifre, accenti, `_`, `-` e spazi restano; punteggiatura via).
fn isSlugKeep(cp: u21) bool {
    if (cp == '-' or cp == '_') return true;
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    // Conserva lettere/cifre Unicode (accenti latini, greco, cirillico, ecc.);
    // esclude punteggiatura/simboli tipografici comuni (`«»“”‘’—–…·°€×→←§©®™`).
    if (cp >= 0x00A0 and cp <= 0x00BF) return false;
    if (cp == 0x00D7 or cp == 0x00F7) return false; // × ÷
    if (cp >= 0x2000 and cp <= 0x2BFF) return false; // punteggiatura generale, frecce, simboli
    if (cp >= 0x3000 and cp <= 0x303F) return false; // punteggiatura CJK
    if (cp >= 0xFE00 and cp <= 0xFE6F) return false; // variation selectors / small forms
    if (cp >= 0xFF00 and cp <= 0xFF0F) return false;
    if (cp >= 0xFF1A and cp <= 0xFF20) return false;
    if (cp >= 0xFF3B and cp <= 0xFF40) return false;
    if (cp >= 0xFF5B and cp <= 0xFF65) return false;
    return true;
}

/// Genera lo slug GitHub di base a partire dal testo leggibile di un titolo:
/// - minuscole Unicode (ASCII, accenti latini, greco, cirillico);
/// - spazi → `-`;
/// - punteggiatura rimossa;
/// - accenti, lettere, cifre, `-` e `_` conservati.
pub fn headingSlugAlloc(gpa: std.mem.Allocator, plain_text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = utf8_lossy.iterate(plain_text);
    while (it.next()) |cp| {
        if (cp == ' ' or cp == '\t') {
            try out.append(gpa, '-');
            continue;
        }
        const low = doc_search.toLower(cp);
        if (!isSlugKeep(low)) continue;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(low, &enc) catch continue;
        try out.appendSlice(gpa, enc[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// Deduplica `base_slug` secondo le regole di GitHub: prima occorrenza invariata,
/// doppioni con `-1`, `-2`, … (evitando collisioni con slug già emessi).
/// `used` conserva le slice possedute dall'arena/allocatore `gpa`.
pub fn uniqueSlugAlloc(gpa: std.mem.Allocator, base_slug: []const u8, used: *std.StringHashMapUnmanaged(void)) ![]u8 {
    if (!used.contains(base_slug)) {
        const owned = try gpa.dupe(u8, base_slug);
        try used.put(gpa, owned, {});
        return owned;
    }
    var n: usize = 1;
    while (true) : (n += 1) {
        const cand = try std.fmt.allocPrint(gpa, "{s}-{d}", .{ base_slug, n });
        if (!used.contains(cand)) {
            try used.put(gpa, cand, {});
            return cand;
        }
        gpa.free(cand);
    }
}

/// Normalizza un'ancora di destinazione (`#Sezione%20Due` → `sezione-due` o
/// `citt%C3%A0` → `città`) per confrontarla con gli slug dei titoli.
pub fn normalizeAnchorAlloc(gpa: std.mem.Allocator, raw_fragment: []const u8) ![]u8 {
    const dec = try percentDecodeAlloc(gpa, raw_fragment);
    defer gpa.free(dec);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = utf8_lossy.iterate(dec);
    while (it.next()) |cp| {
        if (cp == ' ') {
            try out.append(gpa, '-');
            continue;
        }
        const low = doc_search.toLower(cp);
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(low, &enc) catch continue;
        try out.appendSlice(gpa, enc[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

// ── Sanitizzazione per la visualizzazione nell'anteprima ─────────────────────

/// Copia `raw` in `buf` garantendo UTF-8 valido e rimuovendo tutti i caratteri
/// di controllo (ASCII `< 0x20`, `0x7F`, C1 `U+0080..U+009F` e controlli bidi
/// `U+202A..U+202E`, `U+2066..U+2069`). Gli spazi di controllo (`\t`, `\r`, `\n`)
/// diventano uno spazio singolo; i byte UTF-8 invalidi sono sostituiti con `?`.
pub fn sanitizeDisplayUrl(buf: []u8, raw: []const u8) []const u8 {
    var w: usize = 0;
    var it = utf8_lossy.iterate(raw);
    while (it.next()) |cp| {
        if (cp == '\t' or cp == '\r' or cp == '\n') {
            if (w < buf.len) {
                buf[w] = ' ';
                w += 1;
            }
            continue;
        }
        if (cp < 0x20 or cp == 0x7f) continue;
        if (cp >= 0x0080 and cp <= 0x009f) continue;
        if ((cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069)) continue;
        const out_cp: u21 = if (cp == 0xFFFD) '?' else cp;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(out_cp, &enc) catch continue;
        if (w + n > buf.len) break;
        @memcpy(buf[w..][0..n], enc[0..n]);
        w += n;
    }
    return buf[0..w];
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "classify: schemi ammessi (case-insensitive) e rifiutati" {
    // Ammessi: http, https, mailto (qualsiasi maiuscola/minuscola).
    try testing.expectEqualStrings("https://example.org/a", classify("https://example.org/a").external);
    try testing.expectEqualStrings("HTTP://EXAMPLE.ORG/X", classify("  HTTP://EXAMPLE.ORG/X  ").external);
    try testing.expectEqualStrings("HtTpS://zuer.dev/doc#top", classify("HtTpS://zuer.dev/doc#top").external);
    try testing.expectEqualStrings("MAILTO:info@example.org", classify("MAILTO:info@example.org").external);
    try testing.expect(isAllowedExternal("HTTPS://a.b"));

    // Rifiutati: schemi pericolosi/esterni, UNC, protocol-relative, drive Windows, controlli.
    const blocked_cases = [_][]const u8{
        "",
        "   ",
        "file:///etc/passwd",
        "FILE:///C:/Windows/calc.exe",
        "javascript:alert(1)",
        "JavaScript:void(0)",
        "data:text/html,<h1>x</h1>",
        "smb://server/share",
        "ftp://host/file",
        "myapp://open?x=1",
        "\\\\server\\share\\a.exe",
        "//evil.example/payload",
        "C:\\Windows\\System32\\calc.exe",
        "C:/Windows/calc.exe",
        "http://",
        "https:///solo-slash",
        "mailto:",
        "https://a.b/x\ny",
        "https://a.b/x y",
        "https://a.b/?q=\"calc.exe\"",
        "mailto:\"a\"@b.it",
        "locale\x07.md",
    };
    for (blocked_cases) |u| {
        try testing.expect(classify(u) == .blocked);
        try testing.expect(!isAllowedExternal(u));
    }

    // Ancore e percorsi locali.
    try testing.expectEqualStrings("intro", classify("#intro").anchor);
    try testing.expectEqualStrings("guida.md", classify("guida.md").local);
    try testing.expectEqualStrings("../altro.md#sez", classify("../altro.md#sez").local);
    try testing.expectEqualStrings("dir/file:con:duepunti.md", classify("dir/file:con:duepunti.md").local);
    try testing.expectEqualStrings("./a:b.md", classify("./a:b.md").local);
}

test "percentDecode e resolveRelativePath" {
    const gpa = testing.allocator;
    const d1 = try percentDecodeAlloc(gpa, "la%20citt%C3%A0%20%231.md");
    defer gpa.free(d1);
    try testing.expectEqualStrings("la città #1.md", d1);

    const d2 = try percentDecodeAlloc(gpa, "100%25%ZZok%00x");
    defer gpa.free(d2);
    try testing.expectEqualStrings("100%%ZZokx", d2);

    const p1 = try resolveRelativePathAlloc(gpa, "/a/b/c", "../d/./e.md");
    defer gpa.free(p1);
    try testing.expectEqualStrings("/a/b/d/e.md", p1);

    const p2 = try resolveRelativePathAlloc(gpa, "docs/sub", "../intro.md");
    defer gpa.free(p2);
    try testing.expectEqualStrings("docs/intro.md", p2);

    const p3 = try resolveRelativePathAlloc(gpa, "docs", "../../fuori.md");
    defer gpa.free(p3);
    try testing.expectEqualStrings("../fuori.md", p3);

    // Base UNC Windows: conserva `\\server\share` e non risale oltre la radice.
    const unc1 = try resolveRelativePathAlloc(gpa, "\\\\server\\cartella\\docs", "guida.md");
    defer gpa.free(unc1);
    try testing.expectEqualStrings("\\\\server\\cartella\\docs\\guida.md", unc1);

    const unc2 = try resolveRelativePathAlloc(gpa, "\\\\server\\cartella\\docs", "../img/a.png");
    defer gpa.free(unc2);
    try testing.expectEqualStrings("\\\\server\\cartella\\img\\a.png", unc2);

    const unc3 = try resolveRelativePathAlloc(gpa, "\\\\server\\cartella\\docs", "../../../../radice.md");
    defer gpa.free(unc3);
    try testing.expectEqualStrings("\\\\server\\cartella\\radice.md", unc3);

    // Base con unità Windows `C:\...`: conserva la lettera di unità.
    const win1 = try resolveRelativePathAlloc(gpa, "C:\\Users\\docs\\sub", "../intro.md");
    defer gpa.free(win1);
    try testing.expectEqualStrings("C:\\Users\\docs\\intro.md", win1);
}

test "headingSlugAlloc: regole GitHub, accenti, punteggiatura, doppioni" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Introduzione", "introduzione" },
        .{ "Titolo con spazi", "titolo-con-spazi" },
        .{ "Città e caffè! (v2.0)", "città-e-caffè-v20" },
        .{ "A & B", "a--b" },
        .{ "snake_case e trattini-ok", "snake_case-e-trattini-ok" },
        .{ "Ελληνικά & Кириллица", "ελληνικά--кириллица" },
    };
    for (cases) |c| {
        const s = try headingSlugAlloc(gpa, c[0]);
        defer gpa.free(s);
        try testing.expectEqualStrings(c[1], s);
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var used: std.StringHashMapUnmanaged(void) = .empty;
    try testing.expectEqualStrings("note", try uniqueSlugAlloc(a, "note", &used));
    try testing.expectEqualStrings("note-1", try uniqueSlugAlloc(a, "note", &used));
    try testing.expectEqualStrings("note-2", try uniqueSlugAlloc(a, "note", &used));

    // Collisione con un titolo esplicito "foo 1" prima del doppione "foo".
    try testing.expectEqualStrings("foo", try uniqueSlugAlloc(a, "foo", &used));
    try testing.expectEqualStrings("foo-1", try uniqueSlugAlloc(a, "foo-1", &used));
    try testing.expectEqualStrings("foo-2", try uniqueSlugAlloc(a, "foo", &used));

    const norm = try normalizeAnchorAlloc(gpa, "Citt%C3%A0%20Uno");
    defer gpa.free(norm);
    try testing.expectEqualStrings("città-uno", norm);
}

test "resolveLocalTarget: spazi, accenti, ../, # nel nome, ancore, cartelle, mancanti" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sub/C#");
    try tmp.dir.writeFile(io, .{ .sub_path = "radice.md", .data = "# Radice\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nota #1.md", .data = "# Uno\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/città bella.md", .data = "# Citta\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/C#/main.md", .data = "# CSharp\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/doc.pdf", .data = "%PDF-1.4\n" });

    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &base_buf);
    const root_path = base_buf[0..root_len];
    const sub_dir = try std.fs.path.join(gpa, &.{ root_path, "sub" });
    defer gpa.free(sub_dir);

    // File con # nel nome (via %23) e senza ancora.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "nota%20%231.md");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/sub/nota #1.md"));
        try testing.expect(r.file.anchor == null);
    }
    // File con # nel nome (letterale) + ancora #sezione: l'ancora non finisce nel percorso.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "nota #1.md#sezione-uno");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/sub/nota #1.md"));
        try testing.expectEqualStrings("sezione-uno", r.file.anchor.?);
    }
    // Cartella C# nel percorso + ancora.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "C#/main.md#intro");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/sub/C#/main.md"));
        try testing.expectEqualStrings("intro", r.file.anchor.?);
    }
    // Spazi e accenti percent-codificati.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "citt%C3%A0%20bella.md");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/sub/città bella.md"));
    }
    // Risalita con ../ + ancora.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "../radice.md#radice");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/radice.md"));
        try testing.expectEqualStrings("radice", r.file.anchor.?);
    }
    // Cartella -> esploratore interno.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "C#/");
        defer r.deinit(gpa);
        try testing.expect(r == .dir);
        try testing.expect(std.mem.endsWith(u8, r.dir, "/sub/C#"));
    }
    // PDF con frammento pagina: resta nel percorso per fragment.zig.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "doc.pdf#3");
        defer r.deinit(gpa);
        try testing.expect(r == .file);
        try testing.expect(std.mem.endsWith(u8, r.file.path, "/sub/doc.pdf#3"));
        try testing.expect(r.file.anchor == null);
    }
    // File mancante.
    {
        var r = try resolveLocalTarget(io, gpa, sub_dir, "non-esiste.md#x");
        defer r.deinit(gpa);
        try testing.expect(r == .missing);
    }
}

test "sanitizeDisplayUrl: toglie controlli, gestisce UTF-8 invalido e indirizzi lunghissimi" {
    var buf: [128]u8 = undefined;
    const s = sanitizeDisplayUrl(&buf, "https://example.org/\x00a\tb\nc\x1f\x7fd\u{202E}e\xff");
    try testing.expectEqualStrings("https://example.org/a b cde?", s);

    // Indirizzo lunghissimo (> 2000 byte): classificato come esterno e troncato
    // al buffer di anteprima senza mai spezzare una sequenza UTF-8.
    const gpa = testing.allocator;
    var long_url: std.ArrayList(u8) = .empty;
    defer long_url.deinit(gpa);
    try long_url.appendSlice(gpa, "https://example.org/");
    for (0..800) |_| try long_url.appendSlice(gpa, "città/");
    try testing.expect(classify(long_url.items) == .external);
    var small_buf: [64]u8 = undefined;
    const disp = sanitizeDisplayUrl(&small_buf, long_url.items);
    try testing.expect(disp.len <= small_buf.len and disp.len > 50);
    try testing.expect(std.unicode.utf8ValidateSlice(disp));
}
