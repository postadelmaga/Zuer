//! Plugin Office: documenti OOXML/OpenDocument. Sono archivi ZIP con l'XML
//! del contenuto dentro: si legge la central directory e si decomprime
//! l'entry giusta con la flate della std. Nessuna dipendenza esterna.
//!
//! - docx, pptx, odt, odp → estrazione testo (XML spogliato dai tag)
//! - xlsx, xlsm, ods → foglio attivo come tabella CSV
//! - solo macOS: doc (Word 97-2003), rtf, webarchive, wordml → testo via
//!   `/usr/bin/textutil` di sistema (il convertitore di TextEdit)
//!
//! Fogli xlsx PIGRI: si decodifica per intero SOLO il foglio attivo; degli altri
//! si tiene il nome (serve alla barra delle linguette) e i dati restano vuoti.
//! Il foglio attivo arriva nel frammento del percorso — `cartella.xlsx#sheet=N`,
//! N 1-based come il `#page=N` dei PDF — che l'host lascia passare fino al
//! plugin (vedi `decoder.decodeImpl`) e rilegge lui stesso per impostare
//! `WorkbookData.active`. Cliccare una linguetta senza dati riapre il documento
//! con il frammento del foglio scelto, esattamente come il cambio pagina PDF.
//! Chi consuma il documento intero e non ha linguette da cliccare (`zuer --json`)
//! può ripristinare la decodifica di tutti i fogli con `ZUER_XLSX_ALL_SHEETS=1`.

const std = @import("std");
const decoder = @import("decoder");
const Decoded = decoder.Decoded;
const builtin = @import("builtin");

/// Formati che su macOS converte `textutil` (vedi `decodeTextutil`).
const textutil_exts = [_][]const u8{ ".doc", ".dot", ".rtf", ".webarchive", ".wordml" };

/// Testo di un documento convertito da `textutil` (macOS). Il percorso è
/// l'ultimo argomento: un nome che inizia per `-` passa come `./-nome`.
fn decodeTextutil(path: []const u8, allocator: std.mem.Allocator) Decoded {
    const arg = if (std.mem.startsWith(u8, path, "-"))
        std.mem.concat(allocator, u8, &.{ "./", path }) catch return errMsg(allocator, .{ .it = "Memoria esaurita", .en = "Out of memory" }, .{})
    else
        path;
    defer if (arg.ptr != path.ptr) allocator.free(arg);
    var run = decoder.runCapture(allocator, &.{ "/usr/bin/textutil", "-convert", "txt", "-encoding", "UTF-8", "-stdout", arg }) catch |err|
        return errMsg(allocator, .{
            .it = "Conversione con textutil fallita: {s}",
            .en = "Conversion with textutil failed: {s}",
        }, .{@errorName(err)});
    if (run.exit_code != 0 or std.mem.trim(u8, run.stdout, " \t\r\n").len == 0) {
        run.deinit(allocator);
        return errMsg(allocator, .{
            .it = "Documento non convertibile da textutil (danneggiato, cifrato o formato non riconosciuto)",
            .en = "textutil cannot convert this document (damaged, encrypted or in an unrecognized format)",
        }, .{});
    }
    return .{ .text = run.stdout };
}

/// Foglio richiesto dal frammento `#sheet=N` del percorso (N 1-based), via `DocTarget`.
pub fn sheetFromPath(path: []const u8) ?usize {
    return decoder.DocTarget.parse(path).sheetNumber();
}

/// `filename` è il nome del file SENZA frammento (vedi `zuer_decode`);
/// `want_sheet` è il foglio 1-based da decodificare per intero (null = il primo).
pub fn decode(bytes: []const u8, filename: []const u8, want_sheet: ?usize, allocator: std.mem.Allocator) Decoded {
    defer allocator.free(bytes);
    budget = .{};

    // Contenitore OLE/CFB invece di ZIP: un docx/xlsx/pptx cifrato con password
    // (Office lo incapsula così) o un vecchio formato binario rinominato.
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")) {
        return errMsg(allocator, .{
            .it = "Documento Office protetto da password o in formato binario (DOC/XLS/PPT): non supportato",
            .en = "Office document protected by a password or in a binary format (DOC/XLS/PPT): not supported",
        }, .{});
    }

    // Central directory parsata una volta sola: tutte le letture di entry
    // successive sono lookup in memoria sulla stessa lista.
    const entries = parseCentralDirectory(bytes, allocator) catch |err| {
        return errMsg(allocator, .{ .it = "Archivio ZIP non valido: {s}", .en = "Invalid ZIP archive: {s}" }, .{@errorName(err)});
    };
    defer allocator.free(entries);

    if (hasExtension(filename, ".xlsx") or hasExtension(filename, ".xlsm")) {
        return decodeXlsx(bytes, entries, want_sheet, allocator);
    }
    if (hasExtension(filename, ".ods")) {
        return decodeOds(bytes, entries, allocator);
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

    var trunc_reason: []const u8 = &.{};
    errdefer if (trunc_reason.len > 0) allocator.free(trunc_reason);
    const result = extract(bytes, entries, filename, allocator, w, &trunc_reason);
    if (result) {
        const text = out.toOwnedSlice() catch {
            if (trunc_reason.len > 0) allocator.free(trunc_reason);
            const msg = allocator.dupe(u8, decoder.tr(.{
                .it = "Memoria esaurita durante l'estrazione.",
                .en = "Out of memory during extraction.",
            })) catch "";
            return .{ .err = msg };
        };
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            allocator.free(text);
            if (trunc_reason.len > 0) allocator.free(trunc_reason);
            const msg = allocator.dupe(u8, decoder.tr(.{
                .it = "Il documento non contiene testo estraibile.",
                .en = "The document contains no extractable text.",
            })) catch "";
            return .{ .err = msg };
        }
        if (trunc_reason.len > 0) {
            return .{ .text_partial = .{ .content = text, .truncated = trunc_reason } };
        }
        return .{ .text = text };
    } else |err| {
        if (trunc_reason.len > 0) allocator.free(trunc_reason);
        const msg = decoder.allocTr(allocator, .{
            .it = "Impossibile estrarre il documento: {s}",
            .en = "Cannot extract the document: {s}",
        }, .{@errorName(err)}) catch "";
        return .{ .err = msg };
    }
}

fn extract(bytes: []const u8, entries: []const ZipEntry, filename: []const u8, allocator: std.mem.Allocator, w: *std.Io.Writer, trunc_out: *[]const u8) !void {
    if (hasExtension(filename, ".docx")) {
        const xml = try readZipEntry(bytes, entries, "word/document.xml", allocator);
        defer allocator.free(xml);
        try xmlToText(xml, w);
    } else if (hasExtension(filename, ".pptx")) {
        // Le slide sono entry numerate: ci si ferma alla prima mancante.
        //
        // Niente decodifica pigra qui, a differenza degli xlsx: una presentazione
        // diventa UN testo scorrevole (`Decoded.text`), non un modello a fogli con
        // le linguette, quindi non esiste una "slide attiva" da cui ripartire — la
        // vista mostra tutto insieme e servono tutte le slide in una volta. Il
        // costo si limita allora con un tetto esplicito: oltre `max_pptx_slides`
        // l'estrazione si ferma e lo dichiara in coda al testo, invece di
        // inflazionare centinaia di XML che nessuno scorrerà.
        var slide: usize = 1;
        while (slide <= max_pptx_slides) : (slide += 1) {
            var name_buf: [48]u8 = undefined;
            const entry_name = try std.fmt.bufPrint(&name_buf, "ppt/slides/slide{d}.xml", .{slide});
            const xml = readZipEntry(bytes, entries, entry_name, allocator) catch break;
            defer allocator.free(xml);
            try w.print("— Slide {d} —\n", .{slide});
            try xmlToText(xml, w);
            try w.writeAll("\n");
        }
        if (slide == 1) return error.NoSlidesFound;
        if (slide > max_pptx_slides) {
            var name_buf: [48]u8 = undefined;
            const next_name = try std.fmt.bufPrint(&name_buf, "ppt/slides/slide{d}.xml", .{max_pptx_slides + 1});
            if (findEntry(entries, next_name) != null) {
                try decoder.printTr(w, .{
                    .it = "— (oltre la slide {d}: contenuto non estratto) —\n",
                    .en = "— (past slide {d}: content not extracted) —\n",
                }, .{max_pptx_slides});
                trunc_out.* = try decoder.allocTr(allocator, .{
                    .it = "presentazione troncata a {d} slide",
                    .en = "presentation truncated at {d} slides",
                }, .{max_pptx_slides});
            }
        }
    } else {
        // odt / odp
        const xml = try readZipEntry(bytes, entries, "content.xml", allocator);
        defer allocator.free(xml);
        try xmlToText(xml, w);
    }
}

fn hasExtension(filename: []const u8, comptime ext: []const u8) bool {
    if (filename.len < ext.len) return false;
    const tail = filename[filename.len - ext.len ..];
    for (tail, ext) |a, b| {
        if (std.ascii.toLower(a) != b) return false;
    }
    return true;
}

// --- ZIP -----------------------------------------------------------------

const eocd_sig = 0x06054b50;
const central_sig = 0x02014b50;
const local_sig = 0x04034b50;

/// Tetto sulle slide estratte da un pptx: oltre questa soglia il testo viene
/// troncato con una nota. Vedi il commento in `extract` per il perché non si
/// possa essere pigri come con i fogli xlsx.
const max_pptx_slides = 200;

fn readU16(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn readU32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

/// Entry della central directory: il nome punta dentro `bytes` (nessuna copia).
const ZipEntry = struct {
    name: []const u8,
    method: u16,
    comp_size: usize,
    uncomp_size: usize,
    local_off: usize,
};

/// Analizza la central directory UNA volta sola in una lista di entry. I fogli
/// xlsx (fino a 256) e le slide pptx (fino a 500) si leggono poi con lookup in
/// memoria: riscandire EOCD + intera CD per ogni entry era O(entry × CD) sul
/// percorso di apertura. Il chiamante libera lo slice con `allocator.free`.
fn parseCentralDirectory(bytes: []const u8, allocator: std.mem.Allocator) ![]ZipEntry {
    if (bytes.len < 22) return error.NotAZipFile;

    // End Of Central Directory: si cerca all'indietro (può seguirlo un commento)
    var eocd: ?usize = null;
    const scan_start = if (bytes.len > 22 + 65535) bytes.len - 22 - 65535 else 0;
    var pos = bytes.len - 22;
    while (true) {
        if (readU32(bytes, pos) == eocd_sig) {
            eocd = pos;
            break;
        }
        if (pos == scan_start) break;
        pos -= 1;
    }
    const eocd_off = eocd orelse return error.NotAZipFile;

    const total_entries = readU16(bytes, eocd_off + 10);
    var cd_off: usize = readU32(bytes, eocd_off + 16);

    var entries: std.ArrayList(ZipEntry) = .empty;
    errdefer entries.deinit(allocator);

    var i: usize = 0;
    while (i < total_entries) : (i += 1) {
        if (cd_off + 46 > bytes.len or readU32(bytes, cd_off) != central_sig) return error.CorruptZip;
        const name_len: usize = readU16(bytes, cd_off + 28);
        const extra_len: usize = readU16(bytes, cd_off + 30);
        const comment_len: usize = readU16(bytes, cd_off + 32);
        if (cd_off + 46 + name_len > bytes.len) return error.CorruptZip;
        try entries.append(allocator, .{
            .name = bytes[cd_off + 46 .. cd_off + 46 + name_len],
            .method = readU16(bytes, cd_off + 10),
            .comp_size = readU32(bytes, cd_off + 20),
            .uncomp_size = readU32(bytes, cd_off + 24),
            .local_off = readU32(bytes, cd_off + 42),
        });
        cd_off += 46 + name_len + extra_len + comment_len;
    }
    return entries.toOwnedSlice(allocator);
}

/// Cerca un'entry per nome nella central directory già parsata, SENZA
/// decomprimerla: basta a sapere che un foglio/una slide esiste.
fn findEntry(entries: []const ZipEntry, wanted: []const u8) ?*const ZipEntry {
    for (entries) |*e| {
        if (std.mem.eql(u8, e.name, wanted)) return e;
    }
    return null;
}

/// Estrae e decomprime l'entry `wanted` cercandola nella lista già parsata.
/// Supporta i metodi stored (0) e deflate (8).
fn readZipEntry(bytes: []const u8, entries: []const ZipEntry, wanted: []const u8, allocator: std.mem.Allocator) ![]u8 {
    const e = findEntry(entries, wanted) orelse return error.EntryNotFound;
    if (e.local_off + 30 > bytes.len or readU32(bytes, e.local_off) != local_sig) return error.CorruptZip;
    const l_name_len: usize = readU16(bytes, e.local_off + 26);
    const l_extra_len: usize = readU16(bytes, e.local_off + 28);
    const data_off = e.local_off + 30 + l_name_len + l_extra_len;
    if (data_off + e.comp_size > bytes.len) return error.CorruptZip;
    const comp = bytes[data_off .. data_off + e.comp_size];

    return switch (e.method) {
        0 => blk: {
            try budget.takeInflated(comp.len);
            break :blk allocator.dupe(u8, comp);
        },
        8 => inflateRaw(comp, e.uncomp_size, allocator),
        else => error.UnsupportedCompression,
    };
}

/// Quanto un documento può ancora costare in memoria. I tetti per singola voce
/// (512 MiB) e per riga/colonna non bastano: 200 voci di central directory
/// possono puntare allo stesso stream da 512 MiB, e una stringa condivisa da
/// 1 MiB può essere copiata in ogni cella. Un budget per `decode`, scalato a ogni
/// decompressione e a ogni cella; esaurito, il documento si tronca lì (come già
/// fanno i tetti di righe, colonne e slide).
const Budget = struct {
    /// Byte decompressi dalle voci dello ZIP, in tutto.
    inflated: usize = 0,
    /// Celle create, e byte di testo copiati dentro le celle.
    cells: usize = 0,
    cell_bytes: usize = 0,
    /// Una richiesta è stata rifiutata: da qui il documento è troncato, e non si
    /// riprova a ogni riga (rifiutare una cella da 65 MiB alla volta, copiandola
    /// prima, teneva occupato il decode per ore).
    spent: bool = false,

    const max_inflated: usize = 512 * 1024 * 1024;
    /// 16 byte per cella vuota: 256 MiB. Un foglio vero da 100.000 righe per 50
    /// colonne (5 milioni di celle) ci sta.
    const max_cells: usize = 16 * 1024 * 1024;
    const max_cell_bytes: usize = 256 * 1024 * 1024;

    fn takeInflated(self: *Budget, n: usize) !void {
        if (n > max_inflated - self.inflated) return error.DocumentTooLarge;
        self.inflated += n;
    }

    /// false = budget finito: la cella non va creata e il foglio si ferma.
    fn takeCell(self: *Budget, text_len: usize) bool {
        if (!self.fits(text_len)) return false;
        self.cells += 1;
        self.cell_bytes += text_len;
        return true;
    }

    /// Come `takeCell` ma senza prendere nulla: da chiamare PRIMA di copiare un
    /// testo grande, così la copia rifiutata non si fa nemmeno.
    fn fits(self: *Budget, text_len: usize) bool {
        if (self.spent) return false;
        if (self.cells >= max_cells or text_len > max_cell_bytes - self.cell_bytes) {
            self.spent = true;
            return false;
        }
        return true;
    }

    fn cellsExhausted(self: *const Budget) bool {
        return self.spent;
    }
};

/// Uno per thread: più decode possono girare insieme (miniature, prefetch), ma
/// ognuno sta tutto sul suo thread. `decode` lo azzera all'ingresso.
threadlocal var budget: Budget = .{};

fn inflateRaw(comp: []const u8, uncomp_size: usize, allocator: std.mem.Allocator) ![]u8 {
    // Tetto di sicurezza contro dichiarazioni assurde nell'header ZIP
    if (uncomp_size > 512 * 1024 * 1024) return error.EntryTooLarge;
    try budget.takeInflated(uncomp_size);

    var in: std.Io.Reader = .fixed(comp);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&in, .raw, &window);

    const out = try allocator.alloc(u8, uncomp_size);
    errdefer allocator.free(out);
    try dec.reader.readSliceAll(out);
    return out;
}

// --- XML -------------------------------------------------------------------

/// Riduce l'XML al solo testo: i contenuti si accumulano, la chiusura di un
/// paragrafo (w:p per docx, a:p per pptx, text:p/text:h per ODF) va a capo.
fn xmlToText(xml: []const u8, w: *std.Io.Writer) !void {
    var i: usize = 0;
    while (i < xml.len) {
        const c = xml[i];
        if (c == '<') {
            const end = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            const tag = xml[i + 1 .. end];
            if (std.mem.eql(u8, tag, "/w:p") or
                std.mem.eql(u8, tag, "/a:p") or
                std.mem.eql(u8, tag, "/text:p") or
                std.mem.eql(u8, tag, "/text:h"))
            {
                try w.writeByte('\n');
            } else if (std.mem.eql(u8, tag, "w:br/") or std.mem.eql(u8, tag, "text:line-break/")) {
                try w.writeByte('\n');
            } else if (std.mem.eql(u8, tag, "w:tab/") or std.mem.eql(u8, tag, "text:tab/")) {
                try w.writeByte('\t');
            }
            i = end + 1;
        } else if (c == '&') {
            i += try appendEntity(w, xml[i..]);
        } else {
            try w.writeByte(c);
            i += 1;
        }
    }
}

// --- Fogli di calcolo -------------------------------------------------------

const max_sheet_rows = 100_000;
const max_sheet_cols = 1024;

const errMsg = decoder.pluginError;

const Span = struct { off: usize, len: usize };

/// Costruttore di fogli su un unico buffer contiguo (`CsvData.backing`): evita
/// una `malloc`/`free` per ogni singola cella (milioni sui fogli grandi) e riusa
/// gli stessi offset per celle vuote, stringhe condivise e ripetizioni ODS.
const RowsBuilder = struct {
    rows: std.ArrayList([]Span) = .empty,
    /// Parte con 1 byte sentinella così `backing.len > 0` sempre (anche se tutte
    /// le celle sono vuote), rispettando il contratto di `CsvData.deinit`.
    backing: std.ArrayList(u8) = .empty,

    fn ensureSentinel(self: *RowsBuilder, allocator: std.mem.Allocator) !void {
        if (self.backing.items.len == 0) try self.backing.append(allocator, 0);
    }

    fn deinitAll(self: *RowsBuilder, allocator: std.mem.Allocator) void {
        for (self.rows.items) |row| allocator.free(row);
        self.rows.deinit(allocator);
        self.backing.deinit(allocator);
    }

    fn appendBytes(self: *RowsBuilder, allocator: std.mem.Allocator, text: []const u8) !Span {
        if (text.len == 0) return .{ .off = 0, .len = 0 };
        try self.ensureSentinel(allocator);
        const off = self.backing.items.len;
        try self.backing.appendSlice(allocator, text);
        return .{ .off = off, .len = text.len };
    }

    /// Consuma le righe accumulate in un `CsvData` con `backing` posseduto
    /// (prima riga = intestazioni). `trunc_reason` (se non null) viene copiato
    /// nel campo strutturato `CsvData.truncated`.
    fn toCsv(self: *RowsBuilder, allocator: std.mem.Allocator, trunc_reason: ?[]const u8) Decoded {
        if (self.rows.items.len == 0) {
            self.deinitAll(allocator);
            const msg = allocator.dupe(u8, decoder.tr(.{ .it = "Foglio di calcolo vuoto.", .en = "Empty spreadsheet." })) catch "";
            return .{ .err = msg };
        }
        self.ensureSentinel(allocator) catch {
            self.deinitAll(allocator);
            return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
        };
        const backing = self.backing.toOwnedSlice(allocator) catch {
            self.deinitAll(allocator);
            return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
        };
        const h_spans = self.rows.items[0];
        const headers = allocator.alloc([]const u8, h_spans.len) catch {
            allocator.free(backing);
            self.deinitAll(allocator);
            return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
        };
        for (h_spans, 0..) |sp, i| headers[i] = backing[sp.off .. sp.off + sp.len];

        const final_rows = allocator.alloc([][]const u8, self.rows.items.len - 1) catch {
            allocator.free(headers);
            allocator.free(backing);
            self.deinitAll(allocator);
            return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
        };
        var built: usize = 0;
        for (self.rows.items[1..], 0..) |r_spans, ri| {
            const row = allocator.alloc([]const u8, r_spans.len) catch {
                for (final_rows[0..built]) |r| allocator.free(r);
                allocator.free(final_rows);
                allocator.free(headers);
                allocator.free(backing);
                self.deinitAll(allocator);
                return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
            };
            for (r_spans, 0..) |sp, ci| row[ci] = backing[sp.off .. sp.off + sp.len];
            final_rows[ri] = row;
            built += 1;
        }
        const trunc_owned: []const u8 = if (trunc_reason) |r|
            (allocator.dupe(u8, r) catch "")
        else
            &.{};
        self.deinitAll(allocator);
        return .{ .csv = .{ .headers = headers, .rows = final_rows, .backing = backing, .truncated = trunc_owned } };
    }

    /// Aggiunge come riga gli span accumulati in `cells`, che resta vuota. Se
    /// manca la memoria svuota `cells` e ritorna false.
    fn pushRow(self: *RowsBuilder, allocator: std.mem.Allocator, cells: *std.ArrayList(Span)) bool {
        const row = cells.toOwnedSlice(allocator) catch {
            cells.clearAndFree(allocator);
            return false;
        };
        self.rows.append(allocator, row) catch {
            allocator.free(row);
            return false;
        };
        return true;
    }
};

/// Decodifica le entity XML di `text` in `w` (nessun tag atteso all'interno).
fn appendXmlText(w: *std.Io.Writer, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '&') {
            i += try appendEntity(w, text[i..]);
        } else {
            try w.writeByte(text[i]);
            i += 1;
        }
    }
}

/// Decodifica il riferimento che inizia a `text[0] == '&'`: le cinque entity
/// predefinite di XML e i riferimenti numerici (`&#10;`, `&#x1F61C;`) in UTF-8.
/// Ritorna i byte consumati; un riferimento sconosciuto o malformato passa
/// letterale (consuma solo la `&`). Mai DTD né entity esterne.
fn appendEntity(w: *std.Io.Writer, text: []const u8) !usize {
    const named = [_]struct { name: []const u8, ch: u8 }{
        .{ .name = "&amp;", .ch = '&' },
        .{ .name = "&lt;", .ch = '<' },
        .{ .name = "&gt;", .ch = '>' },
        .{ .name = "&quot;", .ch = '"' },
        .{ .name = "&apos;", .ch = '\'' },
    };
    for (named) |e| {
        if (std.mem.startsWith(u8, text, e.name)) {
            try w.writeByte(e.ch);
            return e.name.len;
        }
    }
    if (text.len >= 4 and text[1] == '#') {
        const semi = std.mem.indexOfScalar(u8, text[0..@min(text.len, 12)], ';') orelse {
            try w.writeByte('&');
            return 1;
        };
        const hex = text[2] == 'x' or text[2] == 'X';
        const digits = text[(if (hex) @as(usize, 3) else 2)..semi];
        const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch null;
        if (cp) |v| {
            var buf: [4]u8 = undefined;
            if (std.unicode.utf8Encode(v, &buf)) |n| {
                try w.writeAll(buf[0..n]);
                return semi + 1;
            } else |_| {}
        }
    }
    try w.writeByte('&');
    return 1;
}

fn xmlTextDupe(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try appendXmlText(&out.writer, text);
    return out.toOwnedSlice();
}

/// Trova la prossima occorrenza del tag `name` (aperto: `<name ` / `<name>` /
/// `<name/>`) a partire da `from`, con o senza prefisso di namespace (`<x:row>`:
/// l'OpenXML SDK di Microsoft scrive SpreadsheetML col prefisso `x:`).
/// Restituisce l'indice del `<`.
fn findTag(xml: []const u8, from: usize, comptime name: []const u8) ?usize {
    // Si cerca il NOME (raro) invece di ogni `<` (frequentissimo), poi si guarda
    // indietro: `<name` oppure `<ns:name`.
    var pos = from;
    while (std.mem.indexOfPos(u8, xml, pos, name)) |at| {
        pos = at + 1;
        const after = at + name.len;
        if (after >= xml.len) return null;
        const c = xml[after];
        if (!(c == ' ' or c == '>' or c == '/' or c == '\t' or c == '\n' or c == '\r')) continue;
        if (at == 0) continue;
        if (xml[at - 1] == '<') {
            if (at - 1 >= from) return at - 1;
            continue;
        }
        if (xml[at - 1] != ':') continue;
        // Prefisso: caratteri di nome fino al `<` (al massimo 32).
        var j = at - 1;
        while (j > 0 and at - 1 - j < 32 and isNameChar(xml[j - 1])) j -= 1;
        if (j == at - 1 or j == 0 or xml[j - 1] != '<') continue;
        if (j - 1 >= from) return j - 1;
    }
    return null;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

/// Prossimo tag di chiusura `</name>` o `</ns:name>` da `from`: [inizio, fine).
fn findClose(xml: []const u8, from: usize, comptime name: []const u8) ?[2]usize {
    // Come findTag: si cerca `name>` (memmem veloce) e si guarda indietro.
    var pos = from;
    while (std.mem.indexOfPos(u8, xml, pos, name ++ ">")) |at| {
        pos = at + 1;
        const end = at + name.len + 1;
        if (at >= from + 2 and xml[at - 1] == '/' and xml[at - 2] == '<') return .{ at - 2, end };
        if (at == 0 or xml[at - 1] != ':') continue;
        var j = at - 1;
        while (j > 0 and at - 1 - j < 32 and isNameChar(xml[j - 1])) j -= 1;
        if (j == at - 1 or j < from + 2 or xml[j - 1] != '/' or xml[j - 2] != '<') continue;
        return .{ j - 2, end };
    }
    return null;
}

/// Prefisso di namespace di un documento SpreadsheetML (`""` o `"x:"`), letto dal
/// suo elemento `root`: tutti gli elementi dello schema usano lo stesso. Così le
/// ricerche restano memmem su un ago esatto (`<x:row`), veloci come senza prefisso.
const Ns = struct {
    p: []const u8 = "",

    fn of(xml: []const u8, comptime root: []const u8) Ns {
        const at = findTag(xml, 0, root) orelse return .{};
        const colon = std.mem.indexOfScalarPos(u8, xml, at + 1, ':') orelse return .{};
        if (colon > at + 33 or !std.mem.startsWith(u8, xml[colon + 1 ..], root)) return .{};
        return .{ .p = xml[at + 1 .. colon + 1] };
    }

    /// memchr (SIMD) sul primo byte, poi confronto: con un ago noto solo a runtime
    /// `std.mem.indexOfPos` confronta byte per byte a ogni posizione.
    fn find(hay: []const u8, from: usize, needle_: []const u8) ?usize {
        var pos = from;
        while (std.mem.indexOfScalarPos(u8, hay, pos, needle_[0])) |at| {
            if (hay.len - at < needle_.len) return null;
            if (std.mem.eql(u8, hay[at + 1 ..][0 .. needle_.len - 1], needle_[1..])) return at;
            pos = at + 1;
        }
        return null;
    }

    /// `pre ++ p ++ name ++ post` in `buf` (p è al massimo 33 byte: vedi `of`).
    fn build(ns: Ns, buf: []u8, comptime pre: []const u8, comptime name: []const u8, comptime post: []const u8) []const u8 {
        @memcpy(buf[0..pre.len], pre);
        @memcpy(buf[pre.len..][0..ns.p.len], ns.p);
        const rest = pre.len + ns.p.len;
        @memcpy(buf[rest..][0 .. name.len + post.len], name ++ post);
        return buf[0 .. rest + name.len + post.len];
    }

    /// Prossimo `<p:name` seguito da un confine; indice del `<`.
    fn tag(ns: Ns, xml: []const u8, from: usize, comptime name: []const u8) ?usize {
        var buf: [40 + name.len]u8 = undefined;
        // Senza prefisso (il caso comune) l'ago è comptime: memmem ottimizzato.
        const needle = if (ns.p.len == 0) "<" ++ name else ns.build(&buf, "<", name, "");
        var pos = from;
        while (if (ns.p.len == 0) std.mem.indexOfPos(u8, xml, pos, "<" ++ name) else find(xml, pos, needle)) |at| {
            const after = at + needle.len;
            if (after >= xml.len) return null;
            switch (xml[after]) {
                ' ', '>', '/', '\t', '\n', '\r' => return at,
                else => pos = at + 1,
            }
        }
        return null;
    }

    /// Prossimo `</p:name>`: [inizio, fine).
    fn close(ns: Ns, xml: []const u8, from: usize, comptime name: []const u8) ?[2]usize {
        if (ns.p.len == 0) {
            const at = std.mem.indexOfPos(u8, xml, from, "</" ++ name ++ ">") orelse return null;
            return .{ at, at + name.len + 3 };
        }
        var buf: [40 + name.len]u8 = undefined;
        const needle = ns.build(&buf, "</", name, ">");
        const at = find(xml, from, needle) orelse return null;
        return .{ at, at + needle.len };
    }

    /// Testo grezzo del primo `<p:name>` in `xml`.
    fn text(ns: Ns, xml: []const u8, comptime name: []const u8) ?[]const u8 {
        const at = ns.tag(xml, 0, name) orelse return null;
        const open_end = std.mem.indexOfScalarPos(u8, xml, at, '>') orelse return null;
        if (xml[open_end - 1] == '/') return null;
        const c = ns.close(xml, open_end, name) orelse return null;
        return xml[open_end + 1 .. c[0]];
    }
};

/// Concatena il testo di tutti i `<t>` di `inner` (i run di una stringa ricca:
/// `<si>` condivisa o `<is>` inline), con le entity decodificate.
fn appendRuns(w: *std.Io.Writer, ns: Ns, inner: []const u8) !void {
    var tpos: usize = 0;
    while (ns.tag(inner, tpos, "t")) |t_at| {
        const t_open_end = std.mem.indexOfScalarPos(u8, inner, t_at, '>') orelse break;
        if (inner[t_open_end - 1] == '/') {
            tpos = t_open_end + 1;
            continue;
        }
        const t_end = ns.close(inner, t_open_end, "t") orelse break;
        try appendXmlText(w, inner[t_open_end + 1 .. t_end[0]]);
        tpos = t_end[1];
    }
}

/// Valore dell'attributo `name="…"` dentro il tag di apertura `tag`.
fn attrValue(tag: []const u8, comptime name: []const u8) ?[]const u8 {
    const needle = " " ++ name ++ "=\"";
    const at = std.mem.indexOf(u8, tag, needle) orelse return null;
    const vstart = at + needle.len;
    const vend = std.mem.indexOfScalarPos(u8, tag, vstart, '"') orelse return null;
    return tag[vstart..vend];
}

/// Colonna 0-based da un riferimento cella A1 ("BC12" → 54).
fn colFromRef(ref: []const u8) ?usize {
    var col: usize = 0;
    var letters: usize = 0;
    for (ref) |c| {
        if (c >= 'A' and c <= 'Z') {
            // Excel arriva a XFD (3 lettere): oltre 4 il riferimento non è
            // plausibile e col*26 finirebbe in overflow su input ostili.
            letters += 1;
            if (letters > 4) return null;
            col = col * 26 + (c - 'A' + 1);
        } else break;
    }
    if (letters == 0 or col == 0) return null;
    return col - 1;
}

const max_sheets = 256;

/// Slice vuoti STATICI per i fogli non ancora decodificati: di loro si tiene
/// solo il nome (per la linguetta) e la tabella resta vuota. `CsvData.deinit`
/// su una slice di lunghezza 0 non chiama l'allocator, quindi non c'è nulla da
/// possedere e nulla da liberare.
var no_headers: [0][]const u8 = .{};
var no_rows: [0][][]const u8 = .{};

/// Un foglio risolto ma NON ancora decodificato: nome per la linguetta (preso
/// in prestito da `SheetRef`, o null → "Foglio N") e nome dell'entry ZIP da
/// decomprimere quando servirà davvero.
const SheetSlot = struct {
    name: ?[]const u8,
    target: []const u8,
};

// `getenv` è nella libc su tutte le piattaforme in cui questo plugin viene costruito.
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// `ZUER_XLSX_ALL_SHEETS=1` disattiva la decodifica pigra e analizza TUTTI i
/// fogli in un colpo solo. Serve a chi consuma il documento intero e non ha
/// nessuna linguetta da cliccare — tipicamente `zuer --json`, che stampa i dati
/// di ogni foglio.
fn allSheetsRequested() bool {
    const raw = getenv("ZUER_XLSX_ALL_SHEETS") orelse return false;
    const v = std.mem.span(raw);
    return v.len > 0 and !std.mem.eql(u8, v, "0");
}

/// Decomprime e analizza il foglio `target`. Tabella VUOTA (non un errore) se
/// l'entry manca, è illeggibile o il foglio non ha righe: le altre linguette
/// devono restare raggiungibili, e la vista mostra "(tabella vuota)".
fn parseSheetSlot(
    bytes: []const u8,
    entries: []const ZipEntry,
    target: []const u8,
    shared: []const []const u8,
    allocator: std.mem.Allocator,
) decoder.CsvData {
    const empty: decoder.CsvData = .{ .headers = &no_headers, .rows = &no_rows };
    const sheet_xml = readZipEntry(bytes, entries, target, allocator) catch return empty;
    defer allocator.free(sheet_xml);
    var d = parseSheetRows(sheet_xml, shared, allocator);
    switch (d) {
        .csv => |c| return c,
        else => {
            d.deinit(allocator);
            return empty;
        },
    }
}

/// xlsx/xlsm. Un solo foglio → tabella semplice (`.csv`); più fogli →
/// `.workbook` con le linguette. Ordine e nomi da `xl/workbook.xml`, entry dei
/// fogli risolte via `r:id` → `xl/_rels/workbook.xml.rels` (la numerazione dei
/// file sheetN.xml può essere sparsa dopo l'eliminazione di un foglio), testo
/// condiviso da `xl/sharedStrings.xml`. Senza rels → enumerazione legacy.
///
/// Si decomprime e si analizza SOLO il foglio `want_sheet` (1-based, null = il
/// primo): elencare i fogli costa due XML piccoli (workbook.xml + i rels) più
/// dei lookup in central directory, mentre inflate + parse di ogni foglio —
/// il grosso del lavoro, con un'allocazione per cella — si paga una volta sola,
/// per quello che si guarda davvero. Gli altri fogli restano con `rows`/
/// `headers` vuoti finché la GUI non li richiede con `percorso.xlsx#sheet=N`.
fn decodeXlsx(bytes: []const u8, entries: []const ZipEntry, want_sheet: ?usize, allocator: std.mem.Allocator) Decoded {
    // Riferimenti dei fogli nell'ordine di workbook.xml: nome + entry ZIP
    // risolta dalle relationship. Assenti → fallback legacy più sotto.
    var refs = std.ArrayList(SheetRef).empty;
    defer {
        for (refs.items) |r| {
            if (r.name) |n| allocator.free(n);
            if (r.target) |t| allocator.free(t);
        }
        refs.deinit(allocator);
    }
    var sheets_truncated = false;
    readSheetRefs(bytes, entries, allocator, &refs, &sheets_truncated);

    // Elenco dei fogli SENZA decomprimerne nessuno: nomi e target sono presi in
    // prestito da `refs` (percorso standard) o dai nomi di entry dentro `bytes`
    // (fallback legacy), quindi restano validi per tutta la funzione.
    var slots = std.ArrayList(SheetSlot).empty;
    defer slots.deinit(allocator);

    for (refs.items) |r| {
        const target = r.target orelse continue;
        // Un foglio dichiarato ma con entry assente nell'archivio non è
        // apribile: si salta subito, così gli indici delle linguette
        // corrispondono sempre a fogli davvero leggibili.
        if (findEntry(entries, target) == null) continue;
        if (slots.items.len >= max_sheets) {
            sheets_truncated = true;
            break;
        }
        slots.append(allocator, .{ .name = r.name, .target = target }) catch break;
    }

    // Fallback legacy: rels mancante/illeggibile o nessun foglio risolto →
    // enumerazione xl/worksheets/sheetN.xml come prima, nomi per posizione.
    if (slots.items.len == 0) {
        var idx: usize = 1;
        while (idx <= max_sheets) : (idx += 1) {
            var name_buf: [64]u8 = undefined;
            const wanted = std.fmt.bufPrint(&name_buf, "xl/worksheets/sheet{d}.xml", .{idx}) catch break;
            const e = findEntry(entries, wanted) orelse break; // foglio mancante → fine
            const nm: ?[]const u8 = if (idx - 1 < refs.items.len) refs.items[idx - 1].name else null;
            // `e.name` punta dentro `bytes`, non dentro `name_buf`: sopravvive al giro di loop.
            slots.append(allocator, .{ .name = nm, .target = e.name }) catch break;
        }
        if (slots.items.len >= max_sheets) {
            var name_buf: [64]u8 = undefined;
            if (std.fmt.bufPrint(&name_buf, "xl/worksheets/sheet{d}.xml", .{max_sheets + 1})) |extra| {
                if (findEntry(entries, extra) != null) sheets_truncated = true;
            } else |_| {}
        }
    }

    if (slots.items.len == 0) {
        return .{ .err = allocator.dupe(u8, decoder.tr(.{
            .it = "Nessun foglio leggibile nel file xlsx.",
            .en = "No readable sheet in the xlsx file.",
        })) catch "" };
    }

    // Foglio da decodificare per intero: 1-based nel frammento, clampato al
    // primo se fuori range (frammento inventato o file cambiato sotto i piedi).
    const active: usize = blk: {
        const n = want_sheet orelse 1;
        break :blk if (n - 1 < slots.items.len) n - 1 else 0;
    };

    // Le stringhe condivise servono solo a chi analizza davvero un foglio.
    const shared_xml: ?[]u8 = readZipEntry(bytes, entries, "xl/sharedStrings.xml", allocator) catch null;
    defer if (shared_xml) |sx| allocator.free(sx);

    var shared = std.ArrayList([]const u8).empty;
    defer {
        for (shared.items) |s| allocator.free(s);
        shared.deinit(allocator);
    }
    if (shared_xml) |sx| {
        parseSharedStrings(sx, allocator, &shared) catch {
            return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "sharedStrings.xml non valido.", .en = "Invalid sharedStrings.xml." })) catch "" };
        };
    }

    if (slots.items.len == 1) {
        // Un foglio solo: tabella semplice, niente barra delle linguette. Qui un
        // foglio vuoto resta un ERRORE come prima — non c'è nessun'altra
        // linguetta da raggiungere, quindi non serve una tabella vuota.
        const sheet_xml = readZipEntry(bytes, entries, slots.items[0].target, allocator) catch {
            return .{ .err = allocator.dupe(u8, decoder.tr(.{
                .it = "Nessun foglio leggibile nel file xlsx.",
                .en = "No readable sheet in the xlsx file.",
            })) catch "" };
        };
        defer allocator.free(sheet_xml);
        return parseSheetRows(sheet_xml, shared.items, allocator);
    }

    const decode_all = allSheetsRequested();

    var sheets = std.ArrayList(decoder.Sheet).empty;
    var handed_over = false;
    defer if (!handed_over) {
        for (sheets.items) |*s| s.deinit(allocator);
        sheets.deinit(allocator);
    };
    sheets.ensureTotalCapacityPrecise(allocator, slots.items.len) catch {
        return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
    };

    for (slots.items, 0..) |slot, i| {
        const nm = if (slot.name) |src|
            (allocator.dupe(u8, src) catch break)
        else
            (decoder.allocTr(allocator, .{ .it = "Foglio {d}", .en = "Sheet {d}" }, .{i + 1}) catch break);
        // Porta dati solo il foglio attivo; degli altri resta il nome, e i loro
        // slice vuoti dicono alla GUI "non ancora caricato" (vedi input.zig).
        const data: decoder.CsvData = if (i == active or decode_all)
            parseSheetSlot(bytes, entries, slot.target, shared.items, allocator)
        else
            .{ .headers = &no_headers, .rows = &no_rows };
        sheets.appendAssumeCapacity(.{ .name = nm, .data = data });
    }

    if (sheets.items.len == 0) {
        return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
    }

    const owned = sheets.toOwnedSlice(allocator) catch {
        return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Memoria esaurita.", .en = "Out of memory." })) catch "" };
    };
    const wb_trunc: []const u8 = if (sheets_truncated)
        (decoder.allocTr(allocator, .{ .it = "troncato a {d} fogli", .en = "truncated at {d} sheets" }, .{max_sheets}) catch "")
    else
        &.{};
    handed_over = true;
    // `active` è già clampato a `slots`; un `break` per memoria esaurita può aver
    // reso `sheets` più corto, quindi si riclampa.
    return .{ .workbook = .{ .sheets = owned, .active = @min(active, owned.len - 1), .truncated = wb_trunc } };
}

/// Riferimento a un foglio, nell'ordine in cui compare in `xl/workbook.xml`.
/// Entrambi i campi sono allocati e di proprietà del chiamante.
const SheetRef = struct {
    name: ?[]const u8, // null se il tag <sheet> non ha l'attributo name
    target: ?[]const u8, // path completo dell'entry ZIP; null se r:id non risolto
};

/// Legge i fogli da `xl/workbook.xml` (elemento `<sheet name="…" r:id="…"/>`)
/// e risolve ogni `r:id` nell'entry ZIP corrispondente tramite
/// `xl/_rels/workbook.xml.rels`. Fallimento non fatale: senza rels i target
/// restano null e il chiamante ricade sull'enumerazione legacy sheetN.xml.
fn readSheetRefs(bytes: []const u8, entries: []const ZipEntry, allocator: std.mem.Allocator, out: *std.ArrayList(SheetRef), truncated: *bool) void {
    const wb = readZipEntry(bytes, entries, "xl/workbook.xml", allocator) catch return;
    defer allocator.free(wb);

    const rels: ?[]u8 = readZipEntry(bytes, entries, "xl/_rels/workbook.xml.rels", allocator) catch null;
    defer if (rels) |r| allocator.free(r);

    var pos: usize = 0;
    // findTag("sheet") non matcha `<sheets>` (il carattere dopo "sheet" è 's').
    while (findTag(wb, pos, "sheet")) |at| {
        if (out.items.len >= max_sheets) {
            truncated.* = true;
            break;
        }
        const open_end = std.mem.indexOfScalarPos(u8, wb, at, '>') orelse break;
        const tag = wb[at..open_end];

        const name: ?[]const u8 = if (attrValue(tag, "name")) |raw|
            (xmlTextDupe(allocator, raw) catch null)
        else
            null;

        var target: ?[]const u8 = null;
        if (rels) |rx| {
            if (ridValue(tag)) |rid| target = resolveRelTarget(rx, rid, allocator);
        }

        out.append(allocator, .{ .name = name, .target = target }) catch {
            if (name) |n| allocator.free(n);
            if (target) |t| allocator.free(t);
            break;
        };
        pos = open_end + 1;
    }
}

/// Valore dell'attributo `r:id` di un tag `<sheet>`. Il prefisso di namespace
/// non è garantito essere "r": in mancanza si accetta qualunque attributo che
/// termini in `:id` (parsing tollerante, coerente col resto del file).
fn ridValue(tag: []const u8) ?[]const u8 {
    if (attrValue(tag, "r:id")) |v| return v;
    const needle = ":id=\"";
    const at = std.mem.indexOf(u8, tag, needle) orelse return null;
    const vstart = at + needle.len;
    const vend = std.mem.indexOfScalarPos(u8, tag, vstart, '"') orelse return null;
    return tag[vstart..vend];
}

/// Cerca in `rels_xml` la `<Relationship Id="rid" Target="…"/>` e converte il
/// Target in path di entry ZIP. Restituisce una stringa allocata o null.
fn resolveRelTarget(rels_xml: []const u8, rid: []const u8, allocator: std.mem.Allocator) ?[]const u8 {
    var pos: usize = 0;
    // findTag("Relationship") non matcha il tag radice `<Relationships>`.
    while (findTag(rels_xml, pos, "Relationship")) |at| {
        const open_end = std.mem.indexOfScalarPos(u8, rels_xml, at, '>') orelse return null;
        const tag = rels_xml[at..open_end];
        pos = open_end + 1;
        const id = attrValue(tag, "Id") orelse continue;
        if (!std.mem.eql(u8, id, rid)) continue;
        const target = attrValue(tag, "Target") orelse return null;
        return zipPathFromTarget(target, allocator);
    }
    return null;
}

/// Converte il Target di una relationship in path di entry ZIP. Il Target è
/// relativo a `xl/` ("worksheets/sheet3.xml") oppure assoluto ("/xl/…");
/// `../` risale di una componente (oltre la prima uscirebbe dall'archivio →
/// null, senza crash). Restituisce una stringa allocata o null.
fn zipPathFromTarget(target: []const u8, allocator: std.mem.Allocator) ?[]const u8 {
    if (target.len == 0) return null;
    if (target[0] == '/') {
        if (target.len == 1) return null;
        return allocator.dupe(u8, target[1..]) catch null;
    }
    var rest = target;
    var ups: usize = 0;
    while (std.mem.startsWith(u8, rest, "../")) {
        rest = rest[3..];
        ups += 1;
    }
    // La base "xl/" ha una sola componente: più di un "../" non è risolvibile.
    if (rest.len == 0 or ups > 1) return null;
    if (ups == 1) return allocator.dupe(u8, rest) catch null;
    return std.fmt.allocPrint(allocator, "xl/{s}", .{rest}) catch null;
}

/// Analizza un singolo foglio (`xl/worksheets/sheetN.xml`) in `.csv` (prima riga
/// = intestazioni) usando le stringhe condivise `shared`. `.err` se vuoto.
fn parseSheetRows(sheet_xml: []const u8, shared: []const []const u8, allocator: std.mem.Allocator) Decoded {
    var builder = RowsBuilder{};
    errdefer builder.deinitAll(allocator);
    const ns = Ns.of(sheet_xml, "sheetData");

    // Memo degli span già copiati in `builder.backing` per ciascuna stringa condivisa:
    // una stessa stringa usata in migliaia di celle occupa i byte una volta sola.
    const shared_spans: ?[]?Span = if (shared.len > 0) allocator.alloc(?Span, shared.len) catch null else null;
    defer if (shared_spans) |ss| allocator.free(ss);
    if (shared_spans) |ss| @memset(ss, null);

    var scratch: std.Io.Writer.Allocating = .init(allocator);
    defer scratch.deinit();

    var trunc_reason: ?[]const u8 = null;
    var pos: usize = 0;
    while (ns.tag(sheet_xml, pos, "row")) |r_at| {
        if (budget.cellsExhausted()) {
            trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
            break;
        }
        if (builder.rows.items.len >= max_sheet_rows) {
            trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 100000 righe", .en = "sheet truncated at 100000 rows" });
            break;
        }
        const open_end = std.mem.indexOfScalarPos(u8, sheet_xml, r_at, '>') orelse break;
        if (sheet_xml[open_end - 1] == '/') {
            // riga vuota auto-chiusa
            builder.rows.append(allocator, allocator.alloc(Span, 0) catch break) catch break;
            pos = open_end + 1;
            continue;
        }
        const r_close = ns.close(sheet_xml, open_end, "row") orelse break;
        const inner = sheet_xml[open_end + 1 .. r_close[0]];

        var cells = std.ArrayList(Span).empty;
        defer cells.deinit(allocator);

        var cpos: usize = 0;
        while (ns.tag(inner, cpos, "c")) |c_at| {
            if (cells.items.len >= max_sheet_cols) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 1024 colonne", .en = "sheet truncated at 1024 columns" });
                break;
            }
            const c_open_end = std.mem.indexOfScalarPos(u8, inner, c_at, '>') orelse break;
            const open_tag = inner[c_at..c_open_end];
            const self_closing = inner[c_open_end - 1] == '/';

            const col: usize = if (attrValue(open_tag, "r")) |ref|
                colFromRef(ref) orelse cells.items.len
            else
                cells.items.len;
            if (col >= max_sheet_cols) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 1024 colonne", .en = "sheet truncated at 1024 columns" });
                break;
            }

            // celle mancanti tra l'ultima e questa → vuote (span 0, nessuna allocazione)
            while (cells.items.len < @min(col, max_sheet_cols)) {
                if (!budget.takeCell(0)) break;
                cells.append(allocator, .{ .off = 0, .len = 0 }) catch break;
            }
            if (budget.cellsExhausted()) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
                break;
            }

            var span: Span = .{ .off = 0, .len = 0 };
            if (!self_closing) {
                const c_close = ns.close(inner, c_open_end, "c") orelse break;
                const cell_inner = inner[c_open_end + 1 .. c_close[0]];
                const cell_type = attrValue(open_tag, "t") orelse "";

                if (ns.text(cell_inner, "v")) |raw| {
                    if (std.mem.eql(u8, cell_type, "s")) {
                        // indice nelle shared strings
                        if (std.fmt.parseInt(usize, raw, 10) catch null) |idx| {
                            if (idx < shared.len) {
                                if (!budget.fits(shared[idx].len)) break;
                                if (shared_spans) |ss| {
                                    if (ss[idx]) |cached| {
                                        span = cached;
                                    } else {
                                        span = builder.appendBytes(allocator, shared[idx]) catch break;
                                        ss[idx] = span;
                                    }
                                } else {
                                    span = builder.appendBytes(allocator, shared[idx]) catch break;
                                }
                            }
                        }
                    } else {
                        scratch.clearRetainingCapacity();
                        appendXmlText(&scratch.writer, raw) catch break;
                        if (!budget.fits(scratch.written().len)) break;
                        span = builder.appendBytes(allocator, scratch.written()) catch break;
                    }
                } else if (std.mem.eql(u8, cell_type, "inlineStr")) {
                    // `<is>` con uno o più run (`<r><t>…</t></r>`): tutti, in ordine.
                    scratch.clearRetainingCapacity();
                    if (appendRuns(&scratch.writer, ns, cell_inner)) |_| {
                        if (!budget.fits(scratch.written().len)) break;
                        span = builder.appendBytes(allocator, scratch.written()) catch break;
                    } else |_| {}
                }
                cpos = c_close[1];
            } else {
                cpos = c_open_end + 1;
            }

            // Il budget conta la cella col suo testo: una stringa condivisa enorme
            // ripetuta in ogni cella è l'amplificazione che deve fermare.
            if (!budget.takeCell(span.len)) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
                break;
            }
            cells.append(allocator, span) catch break;
        }
        if (budget.cellsExhausted()) trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });

        if (!builder.pushRow(allocator, &cells)) break;
        pos = r_close[1];
    }

    return builder.toCsv(allocator, trunc_reason);
}

/// Popola `out` con le stringhe condivise: ogni <si> concatena i suoi <t>.
fn parseSharedStrings(xml: []const u8, allocator: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    const ns = Ns.of(xml, "sst");
    var pos: usize = 0;
    while (ns.tag(xml, pos, "si")) |si_at| {
        const open_end = std.mem.indexOfScalarPos(u8, xml, si_at, '>') orelse break;
        const si_close = ns.close(xml, open_end, "si") orelse break;
        const inner = xml[open_end + 1 .. si_close[0]];

        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try appendRuns(&buf.writer, ns, inner);

        try out.append(allocator, try buf.toOwnedSlice());
        pos = si_close[1];
    }
}

/// ods: prima <table:table> di content.xml.
fn decodeOds(bytes: []const u8, entries: []const ZipEntry, allocator: std.mem.Allocator) Decoded {
    const content = readZipEntry(bytes, entries, "content.xml", allocator) catch |err| {
        return errMsg(allocator, .{ .it = "Impossibile leggere content.xml: {s}", .en = "Cannot read content.xml: {s}" }, .{@errorName(err)});
    };
    defer allocator.free(content);

    return parseOdsTable(content, allocator);
}

/// La prima `<table:table>` di un `content.xml` già decompresso, in `.csv`.
fn parseOdsTable(content: []const u8, allocator: std.mem.Allocator) Decoded {
    const table_at = findTag(content, 0, "table:table") orelse {
        return .{ .err = allocator.dupe(u8, decoder.tr(.{ .it = "Nessuna tabella nel documento ODS.", .en = "No table in the ODS document." })) catch "" };
    };
    const table_end = std.mem.indexOfPos(u8, content, table_at, "</table:table>") orelse content.len;
    const table = content[table_at..table_end];

    var builder = RowsBuilder{};
    errdefer builder.deinitAll(allocator);
    var scratch: std.Io.Writer.Allocating = .init(allocator);
    defer scratch.deinit();

    var trunc_reason: ?[]const u8 = null;
    if (table_end < content.len and findTag(content, table_end + "</table:table>".len, "table:table") != null) {
        trunc_reason = decoder.tr(.{ .it = "mostrato solo il primo foglio", .en = "only the first sheet is shown" });
    }

    var pos: usize = 0;
    while (findTag(table, pos, "table:table-row")) |r_at| {
        if (budget.cellsExhausted()) {
            trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
            break;
        }
        if (builder.rows.items.len >= max_sheet_rows) {
            trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 100000 righe", .en = "sheet truncated at 100000 rows" });
            break;
        }
        const open_end = std.mem.indexOfScalarPos(u8, table, r_at, '>') orelse break;
        if (table[open_end - 1] == '/') {
            pos = open_end + 1;
            continue;
        }
        const r_end = std.mem.indexOfPos(u8, table, open_end, "</table:table-row>") orelse break;
        const inner = table[open_end + 1 .. r_end];

        var cells = std.ArrayList(Span).empty;
        defer cells.deinit(allocator);

        var cpos: usize = 0;
        while (nextOdsCell(inner, cpos, &scratch)) |cell| {
            cpos = cell.next_pos;
            if (cells.items.len >= max_sheet_cols) {
                if (cell.text.len > 0) trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 1024 colonne", .en = "sheet truncated at 1024 columns" });
                break;
            }

            // LibreOffice riempie la riga fino a 16k colonne con un'unica
            // cella vuota ripetuta: le ripetizioni vuote oltre poche unità
            // non portano informazione e si troncano.
            var repeat: usize = 1;
            if (attrValue(cell.open_tag, "table:number-columns-repeated")) |rep| {
                repeat = std.fmt.parseInt(usize, rep, 10) catch 1;
            }
            if (cell.text.len == 0 and repeat > 8) repeat = 1;
            const room = max_sheet_cols - cells.items.len;
            if (cell.text.len > 0 and repeat > room) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "foglio troncato a 1024 colonne", .en = "sheet truncated at 1024 columns" });
            }
            repeat = @min(repeat, room);
            if (repeat == 0) continue;

            if (!budget.fits(cell.text.len)) {
                trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
                break;
            }
            const span = builder.appendBytes(allocator, cell.text) catch break;
            var r: usize = 0;
            while (r < repeat) : (r += 1) {
                if (!budget.takeCell(span.len)) {
                    trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });
                    break;
                }
                cells.append(allocator, span) catch break;
            }
        }
        if (budget.cellsExhausted()) trunc_reason = trunc_reason orelse decoder.tr(.{ .it = "budget celle esaurito", .en = "cell limit reached" });

        // Le celle vuote in coda non portano informazione
        while (cells.items.len > 0 and cells.items[cells.items.len - 1].len == 0) {
            _ = cells.pop();
        }

        if (!builder.pushRow(allocator, &cells)) break;
        pos = r_end + "</table:table-row>".len;
    }

    return builder.toCsv(allocator, trunc_reason);
}

const OdsCell = struct {
    open_tag: []const u8,
    text: []const u8, // slice dentro `scratch`, valida fino alla prossima chiamata
    next_pos: usize,
};

fn nextOdsCell(inner: []const u8, from: usize, scratch: *std.Io.Writer.Allocating) ?OdsCell {
    const plain_at = findTag(inner, from, "table:table-cell");
    const cov_at = findTag(inner, from, "table:covered-table-cell");
    // Prendi la più vicina tra cella normale e cella coperta
    const cell_at = if (plain_at != null and cov_at != null)
        @min(plain_at.?, cov_at.?)
    else
        plain_at orelse cov_at orelse return null;

    const open_end = std.mem.indexOfScalarPos(u8, inner, cell_at, '>') orelse return null;
    const open_tag = inner[cell_at..open_end];

    scratch.clearRetainingCapacity();
    if (inner[open_end - 1] == '/') {
        return .{ .open_tag = open_tag, .text = "", .next_pos = open_end + 1 };
    }

    const close_needle = "</table:table-cell>";
    const c_end = std.mem.indexOfPos(u8, inner, open_end, close_needle) orelse return null;
    const cell_inner = inner[open_end + 1 .. c_end];

    // Testo = contenuto dei <text:p>, uniti da spazio, tag interni ignorati
    var first = true;
    var ppos: usize = 0;
    while (findTag(cell_inner, ppos, "text:p")) |p_at| {
        const p_open_end = std.mem.indexOfScalarPos(u8, cell_inner, p_at, '>') orelse break;
        if (cell_inner[p_open_end - 1] == '/') {
            ppos = p_open_end + 1;
            continue;
        }
        const p_end = std.mem.indexOfPos(u8, cell_inner, p_open_end, "</text:p>") orelse break;
        if (!first) scratch.writer.writeByte(' ') catch break;
        first = false;
        stripTagsInto(&scratch.writer, cell_inner[p_open_end + 1 .. p_end]) catch break;
        ppos = p_end + "</text:p>".len;
    }

    return .{ .open_tag = open_tag, .text = scratch.written(), .next_pos = c_end + close_needle.len };
}

/// Testo di un frammento XML senza i tag, con entity decodificate.
fn stripTagsInto(w: *std.Io.Writer, xml: []const u8) !void {
    var i: usize = 0;
    while (i < xml.len) {
        if (xml[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            i = end + 1;
        } else {
            const next_tag = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
            try appendXmlText(w, xml[i..next_tag]);
            i = next_tag;
        }
    }
}

/// Su macOS la sua lista comprende anche i formati di `textutil`.
pub const plugin_name = "office";

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    // Il percorso può portare un frammento (`cartella.xlsx#sheet=3`): l'host lo
    // lascia passare intatto. Va tolto prima di guardare l'estensione, altrimenti
    // `hasExtension` non riconoscerebbe più il formato.
    const want_sheet = sheetFromPath(req.path);
    const clean_path = decoder.stripFragment(req.path);
    const filename = std.fs.path.basename(clean_path);
    if (comptime builtin.os.tag == .macos) {
        inline for (textutil_exts) |e| if (hasExtension(filename, e)) {
            req.allocator.free(req.content); // contratto: il plugin libera `content`
            return decodeTextutil(clean_path, req.allocator);
        };
    }
    return decode(req.content, filename, want_sheet, req.allocator);
}

comptime {
    decoder.exportPlugin(@This());
}

test "findTag: con e senza prefisso, confini del nome" {
    const xml = "<sheetData><row r=\"1\"><x:row r=\"2\"/><rows/><ns.a-b:row>";
    const a = findTag(xml, 0, "row").?;
    try std.testing.expectEqualStrings("<row r", xml[a .. a + 6]);
    const b = findTag(xml, a + 1, "row").?;
    try std.testing.expectEqualStrings("<x:row", xml[b .. b + 6]);
    const c = findTag(xml, b + 1, "row").?; // <rows/> saltato
    try std.testing.expectEqualStrings("<ns.a-b:row>", xml[c..]);
    try std.testing.expect(findTag(xml, c + 1, "row") == null);
    try std.testing.expect(findTag("</row>", 0, "row") == null);
    try std.testing.expect(findTag("a:row>", 0, "row") == null); // niente `<`
}

test "findClose: con e senza prefisso" {
    const xml = "<c><v>1</v></x:c></c>";
    const a = findClose(xml, 0, "c").?;
    try std.testing.expectEqualStrings("</x:c>", xml[a[0]..a[1]]);
    const b = findClose(xml, a[1], "c").?;
    try std.testing.expectEqualStrings("</c>", xml[b[0]..b[1]]);
    try std.testing.expect(findClose("</cc>", 0, "c") == null);
}

test "appendRuns e riferimenti numerici" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try appendRuns(&buf.writer, .{ .p = "x:" }, "<x:r><x:t>a&amp;b </x:t></x:r><x:r><x:t xml:space=\"preserve\">&#x1F61C;&#10;&#233;</x:t></x:r><x:t/>&bogus;");
    try std.testing.expectEqualStrings("a&b \u{1F61C}\n\u{e9}", buf.written());
}

test "riferimenti malformati passano letterali" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try appendXmlText(&buf.writer, "&#xZZ; &#99999999; &#; & &amp");
    try std.testing.expectEqualStrings("&#xZZ; &#99999999; &#; & &amp", buf.written());
}

test "Ns: prefisso dal tag radice" {
    try std.testing.expectEqualStrings("x:", Ns.of("<?xml?><x:worksheet><x:sheetData><x:row>", "sheetData").p);
    try std.testing.expectEqualStrings("", Ns.of("<worksheet><sheetData/>", "sheetData").p);
    try std.testing.expectEqualStrings("", Ns.of("<worksheet>", "sheetData").p);
    const xml = "<x:sheetData><x:rows/><x:row r=\"1\"><x:c><x:v>7</x:v></x:c></x:row>";
    const ns = Ns.of(xml, "sheetData");
    const r = ns.tag(xml, 0, "row").?;
    try std.testing.expect(std.mem.startsWith(u8, xml[r..], "<x:row r"));
    try std.testing.expectEqualStrings("7", ns.text(xml[r..], "v").?);
    try std.testing.expectEqualStrings("</x:row>", blk: {
        const c = ns.close(xml, r, "row").?;
        break :blk xml[c[0]..c[1]];
    });
}

test "Ns senza prefisso: stesso risultato del percorso comptime" {
    const xml = "<sheetData><rows/><row r=\"1\"><c t=\"s\"><v>3</v></c></row><row/></sheetData>";
    const ns = Ns.of(xml, "sheetData");
    try std.testing.expectEqualStrings("", ns.p);
    const r = ns.tag(xml, 0, "row").?;
    try std.testing.expect(std.mem.startsWith(u8, xml[r..], "<row r"));
    const c = ns.close(xml, r, "row").?;
    try std.testing.expectEqualStrings("</row>", xml[c[0]..c[1]]);
    try std.testing.expectEqualStrings("3", ns.text(xml[r..c[0]], "v").?);
    try std.testing.expect(std.mem.startsWith(u8, xml[ns.tag(xml, c[1], "row").?..], "<row/>"));
}

test "ods: le celle oltre il tetto di colonne non restano allocate" {
    const a = std.testing.allocator;
    budget = .{};
    var xml: std.Io.Writer.Allocating = .init(a);
    defer xml.deinit();
    try xml.writer.writeAll("<office:document-content><table:table table:name=\"F\">");
    // Due righe più larghe del tetto, con testo in ogni cella: la cella che supera
    // il tetto è già stata copiata quando ci si accorge che non entra.
    for (0..2) |r| {
        try xml.writer.writeAll("<table:table-row>");
        for (0..max_sheet_cols + 40) |c| {
            try xml.writer.print("<table:table-cell><text:p>r{d}c{d}</text:p></table:table-cell>", .{ r, c });
        }
        try xml.writer.writeAll("</table:table-row>");
    }
    try xml.writer.writeAll("</table:table></office:document-content>");

    var d = parseOdsTable(xml.written(), a);
    defer d.deinit(a);
    try std.testing.expect(d == .csv);
    try std.testing.expectEqual(@as(usize, max_sheet_cols), d.csv.headers.len);
    try std.testing.expectEqual(@as(usize, 1), d.csv.rows.len);
    try std.testing.expectEqualStrings("r1c1023", d.csv.rows[0][max_sheet_cols - 1]);
    try std.testing.expect(d.truncationReason().len > 0);
}

test "ods integro con padding vuoto LibreOffice non segnala troncamento" {
    const a = std.testing.allocator;
    budget = .{};
    const xml =
        "<office:document-content><table:table table:name=\"F\">" ++
        "<table:table-row><table:table-cell><text:p>A</text:p></table:table-cell>" ++
        "<table:table-cell table:number-columns-repeated=\"16383\"/></table:table-row>" ++
        "<table:table-row><table:table-cell><text:p>1</text:p></table:table-cell></table:table-row>" ++
        "</table:table></office:document-content>";
    var d = parseOdsTable(xml, a);
    defer d.deinit(a);
    try std.testing.expect(d == .csv);
    try std.testing.expectEqualStrings("", d.truncationReason());
}
