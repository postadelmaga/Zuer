//! Rende contenuti testuali (testo, codice, markdown, tabelle CSV) in immagini
//! RGB usando un motore di glifi nativo (stb_truetype + font Hack embeddati, vedi
//! `glyph.zig`): i glifi sono rasterizzati alla dimensione esatta dei pixel e
//! composti direttamente nel buffer, senza processi esterni (niente ImageMagick).
//! È la stessa tecnica di egui/viewer (glyph raster → composizione), quindi la
//! resa combacia con il viewer di riferimento.

const std = @import("std");
const utf8_lossy = @import("utf8_lossy.zig");
const decoder_mod = @import("decoder.zig");
const glyph = @import("glyph.zig");
const md_layout = @import("md_layout.zig");
const highlight = @import("highlight.zig");
const doc_search = @import("doc_search.zig");
const ui_theme = @import("ui_theme.zig");
const zpaint = @import("zicro").paint;
const Rgb = glyph.Rgb;

pub const max_table_col: usize = 40;

/// Cache dei rasterizzatori glifo condivisa dal viewer (vedi `glyph.RasterCache`):
/// ri-esportata qui perché `gui_state.zig` conosce già questo modulo.
pub const RasterCache = glyph.RasterCache;

/// Righe campionate per stimare le larghezze di colonna e la numericità di una
/// tabella. Misurare TUTTE le celle di un csv da 12k righe costa quanto
/// rasterizzarlo; l'header più le prime righe danno colonne indistinguibili
/// nella pratica (le celle più lunghe che arrivano dopo vengono troncate come
/// già accade oltre `max_col_px`).
const table_sample_rows: usize = 2000;

// Margini tipografici del documento (bordo attorno al testo).
const pad_x: i32 = 6;
const pad_y: i32 = 6;

/// Chiave di trasparenza del compositore (`composeTextFrame` / viewport sul
/// vetro): NON è un colore del tema (resta `#080810` in entrambi i temi e non va
/// mai usata come colore di sfondo opaco).
pub const transparency_key = Rgb.fromHex("#080810");

/// Ruolo semantico di un tratto di testo: separa l'analisi/evidenziazione dalla
/// palette così schermo (scuro/chiaro) e stampa su carta (`printColor`) lavorano
/// sul ruolo e mai sul confronto RGB (#86).
pub const TextRole = enum {
    fg,
    line_no,
    keyword,
    string,
    comment,
    md_code,
    md_link,
    table_th,
    table_gutter,
    table_grid,
};

fn roleColor(th: *const ui_theme.Theme, role: TextRole) Rgb {
    return switch (role) {
        .fg => th.doc_fg,
        .line_no => th.doc_line_no,
        .keyword => th.doc_keyword,
        .string => th.doc_string,
        .comment => th.doc_comment,
        .md_code => th.doc_md_code,
        .md_link => th.doc_md_link,
        .table_th => th.table_th,
        .table_gutter => th.table_gutter,
        .table_grid => th.table_grid,
    };
}

// Barra delle linguette (workbook multi-foglio).
const tab_bar_h: i32 = 30; // altezza barra linguette (px)
const tab_pad_x: i32 = 16; // padding orizzontale dentro la linguetta

/// Parametri di resa: larghezza in pixel dell'immagine prodotta (idealmente la
/// larghezza della finestra), corpo del carattere e tema attivo.
pub const RenderOpts = struct {
    width: usize = 1024,
    pointsize: usize = 15,
    theme: *const ui_theme.Theme = &ui_theme.dark,
};

/// Oltre questa dimensione il file è mostrato in modalità plain (niente numeri
/// di riga né colori): l'evidenziazione di un sorgente enorme non ripaga.
const max_rich_bytes: usize = 2 * 1024 * 1024;

/// Altezza in pixel del carattere a partire dal corpo in punti, alla densità 96
/// dpi storicamente usata dal renderer (96/72 px per punto).
fn pxHeight(pointsize: usize) f32 {
    return @as(f32, @floatFromInt(pointsize)) * 96.0 / 72.0;
}

/// Corpo base del testo tabellare (celle/header csv/xlsx) in pixel a zoom 1.
/// 13.5 = esattamente il `TextStyle::Body` di egui in ../viewer; abbinato allo
/// scaling per-em in glyph.zig (`.sans`) la resa è identica a viewer. Tunabile qui.
const table_body_px_1x: f32 = 13.5;

/// Corpo del testo tabellare in pixel (scala per em, come egui). `pointsize`
/// codifica lo zoom utente (15 = zoom 1), quindi il corpo scala con lo zoom.
fn tableTextPx(pointsize: usize) f32 {
    return table_body_px_1x * (@as(f32, @floatFromInt(pointsize)) / 15.0);
}

/// Corpo base del testo dei documenti (testo/markdown/codice, font mono) in pixel a
/// zoom 1: un filo più grande dei 20px storici, per una lettura più comoda. Tunabile.
const doc_body_px_1x: f32 = 22.0;

/// Corpo del testo documenti in pixel. `pointsize` codifica lo zoom (15 = zoom 1).
fn docTextPx(pointsize: usize) f32 {
    return doc_body_px_1x * (@as(f32, @floatFromInt(pointsize)) / 15.0);
}

/// Contenuto testuale di un `Run`: o fetta nell'arena del layout (numeri di
/// riga, righe con tab espansi, markdown, tabelle), oppure intervallo `[off,
/// off + len)` dentro `decoded.text`. Usare offset al posto di puntatori
/// diretti nel testo sorgente evita puntatori pendenti quando il buffer di `-f`
/// cresce o cambia indirizzo (#82).
const RunText = union(enum) {
    owned: []const u8,
    source: struct { off: usize, len: usize },
};

/// Un tratto di testo omogeneo (stesso ruolo semantico e stile) su una riga visiva.
const Run = struct {
    text: RunText,
    role: TextRole,
    style: glyph.Style = .regular,

    fn slice(self: Run, src_text: []const u8) []const u8 {
        return switch (self.text) {
            .owned => |s| s,
            .source => |r| blk: {
                const end = @min(r.off + r.len, src_text.len);
                break :blk if (r.off <= end) src_text[r.off..end] else &.{};
            },
        };
    }
};

const Row = []const Run;

/// Rende un contenuto decodificato testuale in un'immagine RGB. `io` non è più
/// necessario (nessun processo esterno) ma resta nella firma per i chiamanti.
pub fn render(gpa: std.mem.Allocator, io: std.Io, decoded: *const decoder_mod.Decoded, name: []const u8, opts: RenderOpts) !decoder_mod.ImageData {
    _ = io;

    // Le tabelle usano il rendering proporzionale dedicato (look foglio di calcolo).
    if (decoded.* == .csv) {
        var sans = try glyph.Raster.initFamily(gpa, tableTextPx(opts.pointsize), .sans);
        defer sans.deinit();
        return paintTable(gpa, &sans, decoded.csv, opts);
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raster = try glyph.Raster.init(gpa, docTextPx(opts.pointsize));
    defer raster.deinit();

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    _ = try buildRows(gpa, arena, &rows, null, &raster, decoded, name, opts, null);

    return paint(gpa, &raster, rows.items, decoded.textSlice() orelse "", name, opts, transparency_key);
}

/// Metriche della griglia monospazio dell'ultima rasterizzazione, per mappare
/// coordinate pixel ↔ (riga, colonna) — usate da selezione e hit-testing.
pub const Metrics = struct {
    advance: i32,
    line_h: i32,
    pad_x: i32,
    pad_y: i32,
    gutter_cols: i32 = 0,
};

/// Mappatura di una riga visiva di `layoutCode` agli offset in byte nel buffer
/// sorgente `decoded.text`, per tradurre i match di `doc_search` in colonne
/// visive anche con a capo automatico ed espansione dei tab.
pub const RowSpan = struct {
    /// Intervallo di byte `[src_start, src_end)` in `decoded.text` coperto dalla riga.
    src_start: u32,
    src_end: u32,
    /// Numero di colonne visive (codepoint dopo espansione tab) della riga.
    vis_cols: u16 = 0,
    /// Se la riga inizia continuando un `\t` spezzato a capo, spazi residui (1..3)
    /// del tab che apre la riga a `src_start`.
    lead_tab_cols: u8 = 0,
};

/// Stato necessario per l'impaginazione incrementale in coda (`DocLayout.appendText`, #82):
/// conserva il punto di partenza dell'ultima riga logica (potenzialmente
/// incompleta, a metà di `\r\n` o di un carattere UTF-8) e i parametri di
/// wrapping/gutter correnti.
pub const IncrementalState = struct {
    last_line_off: usize,
    last_line_row: usize,
    logical_lines: usize,
    text_len: usize,
    gutter: bool,
    gutter_digits: usize,
    gutter_cols: usize,
    code_cols: usize,
    blank_gutter: []const u8,
    lang: ?highlight.Lang,
    rich_eligible: bool,
};

/// Esito di `DocLayout.appendText`.
pub const AppendResult = union(enum) {
    /// Nessun byte nuovo da impaginare.
    no_change,
    /// Serve un rifacimento completo (es. colonna dei numeri di riga allargata
    /// da 99.999 a 100.000 righe, o superata la soglia `max_rich_bytes`).
    need_full_rebuild,
    /// Impaginazione incrementale completata: indice della prima riga visiva
    /// toccata (tutte le righe precedenti non si sono mosse).
    appended: usize,
};

/// Layout "ritenuto" di un documento a griglia monospazio (testo/codice/markdown):
/// righe visive + raster dei glifi, vivi per tutta la vita del documento. La
/// pittura avviene per viewport (`paintDocViewport`, solo le righe visibili)
/// invece che sull'intero documento: l'apertura costa il layout O(righe), mai
/// l'allocazione/blend di una bitmap alta quanto tutto il file — è il modello di
/// ../viewer (egui), dove solo le righe in vista diventano pixel.
pub const DocLayout = struct {
    /// Allocatore usato per gli array dinamici (`rows_list`, `row_spans_list`).
    gpa: std.mem.Allocator,
    /// Possiede i slice di `Run` di ogni riga, i numeri di riga e le righe con
    /// tab espansi. I run senza tab usano offset nel testo sorgente (`RunText.source`),
    /// mai puntatori grezzi dentro `decoded.text`. La parte tabellare punta invece
    /// dentro `decoded` (stesso contratto di vita: liberata prima di `decoded`).
    arena: std.heap.ArenaAllocator,
    rows_list: std.ArrayList(Row) = .empty,
    row_spans_list: std.ArrayList(RowSpan) = .empty,
    rows: []const Row,
    /// Intervallo sorgente di ogni riga visiva di `rows` (stessa lunghezza per `.text`).
    row_spans: []const RowSpan = &.{},
    /// Rasterizzatore dei glifi: NON posseduto, vive nella `RasterCache` del
    /// chiamante (`mono` per i documenti, `sans` per le tabelle).
    raster: *glyph.Raster,
    /// Dimensioni LOGICHE dell'immagine documento: le stesse che avrebbe la
    /// bitmap completa — scrollbar, selezione e hit-test ragionano su queste.
    width: usize,
    height: usize,
    gutter_cols: usize = 0,
    /// Soglia di larghezza oltre cui la colonna del documento viene centrata
    /// (`max_text_width + 2*pad_x` per il markdown; 0 = sempre ancorato a sinistra).
    center_min_w: u32 = 0,
    /// Stato incrementale per `-f` (presente per documenti `.text`/`.text_partial`).
    inc: ?IncrementalState = null,
    /// Presente SOLO per csv/workbook: in quel caso `rows` è vuoto e la pittura
    /// passa da `paintTableViewport` invece che da `paintDocViewport`.
    table: ?TableLayout = null,
    /// Presente SOLO per il markdown: impaginazione vera (`md_layout`), dipinta
    /// da `paintMdViewport`; `rows` è vuoto. Memoria nell'`arena`.
    md: ?MdScreen = null,

    pub fn deinit(self: *DocLayout) void {
        self.rows_list.deinit(self.gpa);
        self.row_spans_list.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Estende il layout ritenuto con i nuovi byte aggiunti in coda a
    /// `full_text` (modalità `-f`, #82), re-impaginando SOLO dall'ultima riga
    /// logica in poi (così righe spezzate, `\r\n` e sequenze UTF-8 divise tra
    /// due arrivi producono un risultato identico al layout completo).
    /// Aggiorna `rows`, `row_spans`, `height` e `out_lines` in place.
    pub fn appendText(self: *DocLayout, full_text: []const u8, out_lines: *std.ArrayList([]const u8)) !AppendResult {
        const inc = &(self.inc orelse return .need_full_rebuild);
        if (full_text.len < inc.text_len) return .need_full_rebuild;
        if (full_text.len == inc.text_len) return .no_change;

        // Passaggio dalla modalità codice (gutter + sintassi) a plain oltre 2 MB.
        if (inc.rich_eligible and inc.text_len <= max_rich_bytes and full_text.len > max_rich_bytes) {
            return .need_full_rebuild;
        }

        // Controlla se il numero di cifre del gutter si allarga (es. 99.999 → 100.000):
        // in quel caso cambia la larghezza utile di tutte le righe precedenti.
        const added = full_text[inc.text_len..];
        var added_nl: usize = 0;
        for (added) |ch| {
            if (ch == '\n') added_nl += 1;
        }
        const new_total_lines = inc.logical_lines + added_nl;
        if (inc.gutter) {
            const new_digits = lineDigits(new_total_lines);
            if (new_digits != inc.gutter_digits) return .need_full_rebuild;
        }

        const first_changed = inc.last_line_row;
        // Rimuovi le sole righe visive appartenenti all'ultima riga logica
        // precedente (che potrebbe aver ricevuto nuovi byte, `\n`, o la seconda
        // metà di un carattere UTF-8).
        self.rows_list.items.len = first_changed;
        self.row_spans_list.items.len = @min(first_changed, self.row_spans_list.items.len);
        if (out_lines.items.len > first_changed) {
            for (out_lines.items[first_changed..]) |l| self.gpa.free(l);
            out_lines.items.len = first_changed;
        }

        const tail = try layoutCodeRange(
            self.gpa,
            self.arena.allocator(),
            &self.rows_list,
            &self.row_spans_list,
            full_text[inc.last_line_off..],
            inc.last_line_off,
            inc.logical_lines - 1,
            added_nl + 1,
            inc.gutter,
            inc.gutter_digits,
            inc.gutter_cols,
            inc.code_cols,
            inc.blank_gutter,
            inc.lang,
        );

        self.rows = self.rows_list.items;
        self.row_spans = self.row_spans_list.items;
        const n_rows: usize = @max(self.rows.len, 1);
        self.height = @as(usize, @intCast(2 * pad_y)) + n_rows * @as(usize, @intCast(self.raster.lineHeight()));

        try appendOutLines(self.gpa, out_lines, self.rows[first_changed..], full_text, self.gutter_cols);

        inc.last_line_off = tail.last_line_off;
        inc.last_line_row = tail.last_line_row;
        inc.logical_lines = tail.logical_lines;
        inc.text_len = full_text.len;
        return .{ .appended = first_changed };
    }
};

/// Layout ritenuto di una tabella (csv, o foglio attivo di un workbook):
/// larghezze di colonna, colonne numeriche e metriche di riga, calcolati UNA
/// volta per (dati, larghezza, zoom). La pittura avviene per viewport
/// (`paintTableViewport`), quindi non esiste più la bitmap RGB alta quanto tutta
/// la tabella (718 MB di RSS su un csv da 12k righe) né il suo `rgbToRgba`.
///
/// `csv` NON è posseduto: punta dentro `decoded` (stesso contratto di vita del
/// `DocLayout` che lo contiene).
pub const TableLayout = struct {
    csv: decoder_mod.CsvData,
    /// Larghezza in pixel di ogni colonna, padding incluso (memoria dell'arena).
    col_w: []const i32,
    /// Ascissa logica iniziale (pixel) di ogni colonna (`pad_x + gutter_w + Σ col_w`).
    col_x: []const i32 = &.{},
    /// Colonna allineata a destra (contenuto numerico).
    numeric: []const bool,
    /// Altezza di una riga (header e righe dati hanno la stessa altezza).
    row_h: i32,
    /// Larghezza della colonna dei numeri di riga.
    gutter_w: i32,

    /// Numero di righe visive selezionabili (header + righe dati; 0 se vuota).
    pub fn rowCount(self: *const TableLayout) usize {
        return if (self.csv.headers.len == 0) 0 else 1 + self.csv.rows.len;
    }

    /// Celle della riga visiva `row` (0 = header, n = riga dati n-1).
    pub fn rowCells(self: *const TableLayout, row: usize) []const []const u8 {
        return if (row == 0) self.csv.headers else self.csv.rows[row - 1];
    }

    /// Numero di codepoint della riga `row` vista come testo separato da TAB.
    pub fn rowCpLen(self: *const TableLayout, row: usize) i32 {
        const cells = self.rowCells(row);
        var n: i32 = 0;
        for (cells, 0..) |cell, i| {
            if (i > 0) n += 1; // '\t'
            var j: usize = 0;
            while (j < cell.len) {
                const seq = std.unicode.utf8ByteSequenceLength(cell[j]) catch 1;
                j += @min(@as(usize, seq), cell.len - j);
                n += 1;
            }
        }
        return n;
    }

    /// Accoda in `out` i codepoint `[c0, c1)` della riga `row` (celle unite da TAB),
    /// senza allocare in anticipo le stringhe di tutte le righe della tabella.
    pub fn appendRowSlice(self: *const TableLayout, gpa: std.mem.Allocator, out: *std.ArrayList(u8), row: usize, c0: i32, c1: i32) !void {
        if (c1 <= c0) return;
        const cells = self.rowCells(row);
        var col: i32 = 0;
        for (cells, 0..) |cell, ci| {
            if (ci > 0) {
                if (col >= c0 and col < c1) try out.append(gpa, '\t');
                col += 1;
                if (col >= c1) return;
            }
            var j: usize = 0;
            while (j < cell.len) {
                const seq = std.unicode.utf8ByteSequenceLength(cell[j]) catch 1;
                const step = @min(@as(usize, seq), cell.len - j);
                if (col >= c0 and col < c1) try out.appendSlice(gpa, cell[j .. j + step]);
                j += step;
                col += 1;
                if (col >= c1) return;
            }
        }
    }
};

/// Layout ritenuto per `paintDocViewport`, senza dipingere nulla: righe di testo
/// per selezione/copia (allocate con `gpa` in `out_lines`, del chiamante) e
/// metriche della griglia. Le tabelle (csv/workbook) hanno un layout ritenuto
/// dedicato. Per il markdown, `md_blocks` sono i blocchi già analizzati del suo
/// sorgente (`MdParsed`); null = si analizza qui.
pub fn layoutDoc(gpa: std.mem.Allocator, cache: *glyph.RasterCache, decoded: *const decoder_mod.Decoded, name: []const u8, opts: RenderOpts, md_blocks: ?[]const md_layout.Block, out_lines: *std.ArrayList([]const u8), out_metrics: *Metrics) !DocLayout {
    // Tabelle (csv / foglio attivo di un workbook): layout ritenuto dedicato.
    const table_csv: ?decoder_mod.CsvData = switch (decoded.*) {
        .csv => |c| c,
        .workbook => |w| w.activeCsv(),
        else => null,
    };
    if (table_csv) |c| return layoutTableDoc(gpa, cache, c, opts, out_lines, out_metrics);
    if (decoded.* == .markdown) return layoutMarkdownDoc(gpa, cache, decoded.markdown.content, md_blocks, opts, out_lines, out_metrics);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const raster = try cache.get(gpa, docTextPx(opts.pointsize), .mono);

    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(gpa);
    var row_spans: std.ArrayList(RowSpan) = .empty;
    errdefer row_spans.deinit(gpa);
    var inc_state: ?IncrementalState = null;
    const gutter_cols = try buildRows(gpa, arena, &rows, &row_spans, raster, decoded, name, opts, &inc_state);
    const src_text = decoded.textSlice() orelse "";

    try appendOutLines(gpa, out_lines, rows.items, src_text, gutter_cols);
    out_metrics.* = .{ .advance = raster.advance, .line_h = raster.lineHeight(), .pad_x = pad_x, .pad_y = pad_y, .gutter_cols = @intCast(gutter_cols) };

    const width: usize = @max(opts.width, 2 * @as(usize, @intCast(pad_x)) + 1);
    const n_rows: usize = @max(rows.items.len, 1);
    const height: usize = @as(usize, @intCast(2 * pad_y)) + n_rows * @as(usize, @intCast(raster.lineHeight()));
    return .{
        .gpa = gpa,
        .arena = arena_state,
        .rows_list = rows,
        .row_spans_list = row_spans,
        .rows = rows.items,
        .row_spans = row_spans.items,
        .raster = raster,
        .width = width,
        .height = height,
        .gutter_cols = gutter_cols,
        .inc = inc_state,
    };
}

/// Accoda in `out_lines` il testo selezionabile delle `new_rows` (escluso il
/// gutter), risolvendo gli offset in `src_text`.
fn appendOutLines(gpa: std.mem.Allocator, out_lines: *std.ArrayList([]const u8), new_rows: []const Row, src_text: []const u8, gutter_cols: usize) !void {
    try out_lines.ensureUnusedCapacity(gpa, new_rows.len);
    for (new_rows) |row| {
        const start_idx: usize = if (gutter_cols > 0 and row.len > 0) 1 else 0;
        var n: usize = 0;
        for (row[start_idx..]) |run| n += run.slice(src_text).len;
        const line = try gpa.alloc(u8, n);
        var k: usize = 0;
        for (row[start_idx..]) |run| {
            const s = run.slice(src_text);
            @memcpy(line[k..][0..s.len], s);
            k += s.len;
        }
        out_lines.appendAssumeCapacity(line);
    }
}

/// Layout ritenuto di una tabella: metriche + larghezze di colonna campionate.
/// Non dipinge nulla (ci pensa `paintTableViewport`, riga per riga) e non alloca
/// le righe testuali in `out_lines`: selezione e copia leggono direttamente dal
/// `TableLayout` on-demand, evitando fino a 100k allocazioni a ogni apertura/zoom.
fn layoutTableDoc(gpa: std.mem.Allocator, cache: *glyph.RasterCache, c: decoder_mod.CsvData, opts: RenderOpts, out_lines: *std.ArrayList([]const u8), out_metrics: *Metrics) !DocLayout {
    _ = out_lines;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const raster = try cache.get(gpa, tableTextPx(opts.pointsize), .sans);
    const row_h: i32 = raster.lineHeight() + row_extra;

    // La selezione mappa la riga ma non il carattere esatto (font proporzionale):
    // `advance` resta il valore convenzionale storico.
    out_metrics.* = .{ .advance = 8, .line_h = row_h, .pad_x = pad_x, .pad_y = pad_y, .gutter_cols = 0 };

    if (c.headers.len == 0) {
        return .{
            .gpa = gpa,
            .arena = arena_state,
            .rows = &.{},
            .raster = raster,
            .width = @max(opts.width, 2 * @as(usize, @intCast(pad_x)) + 1),
            .height = @intCast(2 * pad_y + row_h),
            .table = .{ .csv = c, .col_w = &.{}, .numeric = &.{}, .row_h = row_h, .gutter_w = 0 },
        };
    }

    const cm = try measureColumns(arena, raster, c);
    const col_x = try arena.alloc(i32, cm.col_w.len);
    var acc_x: i32 = pad_x + cm.gutter_w;
    for (cm.col_w, 0..) |wd, ci| {
        col_x[ci] = acc_x;
        acc_x += wd;
    }
    const n_visual: i32 = 1 + @as(i32, @intCast(c.rows.len));
    return .{
        .gpa = gpa,
        .arena = arena_state,
        .rows = &.{},
        .raster = raster,
        .width = @max(opts.width, @as(usize, @intCast(cm.content_w))),
        .height = @intCast(2 * pad_y + n_visual * row_h),
        .table = .{ .csv = c, .col_w = cm.col_w, .col_x = col_x, .numeric = cm.numeric, .row_h = row_h, .gutter_w = cm.gutter_w },
    };
}

/// Dipinge nel buffer RGBA della finestra (W×H) la porzione visibile del
/// documento: fondo = key di trasparenza con alpha 0 (vetro), poi SOLO le righe
/// che intersecano il viewport. `off_y`/`x_src`/`x_dst` vengono da
/// `compose.textBlitGeom` — la stessa geometria di selezione e hit-test, così i
/// tre non possono divergere. Costo per frame: O(glifi visibili).
pub fn paintDocViewport(dl: *DocLayout, src_text: []const u8, buf: []u8, W: u32, H: u32, off_y: u32, x_src: u32, x_dst: u32, th: *const ui_theme.Theme) !void {
    // Fondo: key trasparente ovunque (margini oltre il documento = vetro). Il
    // buffer è allineato a 4 (composited_rgba), quindi si riempie a word: un
    // `@memset` u32 al posto del loop scalare byte-per-byte. Byte order R,G,B,A
    // → in little-endian la word è r | g<<8 | b<<16 | 0<<24.
    {
        const key: u32 = @as(u32, transparency_key.r) | (@as(u32, transparency_key.g) << 8) | (@as(u32, transparency_key.b) << 16);
        const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
        @memset(words, key);
    }
    const line_h = dl.raster.lineHeight();
    const advance = dl.raster.advance;
    if (line_h <= 0 or advance <= 0) return;
    const off_y_i: i32 = @intCast(off_y);
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const dx: i32 = @as(i32, @intCast(x_dst)) - @as(i32, @intCast(x_src));

    // Pannello di sfondo e linea divisoria per i numeri di riga (gutter stile editor IDE)
    if (dl.gutter_cols > 0) {
        const gutter_px: i32 = pad_x + @as(i32, @intCast(dl.gutter_cols)) * advance - @divTrunc(advance, 2);
        const gx_end = std.math.clamp(gutter_px + dx, 0, Wi);
        if (gx_end > 0) {
            const g_bg = th.doc_gutter_bg;
            const border_col = th.doc_gutter_border;
            // Riempimento a word u32 per riga (memset), non 4 byte per pixel: il
            // gutter viene ridipinto a ogni frame di scroll su tutta l'altezza.
            const bg_w: u32 = @as(u32, g_bg.r) | (@as(u32, g_bg.g) << 8) | (@as(u32, g_bg.b) << 16) | (0xFF << 24);
            const border_w: u32 = @as(u32, border_col.r) | (@as(u32, border_col.g) << 8) | (@as(u32, border_col.b) << 16) | (0xFF << 24);
            const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
            const fill_w: usize = @intCast(gx_end - 1);
            const stride: usize = @intCast(W);
            var py: usize = 0;
            while (py < @as(usize, @intCast(Hi))) : (py += 1) {
                const row = words[py * stride ..][0..stride];
                @memset(row[0..fill_w], bg_w);
                if (fill_w < stride) row[fill_w] = border_w;
            }
        }
    }

    // Prima riga che interseca il viewport (le righe partono a pad_y + r*line_h).
    const first: usize = if (off_y_i > pad_y) @intCast(@divTrunc(off_y_i - pad_y, line_h)) else 0;
    const g_bg = th.doc_gutter_bg;
    var r: usize = first;
    while (r < dl.rows.len) : (r += 1) {
        const y_doc: i32 = pad_y + @as(i32, @intCast(r)) * line_h;
        if (y_doc - off_y_i >= Hi) break;
        const baseline = y_doc + dl.raster.ascent - off_y_i;
        var col: i32 = 0;
        run_loop: for (dl.rows[r], 0..) |run, run_idx| {
            const is_gutter_run = dl.gutter_cols > 0 and run_idx == 0;
            const run_col = roleColor(th, run.role);
            const lut = if (is_gutter_run)
                glyph.RunLut.init(g_bg, run_col, true)
            else
                glyph.RunLut.initGlass(transparency_key, th.doc_aa_bg, run_col);
            const run_text = run.slice(src_text);
            var i: usize = 0;
            while (i < run_text.len) {
                const seq = std.unicode.utf8ByteSequenceLength(run_text[i]) catch 1;
                const end = @min(i + seq, run_text.len);
                const cp: u32 = utf8_lossy.decode(run_text[i..end]) orelse run_text[i];
                const pen_x = pad_x + col * advance + dx;
                col += 1;
                i = end;
                if (pen_x >= Wi) break :run_loop; // resto della riga fuori a destra
                if (pen_x + advance < 0) continue; // ancora fuori a sinistra
                try drawCodepointRgba(dl.raster, buf, Wi, Hi, pen_x, baseline, run.style, cp, run_col, &lut);
            }
        }
    }
}

/// Dipinge nel buffer RGBA della finestra (W×H) la porzione visibile di una
/// tabella: sfondo, zebra, gridline, header ancorato in cima (`header_band`) e
/// testo delle SOLE righe che intersecano il viewport. Scrive direttamente a
/// word u32 nel frame — niente bitmap intermedia alta quanto la tabella, niente
/// `rgbToRgba`. `off_y`/`x_src`/`x_dst` vengono da `compose.textBlitGeom`, la
/// stessa geometria di selezione, evidenziazione riga e hit-test: la riga r sta
/// a y = pad_y + (1 + r) * row_h nello spazio LOGICO, come nella vecchia bitmap.
pub fn paintTableViewport(dl: *DocLayout, buf: []u8, W: u32, H: u32, off_y: u32, x_src: u32, x_dst: u32, header_band: u32, th: *const ui_theme.Theme) !void {
    if (dl.table == null) return;
    const tl = &dl.table.?;
    const raster = dl.raster;

    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const src_w: i32 = @intCast(dl.width);
    const src_h: i32 = @intCast(dl.height);
    const xd: i32 = @intCast(x_dst);
    const xs: i32 = @intCast(x_src);
    const off_i: i32 = @intCast(off_y);
    // Banda header ancorata: quelle righe di destinazione campionano il
    // documento SENZA scroll, esattamente come faceva `composeTextFrame`.
    const hb: i32 = @min(@as(i32, @intCast(header_band)), Hi);
    const copy_w: i32 = @min(src_w, Wi);
    const dx: i32 = xd - xs; // da x logica dell'immagine tabella a x nella finestra
    const cx0: i32 = @max(xd, 0);
    const cx1: i32 = @min(xd + copy_w, Wi);

    const row_h = tl.row_h;
    // Linee visive: 1 (header) + righe dati; senza colonne la tabella è un
    // riquadro con la sola scritta "(tabella vuota)".
    const n_visual: i32 = if (tl.col_w.len == 0) 1 else 1 + @as(i32, @intCast(tl.csv.rows.len));
    const body_bot: i32 = pad_y + n_visual * row_h;

    const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
    const stride: usize = @intCast(W);

    // 1) Fondo per riga di destinazione: azzeramento (margini e area oltre la
    //    tabella restano vetro, alpha 0) e poi un solo memset a word con il
    //    colore della riga logica corrispondente (header / zebra / normale).
    var py: i32 = 0;
    while (py < Hi) : (py += 1) {
        const row = words[@as(usize, @intCast(py)) * stride ..][0..stride];
        @memset(row, 0);
        if (cx1 <= cx0) continue;
        const sy: i32 = if (py < hb) py else py + off_i;
        if (sy < 0 or sy >= src_h) continue;
        @memset(row[@intCast(cx0)..@intCast(cx1)], tableRowBgWord(sy, row_h, n_visual, tl.col_w.len == 0, th));
    }

    // Tabella senza colonne: solo la scritta segnaposto.
    if (tl.col_w.len == 0) {
        const lut = glyph.RunLut.init(th.table_bg, th.doc_fg, true);
        try drawTextRgbaClip(raster, buf, Wi, cx0, cx1, 0, Hi, pad_x + dx, pad_y + raster.ascent, .regular, "(tabella vuota)", th.doc_fg, Wi, &lut);
        return;
    }

    // 2) Gridline verticali ai confini di colonna (1 px, colore della griglia).
    {
        const grid_w = opaqueWord(th.table_grid);
        var gx: i32 = pad_x + tl.gutter_w;
        var bi: usize = 0;
        while (true) {
            const wx = gx - 1 + dx;
            if (wx >= cx1) break; // i confini successivi sono ancora più a destra
            if (wx >= cx0) {
                var py2: i32 = 0;
                while (py2 < Hi) : (py2 += 1) {
                    const sy: i32 = if (py2 < hb) py2 else py2 + off_i;
                    if (sy < pad_y or sy >= body_bot) continue;
                    words[@as(usize, @intCast(py2)) * stride + @as(usize, @intCast(wx))] = grid_w;
                }
            }
            if (bi >= tl.col_w.len) break;
            gx += tl.col_w[bi];
            bi += 1;
        }
    }

    // 3) Testo delle sole linee che intersecano il viewport. `text_dy` è lo
    //    stesso scarto baseline della bitmap, così i glifi non si spostano.
    const text_dy = @divTrunc(row_extra, 2) + raster.ascent;
    var line: i32 = if (off_i + hb > pad_y) @divFloor(off_i + hb - pad_y, row_h) else 0;
    if (line < 0) line = 0;
    while (line < n_visual) : (line += 1) {
        const y_doc = pad_y + line * row_h;
        if (y_doc - off_i >= Hi) break;
        try paintTableLine(tl, raster, buf, Wi, dx, cx0, cx1, hb, Hi, line, y_doc + text_dy - off_i, th);
    }
    // 4) Header ancorato: ridisegnato non scrollato dentro la sola banda in alto.
    if (hb > 0) {
        try paintTableLine(tl, raster, buf, Wi, dx, cx0, cx1, 0, hb, 0, pad_y + text_dy, th);
    }
}

/// Colore di fondo (word RGBA opaca) della riga di pixel LOGICA `sy`: barra
/// d'intestazione, sua sottolineatura, zebra delle righe dispari o fondo pieno.
fn tableRowBgWord(sy: i32, row_h: i32, n_visual: i32, empty: bool, th: *const ui_theme.Theme) u32 {
    if (empty) return opaqueWord(th.table_bg);
    const body_bot = pad_y + n_visual * row_h;
    if (sy < pad_y or sy >= body_bot) return opaqueWord(th.table_bg);
    if (sy == pad_y + row_h - 1) return opaqueWord(th.table_grid); // sottolineatura header
    const line = @divTrunc(sy - pad_y, row_h);
    if (line == 0) return opaqueWord(th.table_header_bg);
    const ri = line - 1;
    return opaqueWord(if (@mod(ri, 2) == 1) th.table_zebra else th.table_bg);
}

/// Word RGBA opaca (byte order R,G,B,A → little-endian r | g<<8 | b<<16 | ff<<24).
inline fn opaqueWord(color: Rgb) u32 {
    return @as(u32, color.r) | (@as(u32, color.g) << 8) | (@as(u32, color.b) << 16) | (@as(u32, 0xff) << 24);
}

/// Testo di una linea visiva della tabella (0 = header, n = riga dati n-1):
/// numero di riga nel gutter + celle, clippato al rettangolo del viewport.
fn paintTableLine(tl: *const TableLayout, raster: *glyph.Raster, buf: []u8, Wi: i32, dx: i32, cx0: i32, cx1: i32, cy0: i32, cy1: i32, line: i32, base: i32, th: *const ui_theme.Theme) !void {
    const is_header = line == 0;
    const row_bg = if (is_header) th.table_header_bg else if (@mod(line - 1, 2) == 1) th.table_zebra else th.table_bg;
    const gutter_lut = glyph.RunLut.init(row_bg, th.table_gutter, true);
    var nb: [24]u8 = undefined;
    const gtext: []const u8 = if (is_header) "#" else (std.fmt.bufPrint(&nb, "{d}", .{line}) catch "");
    try drawCellTextRgba(raster, buf, Wi, dx, cx0, cx1, cy0, cy1, pad_x, tl.gutter_w, base, if (is_header) .bold else .regular, gtext, th.table_gutter, true, &gutter_lut);

    var x: i32 = pad_x + tl.gutter_w;
    if (is_header) {
        const th_lut = glyph.RunLut.init(row_bg, th.table_th, true);
        for (tl.col_w, 0..) |wd, i| {
            if (x + dx >= cx1) break; // resto della riga fuori a destra
            const cell = if (i < tl.csv.headers.len) tl.csv.headers[i] else "";
            try drawCellTextRgba(raster, buf, Wi, dx, cx0, cx1, cy0, cy1, x, wd, base, .bold, cell, th.table_th, false, &th_lut);
            x += wd;
        }
        return;
    }
    const fg_lut = glyph.RunLut.init(row_bg, th.doc_fg, true);
    const row = tl.csv.rows[@intCast(line - 1)];
    for (tl.col_w, 0..) |wd, i| {
        if (x + dx >= cx1) break;
        const cell = if (i < row.len) row[i] else "";
        try drawCellTextRgba(raster, buf, Wi, dx, cx0, cx1, cy0, cy1, x, wd, base, .regular, cell, th.doc_fg, tl.numeric[i], &fg_lut);
        x += wd;
    }
}

/// Come `drawCellText` ma su buffer RGBA e con clipping esplicito: `cell_x` e
/// `cell_w` sono in coordinate LOGICHE della tabella, `dx` le porta nel frame.
fn drawCellTextRgba(raster: *glyph.Raster, buf: []u8, Wi: i32, dx: i32, cx0: i32, cx1: i32, cy0: i32, cy1: i32, cell_x: i32, cell_w: i32, base: i32, style: glyph.Style, s: []const u8, color: Rgb, right: bool, lut: *const glyph.RunLut) !void {
    if (s.len == 0) return;
    const avail = cell_w - 2 * cell_pad_x;
    const tw = try measureText(raster, style, s);
    const max_x = cell_x + cell_w - cell_pad_x;
    const start_x = if (right and tw <= avail)
        cell_x + cell_w - cell_pad_x - tw
    else
        cell_x + cell_pad_x;
    try drawTextRgbaClip(raster, buf, Wi, cx0, cx1, cy0, cy1, start_x + dx, base, style, s, color, max_x + dx, lut);
}

/// Disegna `s` in RGBA dalla penna `x` (baseline `base`), troncando a `max_x` e
/// clippando al rettangolo [cx0,cx1)×[cy0,cy1) del frame.
fn drawTextRgbaClip(raster: *glyph.Raster, buf: []u8, Wi: i32, cx0: i32, cx1: i32, cy0: i32, cy1: i32, x: i32, base: i32, style: glyph.Style, s: []const u8, color: Rgb, max_x: i32, lut: *const glyph.RunLut) !void {
    var pen: i32 = x;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + seq, s.len);
        const cp: u32 = utf8_lossy.decode(s[i..end]) orelse s[i];
        const g = try raster.getGlyph(style, cp);
        if (pen + g.advance > max_x) break;
        if (pen >= cx1) break;
        if (pen + g.advance > cx0) {
            try drawCodepointRgbaClip(raster, buf, Wi, cx0, cx1, cy0, cy1, pen, base, style, cp, color, lut);
        }
        pen += g.advance;
        i = end;
    }
}

/// Come `drawCodepointRgba` ma su fondo OPACO (tabelle): niente color-key —
/// il pixel toccato resta opaco, perché lo sfondo tabellare non è vetro.
fn drawCodepointRgbaClip(raster: *glyph.Raster, buf: []u8, buf_w: i32, x0: i32, x1: i32, y0: i32, y1: i32, pen_x: i32, baseline_y: i32, style: glyph.Style, cp: u32, color: Rgb, lut: *const glyph.RunLut) !void {
    const g = try raster.getGlyph(style, cp);
    if (g.bitmap.len == 0) return;
    const words: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    const gx0 = pen_x + g.xoff;
    const gy0 = baseline_y + g.yoff;
    var gy: i32 = 0;
    while (gy < g.h) : (gy += 1) {
        const py = gy0 + gy;
        if (py < y0 or py >= y1) continue;
        var gx: i32 = 0;
        while (gx < g.w) : (gx += 1) {
            const px = gx0 + gx;
            if (px < x0 or px >= x1) continue;
            const cov = g.bitmap[@intCast(gy * g.w + gx)];
            if (cov == 0) continue;
            const widx: usize = @intCast(py * buf_w + px);
            if (words[widx] == lut.bg_word) {
                words[widx] = lut.px[cov];
            } else {
                const idx = widx * 4;
                glyph.blend(buf[idx .. idx + 3], color, cov);
                buf[idx + 3] = 255;
            }
        }
    }
}

/// Come `Raster.drawCodepoint` ma su buffer RGBA (stride 4): usa `RunLut` sul
/// caso comune (sfondo uniforme) e ripiega su `glyph.blend` in caso di sovrapposizione.
fn drawCodepointRgba(raster: *glyph.Raster, buf: []u8, buf_w: i32, buf_h: i32, pen_x: i32, baseline_y: i32, style: glyph.Style, cp: u32, color: Rgb, lut: *const glyph.RunLut) !void {
    const g = try raster.getGlyph(style, cp);
    if (g.bitmap.len == 0) return;
    const words: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    const gx0 = pen_x + g.xoff;
    const gy0 = baseline_y + g.yoff;
    var gy: i32 = 0;
    while (gy < g.h) : (gy += 1) {
        const py = gy0 + gy;
        if (py < 0 or py >= buf_h) continue;
        var gx: i32 = 0;
        while (gx < g.w) : (gx += 1) {
            const px = gx0 + gx;
            if (px < 0 or px >= buf_w) continue;
            const cov = g.bitmap[@intCast(gy * g.w + gx)];
            if (cov == 0) continue;
            const widx: usize = @intCast(py * buf_w + px);
            if (words[widx] == lut.bg_word) {
                words[widx] = lut.px[cov];
            } else {
                const idx = widx * 4;
                glyph.blend(buf[idx .. idx + 3], color, cov);
                if (!(buf[idx] == transparency_key.r and buf[idx + 1] == transparency_key.g and buf[idx + 2] == transparency_key.b)) buf[idx + 3] = 255;
            }
        }
    }
}

/// Costruisce le righe visive (run posizionati) del contenuto decodificato.
/// Condiviso dal percorso CPU (composizione diretta) e da quello GPU (quad).
fn buildRows(rows_alloc: std.mem.Allocator, arena: std.mem.Allocator, rows: *std.ArrayList(Row), row_spans: ?*std.ArrayList(RowSpan), raster: *glyph.Raster, decoded: *const decoder_mod.Decoded, name: []const u8, opts: RenderOpts, inc_out: ?*?IncrementalState) !usize {
    switch (decoded.*) {
        .text, .text_partial => {
            const t = decoded.textSlice().?;
            const rich_eligible = isCodeLike(name);
            const rich = t.len <= max_rich_bytes and rich_eligible;
            const lang: ?highlight.Lang = if (rich) highlight.langForExt(extOf(name)) else null;
            return try layoutCode(rows_alloc, arena, rows, row_spans, raster, t, opts, rich, lang, rich_eligible, inc_out);
        },
        .csv => |c| {
            try layoutTable(rows_alloc, arena, rows, c);
            return 0;
        },
        .workbook => |w| {
            try layoutTable(rows_alloc, arena, rows, w.activeCsv());
            return 0;
        },
        .markdown => |m| {
            try layoutMarkdown(rows_alloc, arena, rows, raster, m.content, opts);
            return 0;
        },
        else => return error.UnsupportedContent,
    }
}

// --- Percorso GPU: atlante + quad texturati ---------------------------------

/// Vertice per la pipeline testo: posizione schermo (px), UV nell'atlante e
/// colore. Corrisponde a `src/shaders/text.vert`.
pub const Vertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    r: f32,
    g: f32,
    b: f32,
};

/// Geometria del testo per la GPU: due triangoli per glifo, l'atlante da caricare
/// come texture, e le dimensioni finali dell'immagine.
pub const TextMesh = struct {
    vertices: []Vertex,
    atlas: glyph.Atlas,
    width: usize,
    height: usize,

    pub fn deinit(self: *TextMesh, gpa: std.mem.Allocator) void {
        gpa.free(self.vertices);
        self.atlas.deinit();
    }
};

/// Colore di sfondo del documento come clear color RGBA normalizzato (key `#080810`).
pub const clear_bg = [4]f32{
    @as(f32, @floatFromInt(transparency_key.r)) / 255.0,
    @as(f32, @floatFromInt(transparency_key.g)) / 255.0,
    @as(f32, @floatFromInt(transparency_key.b)) / 255.0,
    1.0,
};

/// Costruisce la geometria dei quad glifo per il rendering su GPU: stesso layout
/// del percorso CPU, ma emette vertici texturati anziché comporre i pixel.
pub fn buildTextMesh(gpa: std.mem.Allocator, decoded: *const decoder_mod.Decoded, name: []const u8, opts: RenderOpts) !TextMesh {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raster = try glyph.Raster.init(gpa, docTextPx(opts.pointsize));
    defer raster.deinit();

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    _ = try buildRows(gpa, arena, &rows, null, &raster, decoded, name, opts, null);
    const src_text = decoded.textSlice() orelse "";

    // Assicura che tutti i glifi usati siano in cache prima di impacchettarli.
    for (rows.items) |row| {
        for (row) |run| {
            const rtxt = run.slice(src_text);
            var i: usize = 0;
            while (i < rtxt.len) {
                const seq = std.unicode.utf8ByteSequenceLength(rtxt[i]) catch 1;
                const end = @min(i + seq, rtxt.len);
                const cp: u32 = utf8_lossy.decode(rtxt[i..end]) orelse rtxt[i];
                _ = try raster.getGlyph(run.style, cp);
                i = end;
            }
        }
    }

    var atlas = try glyph.buildAtlas(&raster);
    errdefer atlas.deinit();

    const line_h = raster.lineHeight();
    const advance = raster.advance;
    const width: usize = @max(opts.width, 2 * @as(usize, @intCast(pad_x)) + 1);
    const n_rows: usize = @max(rows.items.len, 1);
    const height: usize = @as(usize, @intCast(2 * pad_y)) + n_rows * @as(usize, @intCast(line_h));

    const aw: f32 = @floatFromInt(atlas.w);
    const ah: f32 = @floatFromInt(atlas.h);

    var verts: std.ArrayList(Vertex) = .empty;
    errdefer verts.deinit(gpa);

    for (rows.items, 0..) |row, r| {
        const baseline = pad_y + @as(i32, @intCast(r)) * line_h + raster.ascent;
        var col: i32 = 0;
        for (row) |run| {
            const rtxt = run.slice(src_text);
            const rc = roleColor(opts.theme, run.role);
            const cr: f32 = @as(f32, @floatFromInt(rc.r)) / 255.0;
            const cg: f32 = @as(f32, @floatFromInt(rc.g)) / 255.0;
            const cb: f32 = @as(f32, @floatFromInt(rc.b)) / 255.0;
            var i: usize = 0;
            while (i < rtxt.len) {
                const seq = std.unicode.utf8ByteSequenceLength(rtxt[i]) catch 1;
                const end = @min(i + seq, rtxt.len);
                const cp: u32 = utf8_lossy.decode(rtxt[i..end]) orelse rtxt[i];
                i = end;
                const pen_x = pad_x + col * advance;
                col += 1;
                const ag = atlas.get(run.style, cp) orelse continue;
                if (ag.w == 0 or ag.h == 0) continue;

                const x0: f32 = @floatFromInt(pen_x + ag.xoff);
                const y0: f32 = @floatFromInt(baseline + ag.yoff);
                const x1 = x0 + @as(f32, @floatFromInt(ag.w));
                const y1 = y0 + @as(f32, @floatFromInt(ag.h));
                const su0: f32 = @as(f32, @floatFromInt(ag.ax)) / aw;
                const sv0: f32 = @as(f32, @floatFromInt(ag.ay)) / ah;
                const su1: f32 = @as(f32, @floatFromInt(ag.ax + ag.w)) / aw;
                const sv1: f32 = @as(f32, @floatFromInt(ag.ay + ag.h)) / ah;

                const tl = Vertex{ .x = x0, .y = y0, .u = su0, .v = sv0, .r = cr, .g = cg, .b = cb };
                const tr = Vertex{ .x = x1, .y = y0, .u = su1, .v = sv0, .r = cr, .g = cg, .b = cb };
                const bl = Vertex{ .x = x0, .y = y1, .u = su0, .v = sv1, .r = cr, .g = cg, .b = cb };
                const br = Vertex{ .x = x1, .y = y1, .u = su1, .v = sv1, .r = cr, .g = cg, .b = cb };
                try verts.appendSlice(gpa, &.{ tl, tr, bl, tr, br, bl });
            }
        }
    }

    return .{
        .vertices = try verts.toOwnedSlice(gpa),
        .atlas = atlas,
        .width = width,
        .height = height,
    };
}

// --- Composizione dell'immagine ---------------------------------------------

/// Dipinge le righe visive in un buffer RGB: sfondo pieno, poi i glifi di ogni
/// run fusi sopra secondo la loro copertura. Griglia monospazio (una colonna per
/// codepoint), altezza determinata dal numero di righe.
fn paint(gpa: std.mem.Allocator, raster: *glyph.Raster, rows: []const Row, src_text: []const u8, name: []const u8, opts: RenderOpts, bg_color: Rgb) !decoder_mod.ImageData {
    const line_h = raster.lineHeight();
    const advance = raster.advance;
    const width: usize = @max(opts.width, 2 * @as(usize, @intCast(pad_x)) + 1);
    const n_rows: usize = @max(rows.len, 1);
    const height: usize = @as(usize, @intCast(2 * pad_y)) + n_rows * @as(usize, @intCast(line_h));

    const pixels = try gpa.alignedAlloc(u8, .@"4", width * height * 4);
    errdefer gpa.free(pixels);
    fillBackground(pixels, bg_color);

    const w_i: i32 = @intCast(width);
    const h_i: i32 = @intCast(height);
    for (rows, 0..) |row, r| {
        const baseline = pad_y + @as(i32, @intCast(r)) * line_h + raster.ascent;
        var col: i32 = 0;
        for (row) |run| {
            const rtxt = run.slice(src_text);
            const run_col = roleColor(opts.theme, run.role);
            var i: usize = 0;
            while (i < rtxt.len) {
                const seq = std.unicode.utf8ByteSequenceLength(rtxt[i]) catch 1;
                const end = @min(i + seq, rtxt.len);
                const cp: u32 = utf8_lossy.decode(rtxt[i..end]) orelse rtxt[i];
                const pen_x = pad_x + col * advance;
                try raster.drawCodepoint(pixels, w_i, h_i, pen_x, baseline, run.style, cp, run_col);
                col += 1;
                i = end;
            }
        }
    }

    const name_dup = try gpa.dupe(u8, name);
    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
        .name = name_dup,
    };
}

fn fillBackground(pixels: []u8, color: Rgb) void {
    var i: usize = 0;
    while (i + 4 <= pixels.len) : (i += 4) {
        pixels[i + 0] = color.r;
        pixels[i + 1] = color.g;
        pixels[i + 2] = color.b;
        pixels[i + 3] = 255;
    }
}

// --- Rendering tabellare proporzionale (look "foglio di calcolo") -----------
// A differenza di `paint` (griglia monospazio), qui il testo è proporzionale
// (Liberation Sans via `glyph.Family.sans`): colonne misurate in PIXEL, gridline
// disegnate a 1px, celle con padding e allineamento numerico a destra. È il path
// CPU di default per le tabelle; il path GPU resta la griglia monospazio.

const cell_pad_x: i32 = 12; // padding orizzontale dentro le celle
const row_extra: i32 = 8; // altezza extra per riga (respiro verticale)
const max_col_px: i32 = 380; // larghezza massima di una colonna

/// Riempie il rettangolo [x0,x1)×[y0,y1) con `color` (clampato al buffer).
fn fillRect(pixels: []u8, w: usize, h: usize, x0: i32, y0: i32, x1: i32, y1: i32, color: Rgb) void {
    var y: i32 = @max(y0, 0);
    const ymax: i32 = @min(y1, @as(i32, @intCast(h)));
    const xa: i32 = @max(x0, 0);
    const xb: i32 = @min(x1, @as(i32, @intCast(w)));
    while (y < ymax) : (y += 1) {
        var x: i32 = xa;
        const base = @as(usize, @intCast(y)) * w * 4;
        while (x < xb) : (x += 1) {
            const idx = base + @as(usize, @intCast(x)) * 4;
            pixels[idx + 0] = color.r;
            pixels[idx + 1] = color.g;
            pixels[idx + 2] = color.b;
            pixels[idx + 3] = 255;
        }
    }
}

/// Larghezza in pixel di `s` nella faccia `style` (somma degli avanzamenti).
fn measureText(raster: *glyph.Raster, style: glyph.Style, s: []const u8) !i32 {
    var wsum: i32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + seq, s.len);
        const cp: u32 = utf8_lossy.decode(s[i..end]) orelse s[i];
        const g = try raster.getGlyph(style, cp);
        wsum += g.advance;
        i = end;
    }
    return wsum;
}

/// Disegna `s` a partire da `x` (baseline `baseline`), avanzando la penna per
/// glifo; si ferma prima di superare `max_x` (troncamento a destra della cella).
fn drawText(raster: *glyph.Raster, pixels: []u8, w: i32, h: i32, x: i32, baseline: i32, style: glyph.Style, s: []const u8, color: Rgb, max_x: i32) !void {
    var pen: i32 = x;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + seq, s.len);
        const cp: u32 = utf8_lossy.decode(s[i..end]) orelse s[i];
        const g = try raster.getGlyph(style, cp);
        if (pen + g.advance > max_x) break;
        try raster.drawCodepoint(pixels, w, h, pen, baseline, style, cp, color);
        pen += g.advance;
        i = end;
    }
}

/// Una cella è numerica se `s` (trimmato) è un numero (per allineamento a destra).
fn cellIsNumeric(s: []const u8) bool {
    return numericTrimmed(std.mem.trim(u8, s, " \t"));
}

/// Come `cellIsNumeric` su testo già trimmato. Un pre-filtro sui caratteri
/// precede `parseFloat`: nelle tabelle reali la maggior parte delle celle è
/// testo, e il parse completo era il costo dominante della misura delle colonne.
/// Restano escluse le forme che iniziano per lettera ("inf", "nan"): irrilevanti
/// per l'allineamento di una colonna di un foglio di calcolo.
fn numericTrimmed(t: []const u8) bool {
    if (t.len == 0) return false;
    switch (t[0]) {
        '0'...'9', '+', '-', '.' => {},
        else => return false,
    }
    for (t) |ch| switch (ch) {
        '0'...'9', '+', '-', '.', '_', 'a'...'d', 'A'...'D', 'e', 'E', 'f', 'F', 'p', 'P', 'x', 'X' => {},
        else => return false,
    };
    _ = std.fmt.parseFloat(f64, t) catch return false;
    return true;
}

/// Misure di colonna di una tabella: larghezze (padding incluso), colonne
/// numeriche, gutter e larghezza naturale totale. Le larghezze e la numericità
/// sono stimate su un CAMPIONE (header + prime `table_sample_rows` righe): su un
/// csv da 12k righe misurare ogni cella costa quanto rasterizzare la tabella.
/// `col_w` e `numeric` sono allocati con `alloc` (arena o gpa del chiamante).
const ColMetrics = struct {
    col_w: []i32,
    numeric: []bool,
    gutter_w: i32,
    content_w: i32,
};

fn measureColumns(alloc: std.mem.Allocator, raster: *glyph.Raster, c: decoder_mod.CsvData) !ColMetrics {
    const ncols = c.headers.len;
    const col_w = try alloc.alloc(i32, ncols);
    errdefer alloc.free(col_w);
    const numeric = try alloc.alloc(bool, ncols);
    errdefer alloc.free(numeric);
    const has_data = try alloc.alloc(bool, ncols);
    defer alloc.free(has_data);

    for (c.headers, 0..) |hh, i| {
        col_w[i] = try measureText(raster, .bold, hh);
        numeric[i] = true;
        has_data[i] = false;
    }
    const sample = c.rows[0..@min(c.rows.len, table_sample_rows)];
    for (sample) |row| {
        for (row, 0..) |cell, i| {
            if (i >= ncols) break;
            col_w[i] = @max(col_w[i], try measureText(raster, .regular, cell));
            // Colonna già dichiarata non numerica: nessun altro parse su di essa.
            if (!numeric[i]) continue;
            const t = std.mem.trim(u8, cell, " \t");
            if (t.len == 0) continue;
            has_data[i] = true;
            if (!numericTrimmed(t)) numeric[i] = false;
        }
    }
    for (col_w, 0..) |*wd, i| {
        wd.* = @min(wd.*, max_col_px) + 2 * cell_pad_x;
        if (!has_data[i]) numeric[i] = false;
    }

    // Gutter: largo abbastanza per "#" e il numero di riga più alto.
    var num_buf: [24]u8 = undefined;
    const last_num = std.fmt.bufPrint(&num_buf, "{d}", .{c.rows.len}) catch "0";
    const gutter_w: i32 = @max(try measureText(raster, .bold, "#"), try measureText(raster, .regular, last_num)) + 2 * cell_pad_x;

    var content_w: i32 = pad_x + gutter_w;
    for (col_w) |wd| content_w += wd;
    content_w += pad_x;
    return .{ .col_w = col_w, .numeric = numeric, .gutter_w = gutter_w, .content_w = content_w };
}

/// Dimensione NATURALE della tabella in pixel (larghezza = gutter + tutte le
/// colonne ai loro ampiezza reale + margini; altezza = header + righe). Usata per
/// dimensionare la finestra sulle colonne. Mantiene la stessa logica di `paintTable`.
pub fn tableNaturalSize(gpa: std.mem.Allocator, c: decoder_mod.CsvData, opts: RenderOpts) !struct { w: usize, h: usize } {
    // Raster locale (non la cache del worker): questa è chiamata anche dal thread
    // finestra/main per dimensionare la finestra, e la cache non è thread-safe.
    var raster = try glyph.Raster.initFamily(gpa, tableTextPx(opts.pointsize), .sans);
    defer raster.deinit();
    const row_h: i32 = raster.lineHeight() + row_extra;
    const ncols = c.headers.len;
    const height: i32 = 2 * pad_y + (1 + @as(i32, @intCast(c.rows.len))) * row_h;
    if (ncols == 0) return .{ .w = 480, .h = @intCast(@max(height, 2 * pad_y + row_h)) };

    // Stesso campionamento del layout ritenuto: la larghezza naturale deve
    // combaciare con quella che poi userà `paintTableViewport`.
    const cm = try measureColumns(gpa, &raster, c);
    defer gpa.free(cm.col_w);
    defer gpa.free(cm.numeric);
    return .{ .w = @intCast(cm.content_w), .h = @intCast(height) };
}

/// Rende una tabella CSV con font proporzionale e chrome da foglio di calcolo.
/// `raster` è il Raster sans già inizializzato dal chiamante (così chi ha già
/// letto le metriche non paga un secondo parse del TTF).
fn paintTable(gpa: std.mem.Allocator, raster: *glyph.Raster, c: decoder_mod.CsvData, opts: RenderOpts) !decoder_mod.ImageData {
    const th = opts.theme;
    const ascent = raster.ascent;
    const row_h: i32 = raster.lineHeight() + row_extra;
    const ncols = c.headers.len;

    if (ncols == 0) {
        const width: usize = @max(opts.width, 2 * @as(usize, @intCast(pad_x)) + 1);
        const height: usize = @intCast(2 * pad_y + row_h);
        const pixels = try gpa.alignedAlloc(u8, .@"4", width * height * 4);
        errdefer gpa.free(pixels);
        fillBackground(pixels, th.table_bg);
        try drawText(raster, pixels, @intCast(width), @intCast(height), pad_x, pad_y + ascent, .regular, "(tabella vuota)", th.doc_fg, @intCast(width));
        return .{ .width = width, .height = height, .pixels = pixels, .name = try gpa.dupe(u8, "table") };
    }

    // Larghezze colonna (pixel) e rilevamento colonne numeriche: stesse misure
    // (campionate) del layout ritenuto, così bitmap e viewport non divergono.
    const cm = try measureColumns(gpa, raster, c);
    defer gpa.free(cm.col_w);
    defer gpa.free(cm.numeric);
    const col_w = cm.col_w;
    const numeric = cm.numeric;
    const gutter_w = cm.gutter_w;

    // Dimensioni immagine: larghezza almeno quella della finestra.
    const width: usize = @max(opts.width, @as(usize, @intCast(cm.content_w)));
    const n_visual: i32 = 1 + @as(i32, @intCast(c.rows.len));
    const height: usize = @intCast(2 * pad_y + n_visual * row_h);
    const w_i: i32 = @intCast(width);
    const h_i: i32 = @intCast(height);

    const pixels = try gpa.alignedAlloc(u8, .@"4", width * height * 4);
    errdefer gpa.free(pixels);
    fillBackground(pixels, th.table_bg);

    // Barra d'intestazione (piena, tutta larghezza) e righe a zebra.
    fillRect(pixels, width, height, 0, pad_y, w_i, pad_y + row_h, th.table_header_bg);
    for (c.rows, 0..) |_, ri| {
        if (ri % 2 == 1) {
            const yt = pad_y + (1 + @as(i32, @intCast(ri))) * row_h;
            fillRect(pixels, width, height, 0, yt, w_i, yt + row_h, th.table_zebra);
        }
    }

    // Gridline verticali ai confini di colonna + sottolineatura header.
    var gx: i32 = pad_x + gutter_w;
    fillRect(pixels, width, height, gx - 1, pad_y, gx, pad_y + n_visual * row_h, th.table_grid);
    for (col_w) |wd| {
        gx += wd;
        fillRect(pixels, width, height, gx - 1, pad_y, gx, pad_y + n_visual * row_h, th.table_grid);
    }
    fillRect(pixels, width, height, 0, pad_y + row_h - 1, w_i, pad_y + row_h, th.table_grid);

    // Testo: intestazione (grassetto) + righe dati (numeri di riga nel gutter).
    const text_dy = @divTrunc(row_extra, 2) + ascent;
    // Header.
    {
        const base = pad_y + text_dy;
        try drawCellText(raster, pixels, w_i, h_i, pad_x, gutter_w, base, .bold, "#", th.table_gutter, true);
        var x = pad_x + gutter_w;
        for (c.headers, 0..) |hh, i| {
            try drawCellText(raster, pixels, w_i, h_i, x, col_w[i], base, .bold, hh, th.table_th, false);
            x += col_w[i];
        }
    }
    // Righe dati.
    for (c.rows, 0..) |row, ri| {
        const base = pad_y + (1 + @as(i32, @intCast(ri))) * row_h + text_dy;
        var nb: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&nb, "{d}", .{ri + 1}) catch "";
        try drawCellText(raster, pixels, w_i, h_i, pad_x, gutter_w, base, .regular, num, th.table_gutter, true);
        var x = pad_x + gutter_w;
        for (col_w, 0..) |wd, i| {
            const cell = if (i < row.len) row[i] else "";
            try drawCellText(raster, pixels, w_i, h_i, x, wd, base, .regular, cell, th.doc_fg, numeric[i]);
            x += wd;
        }
    }

    return .{ .width = width, .height = height, .pixels = pixels, .name = try gpa.dupe(u8, "table") };
}

/// Rende la barra delle linguette di un workbook: una linguetta per foglio, con
/// il nome; quella `active` è evidenziata (sfondo del foglio + accent + testo in
/// grassetto). Riempie `bounds_out[i]` col bordo destro X della linguetta i (per
/// l'hit-test dei click), fino a `bounds_out.len` linguette. Immagine RGB alta
/// `tab_bar_h` × `width`.
pub fn renderTabBar(gpa: std.mem.Allocator, cache: *glyph.RasterCache, sheets: []const decoder_mod.Sheet, active: usize, width: u32, bounds_out: []u32, th: *const ui_theme.Theme) !decoder_mod.ImageData {
    const raster = try cache.get(gpa, pxHeight(14), .sans);

    const h_i: i32 = tab_bar_h;
    const w: usize = @max(width, 1);
    const h: usize = @intCast(tab_bar_h);
    const w_i: i32 = @intCast(w);

    const pixels = try gpa.alignedAlloc(u8, .@"4", w * h * 4);
    errdefer gpa.free(pixels);
    fillBackground(pixels, th.tab_bar_bg);

    const base = @divTrunc(tab_bar_h - raster.lineHeight(), 2) + raster.ascent;
    var x: i32 = 0;
    for (sheets, 0..) |s, i| {
        if (x >= w_i) break;
        const tw = try measureText(raster, if (i == active) .bold else .regular, s.name);
        const x_end = @min(x + tw + 2 * tab_pad_x, w_i);
        if (i == active) {
            fillRect(pixels, w, h, x, 0, x_end, h_i, th.tab_active_bg);
            // Barretta accent in cima alla linguetta attiva.
            fillRect(pixels, w, h, x, 0, x_end, 2, th.tab_accent);
        }
        // Separatore verticale a destra della linguetta.
        fillRect(pixels, w, h, x_end - 1, 0, x_end, h_i, th.table_grid);
        const col = if (i == active) th.tab_text_active else th.tab_text;
        try drawText(raster, pixels, w_i, h_i, x + tab_pad_x, base, if (i == active) .bold else .regular, s.name, col, x_end - tab_pad_x / 2);
        if (i < bounds_out.len) bounds_out[i] = @intCast(@max(x_end, 0));
        x = x_end;
    }

    return .{ .width = w, .height = h, .pixels = pixels, .name = try gpa.dupe(u8, "tabbar") };
}

/// Disegna il testo di una cella [cell_x, cell_x+cell_w) alla baseline `base`,
/// con padding orizzontale; allineato a destra se `right`, altrimenti a sinistra.
fn drawCellText(raster: *glyph.Raster, pixels: []u8, w: i32, h: i32, cell_x: i32, cell_w: i32, base: i32, style: glyph.Style, s: []const u8, color: Rgb, right: bool) !void {
    if (s.len == 0) return;
    const avail = cell_w - 2 * cell_pad_x;
    const tw = try measureText(raster, style, s);
    const max_x = cell_x + cell_w - cell_pad_x;
    const start_x = if (right and tw <= avail)
        cell_x + cell_w - cell_pad_x - tw
    else
        cell_x + cell_pad_x;
    try drawText(raster, pixels, w, h, start_x, base, style, s, color, max_x);
}

/// Colonne di testo disponibili alla larghezza richiesta (al netto dei margini).
fn totalColumns(raster: *const glyph.Raster, opts: RenderOpts) usize {
    const inner: i32 = @as(i32, @intCast(opts.width)) - 2 * pad_x;
    if (raster.advance <= 0 or inner <= 0) return 24;
    return @intCast(@max(@divTrunc(inner, raster.advance), 24));
}

// --- Documento testo/codice: gutter, wrap ed evidenziazione ------------------

fn lineDigits(total_lines: usize) usize {
    var digits: usize = 1;
    var n = total_lines;
    while (n >= 10) : (n /= 10) digits += 1;
    return @max(digits, 2);
}

const CodeRangeTail = struct {
    last_line_off: usize,
    last_line_row: usize,
    logical_lines: usize,
};

/// Costruisce le righe visive di un documento testuale. Con `gutter` attivo
/// aggiunge i numeri di riga (allineati a destra, senza righello — come viewer);
/// con `lang` non nullo evidenzia keyword/stringhe/commenti. Il testo va a capo
/// per colonne, con rientro allineato al gutter sulle continuazioni.
fn layoutCode(rows_alloc: std.mem.Allocator, arena: std.mem.Allocator, rows: *std.ArrayList(Row), row_spans: ?*std.ArrayList(RowSpan), raster: *glyph.Raster, text: []const u8, opts: RenderOpts, gutter: bool, lang: ?highlight.Lang, rich_eligible: bool, inc_out: ?*?IncrementalState) !usize {
    const total_cols = totalColumns(raster, opts);

    var total_lines: usize = 1;
    for (text) |ch| {
        if (ch == '\n') total_lines += 1;
    }
    const digits = lineDigits(total_lines);
    const gutter_cols: usize = if (gutter) digits + 1 else 0;
    const code_cols = if (total_cols > gutter_cols + 16) total_cols - gutter_cols else 16;
    const blank: []const u8 = if (gutter) try blankGutter(arena, gutter_cols) else &.{};

    const tail = try layoutCodeRange(
        rows_alloc,
        arena,
        rows,
        row_spans,
        text,
        0,
        0,
        total_lines,
        gutter,
        digits,
        gutter_cols,
        code_cols,
        blank,
        lang,
    );
    if (inc_out) |out| {
        out.* = .{
            .last_line_off = tail.last_line_off,
            .last_line_row = tail.last_line_row,
            .logical_lines = tail.logical_lines,
            .text_len = text.len,
            .gutter = gutter,
            .gutter_digits = digits,
            .gutter_cols = gutter_cols,
            .code_cols = code_cols,
            .blank_gutter = blank,
            .lang = lang,
            .rich_eligible = rich_eligible,
        };
    }
    return gutter_cols;
}

/// Impagina un intervallo di righe logiche `text` (che inizia all'offset
/// `base_src_off` nel documento e dal numero di riga `start_line_no`, 0-based).
/// Condivisa da `layoutCode` (documento intero) e `DocLayout.appendText` (coda
/// aggiunta in `-f`): per costruzione produce righe e `RowSpan` identici.
fn layoutCodeRange(
    rows_alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    rows: *std.ArrayList(Row),
    row_spans: ?*std.ArrayList(RowSpan),
    text: []const u8,
    base_src_off: usize,
    start_line_no: usize,
    range_lines: usize,
    gutter: bool,
    digits: usize,
    gutter_cols: usize,
    code_cols: usize,
    blank: []const u8,
    lang: ?highlight.Lang,
) !CodeRangeTail {
    // Numeri di riga: UNA sola allocazione a blocco per le righe di questo giro
    // più il `blank` condiviso da tutte le continuazioni.
    const gnum_block: []u8 = if (gutter) try arena.alloc(u8, range_lines * gutter_cols) else &.{};
    if (gutter) {
        @memset(gnum_block, ' ');
        for (0..range_lines) |li| {
            var v = start_line_no + li + 1;
            var i = digits;
            const slot = gnum_block[li * gutter_cols ..][0..gutter_cols];
            while (v > 0 and i > 0) : (v /= 10) {
                i -= 1;
                slot[i] = '0' + @as(u8, @intCast(v % 10));
            }
        }
    }

    var local_line: usize = 0;
    var line_src_off: usize = base_src_off;
    var last_line_off: usize = base_src_off;
    var last_line_row: usize = rows.items.len;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const cur_line_off = line_src_off;
        last_line_off = cur_line_off;
        last_line_row = rows.items.len;
        line_src_off += raw_line.len + 1;
        const g_idx = local_line;
        local_line += 1;
        const line_trimmed = std.mem.trimEnd(u8, raw_line, "\r");
        // I tab spostano l'allineamento a colonne: li espandiamo a spazi.
        const line = try expandTabs(arena, line_trimmed);
        const has_tabs = line.ptr != line_trimmed.ptr;

        var start: usize = 0;
        var src_i: usize = 0;
        var tab_rem: u8 = 0;
        var first = true;
        while (true) {
            const end = sliceByColumns(line, start, code_cols);
            const chunk = line[start..end];

            var run_list: std.ArrayList(Run) = .empty;
            if (gutter) {
                const g: []const u8 = if (first and g_idx < range_lines)
                    gnum_block[g_idx * gutter_cols ..][0..gutter_cols]
                else
                    blank;
                try run_list.append(arena, .{ .text = .{ .owned = g }, .role = .line_no });
            }
            const src_base: ?usize = if (!has_tabs) cur_line_off + start else null;
            if (lang) |l| {
                try tokenize(arena, &run_list, chunk, l, src_base);
            } else if (chunk.len > 0) {
                const rtxt: RunText = if (src_base) |sb|
                    .{ .source = .{ .off = sb, .len = chunk.len } }
                else
                    .{ .owned = chunk };
                try run_list.append(arena, .{ .text = rtxt, .role = .fg });
            }
            try rows.append(rows_alloc, try run_list.toOwnedSlice(arena));

            if (row_spans) |rs| {
                const max_u32 = std.math.maxInt(u32);
                if (!has_tabs) {
                    const s0: u32 = @intCast(@min(cur_line_off + start, max_u32));
                    const s1: u32 = @intCast(@min(cur_line_off + end, max_u32));
                    const vcols: u16 = @intCast(@min(cpCount(chunk), std.math.maxInt(u16)));
                    try rs.append(rows_alloc, .{ .src_start = s0, .src_end = s1, .vis_cols = vcols });
                } else {
                    const lead = tab_rem;
                    const c_src_start = cur_line_off + src_i;
                    var cols_taken: usize = 0;
                    if (tab_rem > 0) {
                        const take: u8 = @intCast(@min(@as(usize, tab_rem), code_cols));
                        cols_taken += take;
                        tab_rem -= take;
                        if (tab_rem == 0 and src_i < line_trimmed.len) src_i += 1;
                    }
                    while (src_i < line_trimmed.len and cols_taken < code_cols) {
                        if (line_trimmed[src_i] == '\t') {
                            if (code_cols - cols_taken >= 4) {
                                cols_taken += 4;
                                src_i += 1;
                            } else {
                                const take = code_cols - cols_taken;
                                cols_taken += take;
                                tab_rem = @intCast(4 - take);
                            }
                        } else {
                            const seq = std.unicode.utf8ByteSequenceLength(line_trimmed[src_i]) catch 1;
                            src_i = @min(src_i + seq, line_trimmed.len);
                            cols_taken += 1;
                        }
                    }
                    const c_src_end = cur_line_off + src_i + @as(usize, if (tab_rem > 0) 1 else 0);
                    try rs.append(rows_alloc, .{
                        .src_start = @intCast(@min(c_src_start, max_u32)),
                        .src_end = @intCast(@min(c_src_end, max_u32)),
                        .vis_cols = @intCast(@min(cols_taken, std.math.maxInt(u16))),
                        .lead_tab_cols = lead,
                    });
                }
            }

            first = false;
            start = end;
            if (start >= line.len) break;
        }
    }
    return .{
        .last_line_off = last_line_off,
        .last_line_row = last_line_row,
        .logical_lines = start_line_no + local_line,
    };
}

fn blankGutter(arena: std.mem.Allocator, cols: usize) ![]u8 {
    const buf = try arena.alloc(u8, cols);
    @memset(buf, ' ');
    return buf;
}

/// Evidenziazione di un pezzo di riga (`highlight`) tradotta in ruoli semantici:
/// parole chiave in grassetto. Se `src_base` è presente i run memorizzano
/// offset nel sorgente (`RunText.source`), altrimenti fette nell'arena (`owned`).
fn tokenize(arena: std.mem.Allocator, runs: *std.ArrayList(Run), chunk: []const u8, lang: highlight.Lang, src_base: ?usize) !void {
    const base_ptr = @intFromPtr(chunk.ptr);
    var it = highlight.iterate(chunk, lang);
    while (it.next()) |x| {
        const rtxt: RunText = if (src_base) |sb|
            .{ .source = .{ .off = sb + (@intFromPtr(x.text.ptr) - base_ptr), .len = x.text.len } }
        else
            .{ .owned = x.text };
        try runs.append(arena, switch (x.role) {
            .plain => .{ .text = rtxt, .role = .fg },
            .keyword => .{ .text = rtxt, .role = .keyword, .style = .bold },
            .string => .{ .text = rtxt, .role = .string },
            .comment => .{ .text = rtxt, .role = .comment },
        });
    }
}

// --- Markdown: header, grassetto, corsivo, codice, liste ---------------------

/// Costruisce le righe visive del markdown. Header in grassetto, blocchi e
/// codice inline in verde, grassetto/corsivo, liste puntate e link. Le righe
/// logiche vanno a capo per colonne conservando lo stile dei run.
fn layoutMarkdown(rows_alloc: std.mem.Allocator, arena: std.mem.Allocator, rows: *std.ArrayList(Row), raster: *glyph.Raster, md: []const u8, opts: RenderOpts) !void {
    const total_cols = totalColumns(raster, opts);
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, md, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");

        var line_runs: std.ArrayList(Run) = .empty;

        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) {
            try line_runs.append(arena, .{ .text = .{ .owned = try arena.dupe(u8, line) }, .role = .md_code });
            try wrapRuns(rows_alloc, arena, rows, line_runs.items, total_cols);
            continue;
        }

        // Header: da # a ####, in grassetto (stessa griglia monospazio).
        var level: usize = 0;
        while (level < trimmed.len and level < 4 and trimmed[level] == '#') level += 1;
        if (level > 0 and level < trimmed.len and trimmed[level] == ' ') {
            try mdInline(arena, &line_runs, trimmed[level + 1 ..], .bold, .fg);
            try wrapRuns(rows_alloc, arena, rows, line_runs.items, total_cols);
            continue;
        }

        // Liste puntate, conservando l'indentazione.
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            const indent = try blankGutter(arena, line.len - trimmed.len);
            try line_runs.append(arena, .{ .text = .{ .owned = indent }, .role = .fg });
            try line_runs.append(arena, .{ .text = .{ .owned = "• " }, .role = .fg });
            try mdInline(arena, &line_runs, trimmed[2..], .regular, .fg);
            try wrapRuns(rows_alloc, arena, rows, line_runs.items, total_cols);
            continue;
        }

        try mdInline(arena, &line_runs, line, .regular, .fg);
        try wrapRuns(rows_alloc, arena, rows, line_runs.items, total_cols);
    }
}

/// Analizza lo stile inline (`codice`, **grassetto**, *corsivo*, [testo](url)) e
/// accoda run. `base_style` è lo stile di fondo (grassetto per gli header).
fn mdInline(arena: std.mem.Allocator, runs: *std.ArrayList(Run), text: []const u8, base_style: glyph.Style, base_role: TextRole) !void {
    var i: usize = 0;
    var plain_start: usize = 0;
    const flush = struct {
        fn f(a: std.mem.Allocator, rs: *std.ArrayList(Run), t: []const u8, from: usize, to: usize, st: glyph.Style, rl: TextRole) !void {
            if (to > from) try rs.append(a, .{ .text = .{ .owned = t[from..to] }, .role = rl, .style = st });
        }
    }.f;

    while (i < text.len) {
        const c = text[i];
        if (c == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                try flush(arena, runs, text, plain_start, i, base_style, base_role);
                try runs.append(arena, .{ .text = .{ .owned = text[i + 1 .. end] }, .role = .md_code });
                i = end + 1;
                plain_start = i;
                continue;
            }
        } else if (c == '*' and i + 1 < text.len and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                try flush(arena, runs, text, plain_start, i, base_style, base_role);
                try runs.append(arena, .{ .text = .{ .owned = text[i + 2 .. end] }, .role = base_role, .style = .bold });
                i = end + 2;
                plain_start = i;
                continue;
            }
        } else if (c == '*') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '*')) |end| {
                if (end > i + 1) {
                    try flush(arena, runs, text, plain_start, i, base_style, base_role);
                    try runs.append(arena, .{ .text = .{ .owned = text[i + 1 .. end] }, .role = base_role, .style = .italic });
                    i = end + 1;
                    plain_start = i;
                    continue;
                }
            }
        } else if (c == '[') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ']')) |close| {
                if (close + 1 < text.len and text[close + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, text, close + 2, ')')) |paren| {
                        try flush(arena, runs, text, plain_start, i, base_style, base_role);
                        try runs.append(arena, .{ .text = .{ .owned = text[i + 1 .. close] }, .role = .md_link });
                        i = paren + 1;
                        plain_start = i;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
    try flush(arena, runs, text, plain_start, text.len, base_style, base_role);
}

/// Manda a capo una riga logica (lista di run) in righe visive larghe al più
/// `max_cols` colonne, spezzando i run e conservandone ruolo e stile.
fn wrapRuns(rows_alloc: std.mem.Allocator, arena: std.mem.Allocator, rows: *std.ArrayList(Row), line_runs: []const Run, max_cols: usize) !void {
    const rows_before = rows.items.len;
    var cur: std.ArrayList(Run) = .empty;
    var col: usize = 0;

    for (line_runs) |run| {
        const rtxt = run.text.owned;
        var seg_start: usize = 0;
        var i: usize = 0;
        while (i < rtxt.len) {
            const seq = std.unicode.utf8ByteSequenceLength(rtxt[i]) catch 1;
            const end = @min(i + seq, rtxt.len);
            col += 1;
            i = end;
            if (col >= max_cols) {
                try cur.append(arena, .{ .text = .{ .owned = rtxt[seg_start..i] }, .role = run.role, .style = run.style });
                try rows.append(rows_alloc, try cur.toOwnedSlice(arena));
                cur = .empty;
                col = 0;
                seg_start = i;
            }
        }
        if (i > seg_start) {
            try cur.append(arena, .{ .text = .{ .owned = rtxt[seg_start..i] }, .role = run.role, .style = run.style });
        }
    }
    // Riga finale: anche vuota se la riga logica non ha prodotto nulla (preserva
    // le righe bianche del sorgente), ma non quando la lunghezza è un multiplo
    // esatto di max_cols (il flush nel loop ha già emesso tutto: una riga vuota
    // qui sarebbe spuria).
    if (cur.items.len > 0 or rows.items.len == rows_before) {
        try rows.append(rows_alloc, try cur.toOwnedSlice(arena));
    }
}

// --- Tabelle / helper --------------------------------------------------------

/// Espande i tab a 4 spazi. Le righe SENZA tab (la quasi totalità) tornano
/// come slice della sorgente, senza copia: su un file grande erano una
/// allocazione + una copia per riga. Il risultato può quindi puntare dentro
/// `decoded` — vedi il contratto di vita in `DocLayout`.
fn expandTabs(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    var n_tabs: usize = 0;
    for (line) |ch| {
        if (ch == '\t') n_tabs += 1;
    }
    if (n_tabs == 0) return line;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacityPrecise(arena, line.len + n_tabs * 3);
    for (line) |ch| {
        if (ch == '\t') {
            out.appendSliceAssumeCapacity("    ");
        } else {
            out.appendAssumeCapacity(ch);
        }
    }
    return out.items;
}

/// Fine del segmento che copre al più `cols` codepoint da `start`, senza
/// spezzare le sequenze UTF-8.
fn sliceByColumns(line: []const u8, start: usize, cols: usize) usize {
    var i = start;
    var count: usize = 0;
    while (i < line.len and count < cols) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        i = @min(i + len, line.len);
        count += 1;
    }
    return i;
}

fn extOf(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        return name[dot + 1 ..];
    }
    return "";
}

/// Il documento con gutter ha senso per testo e codice aperti da file; le schede
/// informative sintetiche (media, archivi) non passano di qui.
fn isCodeLike(name: []const u8) bool {
    const ext = extOf(name);
    if (ext.len == 0) return true; // file senza estensione: quasi sempre testo
    const text_exts = [_][]const u8{ "txt", "text", "log", "nfo", "rst", "adoc", "asciidoc", "org", "tex", "bib", "srt", "vtt", "diff", "patch", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "ini", "cfg", "conf", "properties", "env", "plist", "editorconfig", "gitignore", "gitattributes", "lock", "xml", "html", "htm", "xhtml", "css", "scss", "sass", "less", "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd", "mk", "make", "cmake", "gradle", "dockerfile", "rs", "py", "pyi", "js", "mjs", "cjs", "jsx", "ts", "tsx", "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "cs", "java", "kt", "kts", "go", "rb", "php", "swift", "scala", "lua", "pl", "pm", "r", "sql", "dart", "ex", "exs", "erl", "hrl", "hs", "clj", "cljs", "vim", "asm", "s", "zig", "jl", "nim", "proto", "graphql", "gql" };
    for (text_exts) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

// --- Griglia tabellare (parità viewer) --------------------------------------
// Ogni codepoint occupa una cella monospazio in `paint`, quindi i box-drawing
// Unicode (│ ─ ┼, presenti nel font Hack) si allineano perfettamente alla
// griglia. Costruiamo direttamente le `Row` (run colorati/stilizzati) invece di
// passare per testo monospazio: header in grassetto, gutter col numero di riga,
// separatori di colonna e una riga-regola sotto l'intestazione.

const sep_mid = " │ "; // separatore tra celle (3 celle: spazio, │, spazio)

/// Numero di codepoint in `s` (larghezza monospazio, non byte).
fn cpCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return n;
}

/// Prefisso di `s` con al più `max_cp` codepoint (taglio su confine UTF-8).
fn truncCp(s: []const u8, max_cp: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < max_cp) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s[0..@min(i, s.len)];
}

/// `s` allineato in un campo largo `w` celle (a sinistra se `right`=false, a
/// destra altrimenti), troncato se necessario. Restituisce una stringa d'arena.
fn padCell(arena: std.mem.Allocator, s: []const u8, w: usize, right: bool) ![]const u8 {
    const shown = truncCp(s, w);
    const pad = w - cpCount(shown);
    var out: std.ArrayList(u8) = .empty;
    if (right) try out.appendNTimes(arena, ' ', pad);
    try out.appendSlice(arena, shown);
    if (!right) try out.appendNTimes(arena, ' ', pad);
    return out.toOwnedSlice(arena);
}

/// `cp` (un box-drawing) ripetuto `n` volte, come stringa d'arena.
fn repeatCp(arena: std.mem.Allocator, cp: []const u8, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(arena, cp);
    return out.toOwnedSlice(arena);
}

/// Costruisce le righe visive di una tabella CSV come vera griglia.
fn layoutTable(rows_alloc: std.mem.Allocator, arena: std.mem.Allocator, rows: *std.ArrayList(Row), c: decoder_mod.CsvData) !void {
    const ncols = c.headers.len;
    if (ncols == 0) {
        const run = try arena.alloc(Run, 1);
        run[0] = .{ .text = .{ .owned = "(tabella vuota)" }, .role = .fg };
        try rows.append(rows_alloc, run);
        return;
    }

    // Larghezze colonna (in celle), limitate a max_table_col.
    const widths = try arena.alloc(usize, ncols);
    for (c.headers, 0..) |h, i| widths[i] = @min(cpCount(h), max_table_col);
    for (c.rows) |row| {
        for (row, 0..) |cell_text, i| {
            if (i >= ncols) break;
            widths[i] = @max(widths[i], @min(cpCount(cell_text), max_table_col));
        }
    }

    // Larghezza del gutter: cifre del numero di riga più alto (min 1).
    var gutter_w: usize = 1;
    {
        var n = c.rows.len;
        var digits: usize = 1;
        while (n >= 10) : (n = n / 10) digits += 1;
        gutter_w = digits;
    }

    // Riga di intestazione: "#" nel gutter + celle header in grassetto.
    {
        var hdr: std.ArrayList(Run) = .empty;
        try hdr.append(arena, .{ .text = .{ .owned = try padCell(arena, "#", gutter_w, true) }, .role = .table_gutter, .style = .bold });
        for (c.headers, 0..) |h, i| {
            try hdr.append(arena, .{ .text = .{ .owned = sep_mid }, .role = .table_grid });
            try hdr.append(arena, .{ .text = .{ .owned = try padCell(arena, h, widths[i], false) }, .role = .table_th, .style = .bold });
        }
        try rows.append(rows_alloc, try hdr.toOwnedSlice(arena));
    }

    // Riga-regola sotto l'intestazione: ─ nel gutter, ┼ agli incroci di colonna.
    {
        var rule: std.ArrayList(Run) = .empty;
        try rule.append(arena, .{ .text = .{ .owned = try repeatCp(arena, "─", gutter_w) }, .role = .table_grid });
        for (widths) |wd| {
            // "─┼─" allinea il ┼ sotto il │ di sep_mid; poi ─ per la cella.
            try rule.append(arena, .{ .text = .{ .owned = "─┼─" }, .role = .table_grid });
            try rule.append(arena, .{ .text = .{ .owned = try repeatCp(arena, "─", wd) }, .role = .table_grid });
        }
        try rows.append(rows_alloc, try rule.toOwnedSlice(arena));
    }

    // Righe dati: numero di riga (1-based) nel gutter + celle allineate.
    for (c.rows, 0..) |row, ri| {
        var line: std.ArrayList(Run) = .empty;
        const num = try std.fmt.allocPrint(arena, "{d}", .{ri + 1});
        try line.append(arena, .{ .text = .{ .owned = try padCell(arena, num, gutter_w, true) }, .role = .table_gutter });
        for (widths, 0..) |wd, i| {
            const cell = if (i < row.len) row[i] else "";
            try line.append(arena, .{ .text = .{ .owned = sep_mid }, .role = .table_grid });
            try line.append(arena, .{ .text = .{ .owned = try padCell(arena, cell, wd, false) }, .role = .fg });
        }
        try rows.append(rows_alloc, try line.toOwnedSlice(arena));
    }
}

// --- Stampa: lo stesso layout del viewer, impaginato su carta ---------------

/// Pagina di stampa in pixel (alla risoluzione scelta dal chiamante) e corpo del
/// testo in pixel (altezza ascent−descent, come `glyph.Raster.init`).
pub const PrintPage = struct {
    width: usize,
    height: usize,
    margin: usize,
    body_px: f32,
};

/// Un tratto di testo di una pagina di stampa (vedi `PrintDoc.pageRuns`).
pub const PrintRun = struct {
    x: i32,
    baseline: i32,
    text: []const u8,
    color: Rgb,
    style: glyph.Style,
};

/// Colore su carta di un ruolo semantico del testo (stampa, fuori da `ui_theme`):
/// la stampa produce sempre inchiostro scuro su foglio bianco indipendentemente
/// dal tema attivo a schermo (#86).
fn printColor(role: TextRole) Rgb {
    return switch (role) {
        .fg, .table_th => Rgb.fromHex("#1a1a1a"),
        .line_no, .table_gutter, .table_grid => Rgb.fromHex("#8a8f9f"),
        .keyword => Rgb.fromHex("#1f3fa8"),
        .string => Rgb.fromHex("#2f6b2a"),
        .comment => Rgb.fromHex("#6e6e6e"),
        .md_code => Rgb.fromHex("#3c6e14"),
        .md_link => Rgb.fromHex("#1a56c4"),
    };
}

/// Testo o codice impaginato per la stampa: le righe visive sono quelle del
/// viewer (`buildRows`: a capo, numeri di riga, evidenziazione), larghe quanto
/// l'area utile della pagina; ogni pagina ne contiene quante ne entrano sopra il
/// piè di pagina. Il markdown ha la sua impaginazione (`md_layout`).
pub const PrintDoc = struct {
    arena: std.heap.ArenaAllocator,
    raster: glyph.Raster,
    rows: []const Row,
    src_text: []const u8,
    page: PrintPage,
    rows_per_page: usize,

    pub fn init(gpa: std.mem.Allocator, decoded: *const decoder_mod.Decoded, name: []const u8, page: PrintPage) !PrintDoc {
        if (decoded.* != .text) return error.UnsupportedContent;
        var raster = try glyph.Raster.init(gpa, page.body_px);
        errdefer raster.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();

        const content_w = page.width - 2 * page.margin;
        var rows: std.ArrayList(Row) = .empty;
        const opts = RenderOpts{ .width = content_w + 2 * @as(usize, @intCast(pad_x)) };
        const arena_alloc = arena_state.allocator();
        _ = try buildRows(arena_alloc, arena_alloc, &rows, null, &raster, decoded, name, opts, null);

        // Spazio per il piè di pagina: due righe sotto il testo.
        const line_h: usize = @intCast(raster.lineHeight());
        const usable = page.height - 2 * page.margin;
        const per_page = if (usable > 3 * line_h) (usable - 2 * line_h) / line_h else 1;
        return .{
            .arena = arena_state,
            .raster = raster,
            .rows = rows.items,
            .src_text = decoded.text,
            .page = page,
            .rows_per_page = per_page,
        };
    }

    pub fn deinit(self: *PrintDoc) void {
        self.arena.deinit();
        self.raster.deinit();
    }

    pub fn pageCount(self: *const PrintDoc) usize {
        return @max(1, (self.rows.len + self.rows_per_page - 1) / self.rows_per_page);
    }

    /// Tratti di testo della pagina `index` (da 0), con posizione (bordo
    /// sinistro della cella e baseline, pixel della pagina), colore su carta e
    /// stile; per ultimo il piè di pagina «nome · n / N». Un glifo per cella:
    /// chi disegna avanza di `raster.advance` per codepoint, come lo schermo.
    /// I testi puntano nel documento o nell'arena: validi fino a `deinit`.
    pub fn pageRuns(self: *PrintDoc, index: usize, name: []const u8, out: *std.ArrayList(PrintRun), gpa: std.mem.Allocator) !void {
        const margin: i32 = @intCast(self.page.margin);
        const line_h = self.raster.lineHeight();
        const advance = self.raster.advance;
        const first = index * self.rows_per_page;
        const last = @min(self.rows.len, first + self.rows_per_page);
        if (first < last) for (self.rows[first..last], 0..) |row, r| {
            const baseline = margin + @as(i32, @intCast(r)) * line_h + self.raster.ascent;
            var col: i32 = 0;
            for (row) |run| {
                const rtxt = run.slice(self.src_text);
                const n: i32 = @intCast(std.unicode.utf8CountCodepoints(rtxt) catch rtxt.len);
                if (n > 0 and std.mem.trim(u8, rtxt, " ").len > 0)
                    try out.append(gpa, .{ .x = margin + col * advance, .baseline = baseline, .text = rtxt, .color = printColor(run.role), .style = run.style });
                col += n;
            }
        };

        // Piè di pagina, allineato a destra sull'ultima riga dell'area utile.
        const w: i32 = @intCast(self.page.width);
        const h: i32 = @intCast(self.page.height);
        const label = try std.fmt.allocPrint(self.arena.allocator(), "{s} · {d} / {d}", .{ name, index + 1, self.pageCount() });
        const n: i32 = @intCast(std.unicode.utf8CountCodepoints(label) catch label.len);
        // Piè di pagina su carta: stesso grigio muto della stampa (`printColor(.line_no)`).
        try out.append(gpa, .{
            .x = @max(margin, w - margin - n * advance),
            .baseline = h - margin + self.raster.descent,
            .text = label,
            .color = printColor(.line_no),
            .style = .regular,
        });
    }
};

// --- Evidenziazione per i blocchi di codice del markdown --------------------

// --- Markdown impaginato (md_layout) a schermo -------------------------------

/// Colori del markdown su carta (stampa, fuori da `ui_theme`): restano sempre
/// scuri su foglio bianco, identici sia in tema scuro sia in tema chiaro (#86).
pub const md_paper_theme: md_layout.Theme = blk: {
    @setEvalBranchQuota(20_000);
    break :blk .{
        .text = Rgb.fromHex("#1f2328"),
        .heading = Rgb.fromHex("#000000"),
        .muted = Rgb.fromHex("#59636e"),
        .link = Rgb.fromHex("#0b57d0"),
        .inline_code = Rgb.fromHex("#1f2328"),
        .inline_code_bg = Rgb.fromHex("#eff1f3"),
        .code = Rgb.fromHex("#1f2328"),
        .code_bg = Rgb.fromHex("#f6f8fa"),
        .keyword = Rgb.fromHex("#1f3fa8"),
        .string = Rgb.fromHex("#2f6b2a"),
        .comment = Rgb.fromHex("#6e6e6e"),
        .quote_bar = Rgb.fromHex("#d1d9e0"),
        .quote_text = Rgb.fromHex("#59636e"),
        .rule = Rgb.fromHex("#d1d9e0"),
        .table_border = Rgb.fromHex("#d1d9e0"),
        .table_head_bg = Rgb.fromHex("#f0f2f5"),
        .table_zebra = Rgb.fromHex("#f8f9fa"),
        .marker = Rgb.fromHex("#59636e"),
        .check = Rgb.fromHex("#0b57d0"),
    };
};

/// Markdown impaginato e i rasterizzatori dei suoi caratteri (della cache del
/// render worker, non posseduti), indicizzati come `doc.fonts`.
pub const MdScreen = struct {
    doc: md_layout.Doc,
    rasters: []const *glyph.Raster,
};

/// Misure dei glifi per lo schermo: gli stessi `Raster` che poi disegnano, così
/// layout e pittura avanzano degli stessi pixel interi.
const ScreenMeasurer = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cache: *glyph.RasterCache,
    specs: std.ArrayList(md_layout.FontSpec) = .empty,
    rasters: std.ArrayList(*glyph.Raster) = .empty,

    fn measurer(self: *ScreenMeasurer) md_layout.Measurer {
        return .{ .ctx = self, .fontFn = font, .advanceFn = advance, .vmetricsFn = vmetrics, .hasFn = has };
    }

    fn get(ctx: *anyopaque) *ScreenMeasurer {
        return @ptrCast(@alignCast(ctx));
    }

    fn font(ctx: *anyopaque, spec: md_layout.FontSpec) anyerror!u16 {
        const self = get(ctx);
        // Corpi arrotondati a 1/4 di pixel: pochi Raster distinti nella cache.
        var sp = spec;
        sp.size = @round(spec.size * 4) / 4;
        for (self.specs.items, 0..) |e, i| {
            if (std.meta.eql(e, sp)) return @intCast(i);
        }
        const r = try self.cache.get(self.gpa, sp.size, if (sp.family == .mono) .mono else .prose);
        try self.specs.append(self.arena, sp);
        try self.rasters.append(self.arena, r);
        return @intCast(self.specs.items.len - 1);
    }

    fn advance(ctx: *anyopaque, f: u16, cp: u21) anyerror!f32 {
        const self = get(ctx);
        const g = try self.rasters.items[f].getGlyph(self.specs.items[f].style, cp);
        return @floatFromInt(g.advance);
    }

    fn vmetrics(ctx: *anyopaque, f: u16) md_layout.VMetrics {
        const r = get(ctx).rasters.items[f];
        return .{ .ascent = @floatFromInt(r.ascent), .descent = @floatFromInt(r.descent) };
    }

    fn has(ctx: *anyopaque, f: u16, cp: u21) bool {
        const self = get(ctx);
        const st = @backingInt(self.specs.items[f].style);
        return glyph.stb.stbtt_FindGlyphIndex(&self.rasters.items[f].infos[st], @intCast(cp)) != 0;
    }
};

/// Corpo del testo del markdown a zoom 1, in pixel per em.
const md_body_px_1x: f32 = 16.5;

fn layoutMarkdownDoc(gpa: std.mem.Allocator, cache: *glyph.RasterCache, src: []const u8, md_blocks: ?[]const md_layout.Block, opts: RenderOpts, out_lines: *std.ArrayList([]const u8), out_metrics: *Metrics) !DocLayout {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var sm: ScreenMeasurer = .{ .gpa = gpa, .arena = arena, .cache = cache };
    const b = md_body_px_1x * @as(f32, @floatFromInt(opts.pointsize)) / 15.0;
    const blocks = md_blocks orelse try md_layout.parse(arena, src);
    const md_pad_x = @round(b * 1.3);
    const md_max_w = b * 48.0;
    const doc = try md_layout.layout(arena, blocks, .{
        .width = @floatFromInt(opts.width),
        .body = b,
        .pad_x = md_pad_x,
        .pad_y = @round(b * 0.9),
        .max_text_width = md_max_w,
    }, opts.theme.md, sm.measurer());

    try out_lines.ensureTotalCapacityPrecise(gpa, doc.lines.len);
    for (doc.lines) |ln| out_lines.appendAssumeCapacity(try gpa.dupe(u8, ln.text));
    // Metriche della griglia: non usate dal markdown (selezione e hit-test
    // passano da `mdHit`/`drawMdSelection`), ma coerenti per chi le legge.
    out_metrics.* = .{ .advance = 1, .line_h = @max(1, @as(i32, @intFromFloat(b * 1.5))), .pad_x = 0, .pad_y = 0, .gutter_cols = 0 };

    const mono = try cache.get(gpa, docTextPx(opts.pointsize), .mono);
    return .{
        .gpa = gpa,
        .arena = arena_state,
        .rows = &.{},
        .raster = mono,
        .width = @intFromFloat(@ceil(doc.width)),
        .height = @intFromFloat(@ceil(doc.height)),
        .center_min_w = @intFromFloat(@round(md_max_w + 2.0 * md_pad_x)),
        .md = .{ .doc = doc, .rasters = sm.rasters.items },
    };
}

/// I blocchi analizzati del markdown aperto, tenuti fra un'impaginazione e l'altra:
/// zoom e ridimensionamenti rifanno il layout, non l'analisi (su 890 KB di
/// markdown, in ReleaseFast, 20 ms su 120 di analisi più layout). La chiave è il `load_seq`
/// della GUI più il sorgente: ogni sostituzione del contenuto cambia `load_seq`, e
/// i blocchi (che puntano dentro il sorgente) non si toccano più. Confinata al
/// render worker, come la `RasterCache`.
pub const MdParsed = struct {
    arena: ?std.heap.ArenaAllocator = null,
    blocks: []const md_layout.Block = &.{},
    truncated: ?[]const u8 = null,
    seq: u32 = 0,
    src_ptr: usize = 0,
    src_len: usize = 0,

    /// I blocchi di `src` per il contenuto `seq`: quelli tenuti se sono suoi,
    /// altrimenti analizzati ora (e tenuti al posto dei vecchi).
    pub fn get(self: *MdParsed, gpa: std.mem.Allocator, seq: u32, src: []const u8) ![]const md_layout.Block {
        if (self.arena != null and self.seq == seq and self.src_ptr == @intFromPtr(src.ptr) and self.src_len == src.len)
            return self.blocks;
        self.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const info = try md_layout.parseWithInfo(arena_state.allocator(), src);
        self.* = .{ .arena = arena_state, .blocks = info.blocks, .truncated = info.truncated, .seq = seq, .src_ptr = @intFromPtr(src.ptr), .src_len = src.len };
        return info.blocks;
    }

    pub fn deinit(self: *MdParsed) void {
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }
};

/// Prima riga (indice) che finisce sotto la quota `y`.
fn mdFirstLine(doc: *const md_layout.Doc, y: f32) usize {
    var lo: usize = 0;
    var hi: usize = doc.lines.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const ln = doc.lines[mid];
        if (ln.y + ln.h <= y) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn fillRectWords(buf: []u8, W: u32, H: u32, x0f: f32, y0f: f32, wf: f32, hf: f32, color: Rgb) void {
    const x0: i32 = @intFromFloat(@round(x0f));
    const y0: i32 = @intFromFloat(@round(y0f));
    const x1: i32 = @intFromFloat(@round(x0f + wf));
    const y1: i32 = @intFromFloat(@round(y0f + hf));
    const xa: usize = @intCast(std.math.clamp(x0, 0, @as(i32, @intCast(W))));
    const xb: usize = @intCast(std.math.clamp(@max(x1, x0 + 1), 0, @as(i32, @intCast(W))));
    const ya: usize = @intCast(std.math.clamp(y0, 0, @as(i32, @intCast(H))));
    const yb: usize = @intCast(std.math.clamp(@max(y1, y0 + 1), 0, @as(i32, @intCast(H))));
    if (xa >= xb) return;
    const word: u32 = @as(u32, color.r) | (@as(u32, color.g) << 8) | (@as(u32, color.b) << 16) | (0xFF << 24);
    const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
    for (ya..yb) |py| @memset(words[py * W + xa .. py * W + xb], word);
}

/// Dipinge la porzione visibile del markdown (come `paintDocViewport`).
pub fn paintMdViewport(dl: *DocLayout, buf: []u8, W: u32, H: u32, off_y: u32, x_src: u32, x_dst: u32, th: *const ui_theme.Theme) !void {
    const mdv = &(dl.md orelse return);
    {
        const key: u32 = @as(u32, transparency_key.r) | (@as(u32, transparency_key.g) << 8) | (@as(u32, transparency_key.b) << 16);
        const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
        @memset(words, key);
    }
    const oy: f32 = @floatFromInt(off_y);
    const dx: f32 = @as(f32, @floatFromInt(x_dst)) - @as(f32, @floatFromInt(x_src));
    const hf: f32 = @floatFromInt(H);
    const doc = &mdv.doc;
    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = zpaint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);

    for ([_]bool{ false, true }) |over| {
        for (doc.boxes) |bx| {
            if (bx.over != over) continue;
            if (bx.y + bx.h < oy or bx.y > oy + hf) continue;
            if (bx.radius > 0) {
                canvas.fillRoundedRect(@round(bx.x + dx), @round(bx.y - oy), @round(bx.w), @round(bx.h), bx.radius, zpaint.Color.rgba(bx.color.r, bx.color.g, bx.color.b, 1.0));
            } else fillRectWords(buf, W, H, bx.x + dx, bx.y - oy, bx.w, bx.h, bx.color);
        }
        if (over) break;
        const Wi: i32 = @intCast(W);
        const Hi: i32 = @intCast(H);
        var i = mdFirstLine(doc, oy);
        while (i < doc.lines.len) : (i += 1) {
            const ln = doc.lines[i];
            if (ln.y > oy + hf) break;
            const baseline: i32 = @intFromFloat(@round(ln.baseline - oy));
            for (ln.runs) |run| {
                if (run.hidden) continue;
                const r = mdv.rasters[run.font];
                const style = doc.fonts[run.font].style;
                const lut = glyph.RunLut.initGlass(transparency_key, th.doc_aa_bg, run.color);
                var pen: i32 = @intFromFloat(@round(run.x + dx));
                var it = utf8_lossy.iterate(run.text);
                while (it.next()) |cp| {
                    const g = try r.getGlyph(style, cp);
                    if (pen >= Wi) break;
                    if (pen + g.advance >= 0) try drawCodepointRgba(r, buf, Wi, Hi, pen, baseline, style, cp, run.color, &lut);
                    pen += g.advance;
                }
            }
        }
    }
}

/// (riga, colonna) del carattere più vicino al punto documento (`x`, `y`).
pub fn mdHit(dl: *const DocLayout, x: f32, y: f32) [2]i32 {
    const mdv = dl.md orelse return .{ 0, 0 };
    const lines = mdv.doc.lines;
    if (lines.len == 0) return .{ 0, 0 };
    const row = @min(mdFirstLine(&mdv.doc, y), lines.len - 1);
    const xs = lines[row].xs;
    var col: usize = 0;
    var best: f32 = std.math.floatMax(f32);
    for (xs, 0..) |bx, k| {
        const d = @abs(bx - x);
        if (d < best) {
            best = d;
            col = k;
        }
    }
    return .{ @intCast(row), @intCast(col) };
}

/// Indice del link Markdown sotto il punto documento (`x`, `y`), o null se il
/// punto cade fuori dal testo del link (es. nel vuoto a destra della riga).
/// Costo: O(log L + log K_riga), delegato a `md_layout.hitLink`.
pub fn mdLinkAt(dl: *const DocLayout, x: f32, y: f32) ?u32 {
    const mdv = dl.md orelse return null;
    return md_layout.hitLink(&mdv.doc, x, y);
}

/// Sottolinea tutti i tratti (anche su più righe) del link `link_idx` visibili
/// nel viewport corrente: visita solo le righe `[first_line, end_line)` del link.
pub fn drawMdLinkHover(dl: *const DocLayout, buf: []u8, W: u32, H: u32, off_y: u32, x_src: u32, x_dst: u32, link_idx: u32, th: *const ui_theme.Theme) void {
    const mdv = dl.md orelse return;
    const doc = &mdv.doc;
    if (link_idx >= doc.links.len) return;
    const lnk = doc.links[link_idx];
    if (lnk.end_line <= lnk.first_line) return;
    const oy: f32 = @floatFromInt(off_y);
    const dx: f32 = @as(f32, @floatFromInt(x_dst)) - @as(f32, @floatFromInt(x_src));
    const hf: f32 = @floatFromInt(H);
    const start: usize = @min(lnk.first_line, doc.lines.len);
    const end: usize = @min(lnk.end_line, doc.lines.len);
    for (doc.lines[start..end]) |ln| {
        if (ln.y + ln.h < oy or ln.y > oy + hf) continue;
        for (ln.links) |ls| {
            if (ls.link != link_idx) continue;
            fillRectWords(buf, W, H, ls.x0 + dx, ls.underline_y - oy, ls.x1 - ls.x0, ls.underline_h, th.doc_md_link);
        }
    }
}

/// Evidenzia la selezione (`a`..`b`, in righe e colonne) sul markdown.
pub fn drawMdSelection(dl: *const DocLayout, buf: []u8, W: u32, H: u32, off_y: u32, x_src: u32, x_dst: u32, a_in: [2]i32, b_in: [2]i32, th: *const ui_theme.Theme) void {
    const mdv = dl.md orelse return;
    const lines = mdv.doc.lines;
    if (lines.len == 0) return;
    var a = a_in;
    var b = b_in;
    if (a[0] > b[0] or (a[0] == b[0] and a[1] > b[1])) std.mem.swap([2]i32, &a, &b);
    const oy: f32 = @floatFromInt(off_y);
    const dx: f32 = @as(f32, @floatFromInt(x_dst)) - @as(f32, @floatFromInt(x_src));
    const first = @max(@as(usize, @intCast(@max(a[0], 0))), mdFirstLine(&mdv.doc, oy));
    const sa: u32 = th.sel_alpha;
    const inv: u32 = 256 - sa;
    var row = first;
    while (row < lines.len and row <= @as(usize, @intCast(@max(b[0], 0)))) : (row += 1) {
        const ln = lines[row];
        if (ln.y > oy + @as(f32, @floatFromInt(H))) break;
        const n: i32 = @intCast(ln.xs.len - 1);
        const c0: usize = @intCast(std.math.clamp(if (row == a[0]) a[1] else 0, 0, n));
        const c1: usize = @intCast(std.math.clamp(if (row == b[0]) b[1] else n, 0, n));
        // Le righe intere in mezzo mostrano anche l'a capo (un mezzo em).
        const tail: f32 = if (row != b[0]) ln.h * 0.25 else 0;
        if (c1 <= c0 and tail == 0) continue;
        const x0 = ln.xs[c0] + dx;
        const x1 = ln.xs[c1] + dx + tail;
        const ya: i32 = @intFromFloat(@round(ln.y - oy));
        const yb: i32 = @intFromFloat(@round(ln.y + ln.h - oy));
        const xa: i32 = @intFromFloat(@round(x0));
        const xb: i32 = @intFromFloat(@round(x1));
        var py = @max(ya, 0);
        while (py < @min(yb, @as(i32, @intCast(H)))) : (py += 1) {
            var px = @max(xa, 0);
            while (px < @min(xb, @as(i32, @intCast(W)))) : (px += 1) {
                const idx: usize = @intCast((py * @as(i32, @intCast(W)) + px) * 4);
                const d = buf[idx .. idx + 4];
                if (d[3] == 0) {
                    d[0] = th.sel_color[0];
                    d[1] = th.sel_color[1];
                    d[2] = th.sel_color[2];
                    d[3] = th.sel_alpha;
                } else {
                    for (0..3) |k| d[k] = @intCast((@as(u32, d[k]) * inv + @as(u32, th.sel_color[k]) * sa) >> 8);
                    d[3] = @max(d[3], th.sel_alpha);
                }
            }
        }
    }
}

// --- Evidenziazione e geometria dei match di ricerca (#70) -------------------

/// Rettangolo di un match in coordinate logiche del documento (px).
pub const MatchRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub fn blendMatchRect(buf: []u8, W: u32, H: u32, x0_in: i32, y0_in: i32, x1_in: i32, y1_in: i32, clip_x0: i32, clip_x1: i32, clip_y0: i32, clip_y1: i32, active: bool, th: *const ui_theme.Theme) void {
    const xa = @max(x0_in, clip_x0);
    const xb = @min(x1_in, clip_x1);
    const ya = @max(y0_in, clip_y0);
    const yb = @min(y1_in, clip_y1);
    if (xa >= xb or ya >= yb) return;
    const w_usize: usize = W;
    if (!active) {
        // Percorso veloce per i match non attivi (quasi tutti nel viewport):
        // aritmetica a shift `>> 8` (nessuna divisione per pixel, come `drawMdSelection`).
        const a: u32 = th.match_other_alpha;
        const inv: u32 = 256 - a;
        const r_pre: u32 = @as(u32, th.match_other_rgb[0]) * a;
        const g_pre: u32 = @as(u32, th.match_other_rgb[1]) * a;
        const b_pre: u32 = @as(u32, th.match_other_rgb[2]) * a;
        var py = ya;
        while (py < yb) : (py += 1) {
            const row_base = @as(usize, @intCast(py)) * w_usize;
            var px = xa;
            while (px < xb) : (px += 1) {
                const idx = (row_base + @as(usize, @intCast(px))) * 4;
                const d = buf[idx .. idx + 4];
                if (d[3] == 0) {
                    d[0] = th.match_other_rgb[0];
                    d[1] = th.match_other_rgb[1];
                    d[2] = th.match_other_rgb[2];
                    d[3] = th.match_other_alpha;
                } else {
                    d[0] = @intCast((r_pre + @as(u32, d[0]) * inv) >> 8);
                    d[1] = @intCast((g_pre + @as(u32, d[1]) * inv) >> 8);
                    d[2] = @intCast((b_pre + @as(u32, d[2]) * inv) >> 8);
                    d[3] = @max(d[3], th.match_other_alpha);
                }
            }
        }
        return;
    }
    const a: u32 = th.match_active_alpha;
    const inv: u32 = 256 - a;
    const ba: u32 = th.match_active_border_alpha;
    const binv: u32 = 256 - ba;
    var py = ya;
    while (py < yb) : (py += 1) {
        const is_y_edge = (py == y0_in or py == y1_in - 1);
        const row_base = @as(usize, @intCast(py)) * w_usize;
        var px = xa;
        while (px < xb) : (px += 1) {
            const idx = (row_base + @as(usize, @intCast(px))) * 4;
            const d = buf[idx .. idx + 4];
            if (is_y_edge or px == x0_in or px == x1_in - 1) {
                if (d[3] == 0) {
                    d[0] = th.match_active_border[0];
                    d[1] = th.match_active_border[1];
                    d[2] = th.match_active_border[2];
                    d[3] = th.match_active_border_alpha;
                } else {
                    inline for (0..3) |k| d[k] = @intCast((@as(u32, th.match_active_border[k]) * ba + @as(u32, d[k]) * binv) >> 8);
                    d[3] = @max(d[3], th.match_active_border_alpha);
                }
            } else {
                if (d[3] == 0) {
                    d[0] = th.match_active_rgb[0];
                    d[1] = th.match_active_rgb[1];
                    d[2] = th.match_active_rgb[2];
                    d[3] = th.match_active_alpha;
                } else {
                    inline for (0..3) |k| d[k] = @intCast((@as(u32, th.match_active_rgb[k]) * a + @as(u32, d[k]) * inv) >> 8);
                    d[3] = @max(d[3], th.match_active_alpha);
                }
            }
        }
    }
    _ = H;
}

/// Indice della prima riga visiva di `row_spans` con `src_end > byte_off`
/// (ricerca binaria). Restituisce `row_spans.len` se oltre la fine.
pub fn textRowIndexForOffset(row_spans: []const RowSpan, byte_off: u32) usize {
    var lo: usize = 0;
    var hi: usize = row_spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (row_spans[mid].src_end <= byte_off) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// Colonne visive `[c0, c1)` occupate dal match `m` sulla riga visiva descritta
/// da `sp`, tenendo conto di UTF-8 e dell'espansione dei tab a 4 colonne.
/// Restituisce `null` se il match non interseca la riga.
pub fn textMatchColsOnRow(text: []const u8, sp: RowSpan, m: doc_search.TextMatch) ?[2]i32 {
    if (m.end <= sp.src_start or m.start >= sp.src_end) return null;
    if (sp.src_end > text.len or sp.src_start > sp.src_end) return null;

    const ov_start: usize = @max(m.start, sp.src_start);
    const ov_end: usize = @min(m.end, sp.src_end);
    if (ov_start >= ov_end) return null;

    var col: i32 = 0;
    var i: usize = sp.src_start;
    var c0: i32 = 0;
    var c1: i32 = 0;
    var started = false;
    const max_col: i32 = @intCast(sp.vis_cols);

    if (sp.lead_tab_cols > 0 and i < sp.src_end and text[i] == '\t') {
        const w: i32 = @intCast(sp.lead_tab_cols);
        if (i + 1 > ov_start and i < ov_end) {
            c0 = 0;
            c1 = w;
            started = true;
        }
        col += w;
        i += 1;
    }

    while (i < sp.src_end) {
        if (i >= ov_end) break;
        const is_tab = text[i] == '\t';
        const step: usize = if (is_tab) 1 else @min(@as(usize, std.unicode.utf8ByteSequenceLength(text[i]) catch 1), sp.src_end - i);
        const w: i32 = if (is_tab) 4 else 1;
        if (i + step > ov_start) {
            if (!started) {
                c0 = col;
                started = true;
            }
            c1 = col + w;
        }
        col += w;
        i += step;
    }
    if (!started) return null;
    if (max_col > 0 and c1 > max_col) c1 = max_col;
    if (c1 <= c0) return null;
    return .{ c0, c1 };
}

/// Rettangolo logico (prima riga visiva toccata) di un match in testo/codice.
pub fn textMatchRect(dl: *const DocLayout, text: []const u8, m: doc_search.TextMatch) ?MatchRect {
    if (dl.row_spans.len == 0) return null;
    const line_h = dl.raster.lineHeight();
    const advance = dl.raster.advance;
    if (line_h <= 0 or advance <= 0) return null;
    var r = textRowIndexForOffset(dl.row_spans, m.start);
    while (r < dl.row_spans.len) : (r += 1) {
        const sp = dl.row_spans[r];
        if (sp.src_start >= m.end) break;
        if (textMatchColsOnRow(text, sp, m)) |cols| {
            const content_x = pad_x + @as(i32, @intCast(dl.gutter_cols)) * advance;
            const y0 = pad_y + @as(i32, @intCast(r)) * line_h;
            return .{
                .x0 = @floatFromInt(content_x + cols[0] * advance),
                .y0 = @floatFromInt(y0),
                .x1 = @floatFromInt(content_x + cols[1] * advance),
                .y1 = @floatFromInt(y0 + line_h),
            };
        }
    }
    return null;
}

/// Evidenzia nel viewport i soli match testuali visibili (ricerca binaria).
pub fn drawTextMatches(
    buf: []u8,
    W: u32,
    H: u32,
    off_y: u32,
    x_src: u32,
    x_dst: u32,
    m: Metrics,
    text: []const u8,
    row_spans: []const RowSpan,
    matches: []const doc_search.TextMatch,
    active_idx: ?usize,
    th: *const ui_theme.Theme,
) void {
    if (matches.len == 0 or row_spans.len == 0 or m.advance <= 0 or m.line_h <= 0) return;
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const off_i: i32 = @intCast(off_y);
    const dx: i32 = @as(i32, @intCast(x_dst)) - @as(i32, @intCast(x_src));
    const content_pad_x = m.pad_x + m.gutter_cols * m.advance;

    const first_vis_i = @max(@divFloor(off_i - m.pad_y, m.line_h), 0);
    const last_vis_i = @divFloor(off_i + Hi - m.pad_y, m.line_h);
    if (last_vis_i < 0 or first_vis_i >= @as(i32, @intCast(row_spans.len))) return;
    const first_vis: usize = @intCast(first_vis_i);
    const last_vis: usize = @min(@as(usize, @intCast(last_vis_i)), row_spans.len - 1);

    const vis_start = row_spans[first_vis].src_start;
    const vis_end = row_spans[last_vis].src_end;
    var mi = doc_search.firstTextMatchAfter(matches, vis_start);
    var row_hint: usize = first_vis;

    while (mi < matches.len) : (mi += 1) {
        const hit = matches[mi];
        if (hit.start >= vis_end and hit.start > vis_start) break;
        while (row_hint <= last_vis and row_spans[row_hint].src_end <= hit.start) : (row_hint += 1) {}
        if (row_hint > last_vis) break;
        const is_active = if (active_idx) |ai| ai == mi else false;
        var r = row_hint;
        while (r <= last_vis) : (r += 1) {
            const sp = row_spans[r];
            if (sp.src_start >= hit.end) break;
            if (textMatchColsOnRow(text, sp, hit)) |cols| {
                const x0 = content_pad_x + cols[0] * m.advance + dx;
                const x1 = content_pad_x + cols[1] * m.advance + dx;
                const y0 = m.pad_y + @as(i32, @intCast(r)) * m.line_h - off_i;
                blendMatchRect(buf, W, H, x0, y0, x1, y0 + m.line_h, 0, Wi, 0, Hi, is_active, th);
            }
        }
    }
}

/// Traduce l'intervallo di byte `[m_start, m_end)` nell'unità `ps.unit` in
/// indici codepoint `[c0, c1)` su `Line.xs`, se si sovrappone a `ps`.
pub fn mdSpanColsForRange(line_text: []const u8, ps: md_layout.PlainSpan, m_start: u32, m_end: u32) ?[2]usize {
    if (m_end <= ps.plain_start or m_start >= ps.plain_end) return null;
    const rel_start: usize = @max(m_start, ps.plain_start) - ps.plain_start;
    const rel_end: usize = @min(m_end, ps.plain_end) - ps.plain_start;
    if (rel_start >= rel_end) return null;

    const span_len: usize = ps.plain_end - ps.plain_start;
    if (ps.text_byte + span_len > line_text.len) return null;
    const slice = line_text[ps.text_byte .. ps.text_byte + span_len];

    var col: usize = ps.col_start;
    var i: usize = 0;
    var c0: usize = ps.col_start;
    var c1: usize = ps.col_start;
    var started = false;
    while (i < slice.len and col < ps.col_end) {
        if (i >= rel_end) break;
        const seq = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
        const step = @min(@as(usize, seq), slice.len - i);
        if (i + step > rel_start) {
            if (!started) {
                c0 = col;
                started = true;
            }
            c1 = col + 1;
        }
        col += 1;
        i += step;
    }
    if (!started or c1 <= c0) return null;
    return .{ c0, c1 };
}

/// Rettangolo logico (prima riga visiva toccata) di un match nel Markdown.
pub fn mdMatchRect(dl: *const DocLayout, m: doc_search.MdMatch) ?MatchRect {
    const mdv = dl.md orelse return null;
    const doc = &mdv.doc;
    if (m.unit >= doc.unit_lines.len) return null;
    const ur = doc.unit_lines[m.unit];
    if (ur.end_line == 0 or ur.first_line >= doc.lines.len) return null;
    const end_line = @min(@as(usize, ur.end_line), doc.lines.len);
    var li: usize = ur.first_line;
    while (li < end_line) : (li += 1) {
        const ln = doc.lines[li];
        for (ln.plain_spans) |ps| {
            if (ps.unit != m.unit) continue;
            if (mdSpanColsForRange(ln.text, ps, m.start, m.end)) |cols| {
                if (cols[1] < ln.xs.len) {
                    return .{
                        .x0 = ln.xs[cols[0]],
                        .y0 = ln.y,
                        .x1 = ln.xs[cols[1]],
                        .y1 = ln.y + ln.h,
                    };
                }
            }
        }
    }
    return null;
}

/// Evidenzia nel viewport i soli match Markdown visibili (ricerca binaria per span).
pub fn drawMdMatches(
    dl: *const DocLayout,
    buf: []u8,
    W: u32,
    H: u32,
    off_y: u32,
    x_src: u32,
    x_dst: u32,
    matches: []const doc_search.MdMatch,
    active_idx: ?usize,
    th: *const ui_theme.Theme,
) void {
    if (matches.len == 0) return;
    const mdv = dl.md orelse return;
    const doc = &mdv.doc;
    if (doc.lines.len == 0) return;
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const oy: f32 = @floatFromInt(off_y);
    const hf: f32 = @floatFromInt(H);
    const dx: f32 = @as(f32, @floatFromInt(x_dst)) - @as(f32, @floatFromInt(x_src));

    var li = mdFirstLine(doc, oy);
    while (li < doc.lines.len) : (li += 1) {
        const ln = doc.lines[li];
        if (ln.y > oy + hf) break;
        const ya: i32 = @intFromFloat(@round(ln.y - oy));
        const yb: i32 = @intFromFloat(@round(ln.y + ln.h - oy));
        for (ln.plain_spans) |ps| {
            // Primo match in `ps.unit` con `end > ps.plain_start`.
            var lo = doc_search.firstMdMatchFromUnit(matches, ps.unit);
            var hi = matches.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const mm = matches[mid];
                if (mm.unit < ps.unit or (mm.unit == ps.unit and mm.end <= ps.plain_start)) lo = mid + 1 else hi = mid;
            }
            var mi = lo;
            while (mi < matches.len) : (mi += 1) {
                const hit = matches[mi];
                if (hit.unit != ps.unit or hit.start >= ps.plain_end) break;
                if (mdSpanColsForRange(ln.text, ps, hit.start, hit.end)) |cols| {
                    if (cols[1] < ln.xs.len) {
                        const xa: i32 = @intFromFloat(@round(ln.xs[cols[0]] + dx));
                        const xb: i32 = @intFromFloat(@round(ln.xs[cols[1]] + dx));
                        const is_active = if (active_idx) |ai| ai == mi else false;
                        blendMatchRect(buf, W, H, xa, ya, xb, yb, 0, Wi, 0, Hi, is_active, th);
                    }
                }
            }
        }
    }
}

/// Rettangolo logico (intera cella) di un match in una tabella CSV / workbook.
pub fn tableMatchRect(dl: *const DocLayout, m: doc_search.TableMatch) ?MatchRect {
    const tl = &(dl.table orelse return null);
    if (m.col >= tl.col_w.len or m.col >= tl.col_x.len) return null;
    if (m.row >= tl.rowCount()) return null;
    const x0 = tl.col_x[m.col];
    const x1 = x0 + tl.col_w[m.col];
    const y0 = pad_y + @as(i32, @intCast(m.row)) * tl.row_h;
    return .{
        .x0 = @floatFromInt(x0),
        .y0 = @floatFromInt(y0),
        .x1 = @floatFromInt(x1),
        .y1 = @floatFromInt(y0 + tl.row_h),
    };
}

/// Evidenzia nel viewport le sole celle di tabella con match (ricerca binaria).
/// Gestisce anche la riga d'intestazione pinnata dentro `header_band` e le
/// celle troncate dalla larghezza colonna; se una cella contiene più match, la
/// dipinge una volta sola dando priorità al match attivo.
pub fn drawTableMatches(
    buf: []u8,
    W: u32,
    H: u32,
    off_y: u32,
    x_src: u32,
    x_dst: u32,
    header_band: u32,
    tl: *const TableLayout,
    matches: []const doc_search.TableMatch,
    active_idx: ?usize,
    th: *const ui_theme.Theme,
) void {
    if (matches.len == 0 or tl.col_w.len == 0 or tl.col_x.len == 0 or tl.row_h <= 0) return;
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const off_i: i32 = @intCast(off_y);
    const hb: i32 = @min(@as(i32, @intCast(header_band)), Hi);
    const dx: i32 = @as(i32, @intCast(x_dst)) - @as(i32, @intCast(x_src));
    const n_visual: i32 = @intCast(tl.rowCount());
    const cx0: i32 = @max(@as(i32, @intCast(x_dst)), 0);
    const cx1: i32 = Wi;

    const drawRange = struct {
        fn run(
            b: []u8,
            w: u32,
            h: u32,
            dx_i: i32,
            clip_x0: i32,
            clip_x1: i32,
            clip_y0: i32,
            clip_y1: i32,
            scroll_y: i32,
            t: *const TableLayout,
            ms: []const doc_search.TableMatch,
            act: ?usize,
            first_row: u32,
            last_row: u32,
            theme: *const ui_theme.Theme,
        ) void {
            var mi = doc_search.firstTableMatchFromRow(ms, first_row);
            while (mi < ms.len and ms[mi].row <= last_row) {
                const r = ms[mi].row;
                const c = ms[mi].col;
                var cell_active = false;
                while (mi < ms.len and ms[mi].row == r and ms[mi].col == c) : (mi += 1) {
                    if (act) |ai| {
                        if (ai == mi) cell_active = true;
                    }
                }
                if (c >= t.col_w.len or c >= t.col_x.len) continue;
                const x0 = t.col_x[c] + dx_i;
                const x1 = x0 + t.col_w[c] - 1;
                const y0 = pad_y + @as(i32, @intCast(r)) * t.row_h - scroll_y;
                blendMatchRect(b, w, h, x0, y0, x1, y0 + t.row_h - 1, clip_x0, clip_x1, clip_y0, clip_y1, cell_active, theme);
            }
        }
    }.run;

    // 1) Corpo visibile (sotto la banda header pinnata).
    const first_body_i: i32 = if (off_i + hb > pad_y) @divFloor(off_i + hb - pad_y, tl.row_h) else 0;
    const last_body_i: i32 = @min(n_visual - 1, @divFloor(off_i + Hi - pad_y, tl.row_h));
    if (last_body_i >= 0 and first_body_i <= last_body_i) {
        const first_row: u32 = @intCast(@max(first_body_i, if (hb > 0) @as(i32, 1) else 0));
        const last_row: u32 = @intCast(last_body_i);
        if (first_row <= last_row) {
            drawRange(buf, W, H, dx, cx0, cx1, hb, Hi, off_i, tl, matches, active_idx, first_row, last_row, th);
        }
    }

    // 2) Intestazione pinnata in cima (row == 0, non scrollata verticalmente).
    if (hb > 0) {
        drawRange(buf, W, H, dx, cx0, cx1, 0, hb, 0, tl, matches, active_idx, 0, 0, th);
    }
}

/// Indice del primo match a partire dalla posizione corrente del viewport
/// (`off_y`); se tutti i match sono sopra, riparte da `0`.
pub fn firstVisibleMatchIndex(dl: *const DocLayout, results: doc_search.Results, off_y: u32, header_band: u32) usize {
    const total = results.len();
    if (total == 0) return 0;
    switch (results) {
        .none => return 0,
        .text => |ms| {
            if (dl.row_spans.len == 0) return 0;
            const line_h = dl.raster.lineHeight();
            if (line_h <= 0) return 0;
            const off_i: i32 = @intCast(off_y);
            const first_row_i = @max(@divFloor(off_i - pad_y, line_h), 0);
            if (first_row_i >= @as(i32, @intCast(dl.row_spans.len))) return 0;
            const byte_off = dl.row_spans[@intCast(first_row_i)].src_start;
            return doc_search.firstTextMatchFrom(ms, byte_off);
        },
        .markdown => |ms| {
            const mdv = dl.md orelse return 0;
            const doc = &mdv.doc;
            if (doc.lines.len == 0) return 0;
            const oy: f32 = @floatFromInt(off_y);
            var li = mdFirstLine(doc, oy);
            while (li < doc.lines.len) : (li += 1) {
                const ln = doc.lines[li];
                if (ln.plain_spans.len == 0) continue;
                const ps = ln.plain_spans[0];
                var lo = doc_search.firstMdMatchFromUnit(ms, ps.unit);
                var hi = ms.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const mm = ms[mid];
                    if (mm.unit < ps.unit or (mm.unit == ps.unit and mm.start < ps.plain_start)) lo = mid + 1 else hi = mid;
                }
                return if (lo < ms.len) lo else 0;
            }
            return 0;
        },
        .table => |ms| {
            const tl = &(dl.table orelse return 0);
            if (tl.row_h <= 0) return 0;
            const off_i: i32 = @intCast(off_y);
            const hb: i32 = @intCast(header_band);
            const first_row_i: i32 = if (off_i + hb > pad_y) @divFloor(off_i + hb - pad_y, tl.row_h) else 0;
            const row_u: u32 = @intCast(@max(first_row_i, 0));
            const idx = doc_search.firstTableMatchFromRow(ms, row_u);
            return if (idx < ms.len) idx else 0;
        },
        .pdf => return 0,
    }
}

/// Evidenzia i match di ricerca PDF sulla pagina `page` (1-based) proiettando
/// tutti i rettangoli normalizzati di ciascun match nello spazio finestra con
/// `rotation`, `zoom` e `pan_x/pan_y` identici a `compose.composeFrame`.
pub fn drawPdfMatches(
    buf: []u8,
    W: u32,
    H: u32,
    src_w: u32,
    src_h: u32,
    rotation: u2,
    zoom: f32,
    pan_x: f32,
    pan_y: f32,
    page: u32,
    pdf: doc_search.PdfResults,
    active_idx: ?usize,
    th: *const ui_theme.Theme,
) void {
    if (pdf.matches.len == 0 or W == 0 or H == 0 or src_w == 0 or src_h == 0) return;
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    for (pdf.matches, 0..) |m, mi| {
        if (m.page != page) continue;
        const start: usize = m.rect_start;
        const end: usize = @min(start + m.rect_len, pdf.rects.len);
        const is_active = if (active_idx) |ai| ai == mi else false;
        for (pdf.rects[start..end]) |r| {
            const sr = doc_search.pdfRectToScreen(r, W, H, src_w, src_h, rotation, zoom, pan_x, pan_y) orelse continue;
            const x0: i32 = @intFromFloat(@floor(sr.x0));
            const y0: i32 = @intFromFloat(@floor(sr.y0));
            const x1: i32 = @intFromFloat(@ceil(sr.x1));
            const y1: i32 = @intFromFloat(@ceil(sr.y1));
            blendMatchRect(buf, W, H, x0, y0, x1, y1, 0, Wi, 0, Hi, is_active, th);
        }
    }
}

// ── Test traduzione match → riga/colonna ─────────────────────────────────────

const testing = std.testing;

test "traduzione match testo: riga spezzata, tab espansi e gutter escluso" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    // Larghezza stretta così la riga lunga va a capo, più una riga con tab iniziale.
    const src = "0123456789abcdefghijKLMNOP\n\ttrovami qui\n";
    const dec: decoder_mod.Decoded = .{ .text = src };
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var metrics: Metrics = undefined;
    var dl = try layoutDoc(gpa, &cache, &dec, "test.zig", .{ .width = 220, .pointsize = 15 }, null, &lines, &metrics);
    defer dl.deinit();

    // Deve esserci il gutter (file .zig) e la prima riga deve spezzarsi su >= 2 Row.
    try testing.expect(dl.gutter_cols > 0);
    try testing.expectEqual(dl.rows.len, dl.row_spans.len);
    try testing.expect(dl.row_spans[0].src_end < 26); // prima riga spezzata

    // 1) Match a cavallo dello spezzamento della prima riga.
    const split_at = dl.row_spans[0].src_end;
    const cross_query = src[split_at - 2 .. split_at + 2];
    var r_cross = try doc_search.searchText(gpa, src, cross_query, 100, null);
    defer r_cross.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_cross.results.text.len);
    const hit_cross = r_cross.results.text[0];
    const c_row0 = textMatchColsOnRow(src, dl.row_spans[0], hit_cross);
    const c_row1 = textMatchColsOnRow(src, dl.row_spans[1], hit_cross);
    try testing.expect(c_row0 != null);
    try testing.expect(c_row1 != null);
    try testing.expectEqual(@as(i32, 2), c_row0.?[1] - c_row0.?[0]);
    try testing.expectEqual(@as(i32, 0), c_row1.?[0]);
    try testing.expectEqual(@as(i32, 2), c_row1.?[1]);

    // 2) Match dopo un tab: colonna visiva = 4 (non offset 1 nel file!).
    var r_tab = try doc_search.searchText(gpa, src, "trovami", 100, null);
    defer r_tab.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_tab.results.text.len);
    const hit_tab = r_tab.results.text[0];
    const row_tab = textRowIndexForOffset(dl.row_spans, hit_tab.start);
    const c_tab = textMatchColsOnRow(src, dl.row_spans[row_tab], hit_tab).?;
    try testing.expectEqual(@as(i32, 4), c_tab[0]);
    try testing.expectEqual(@as(i32, 11), c_tab[1]);

    // Il rettangolo del match è dopo il gutter.
    const rect_tab = textMatchRect(&dl, src, hit_tab).?;
    const expected_x0: f32 = @floatFromInt(pad_x + @as(i32, @intCast(dl.gutter_cols)) * dl.raster.advance + 4 * dl.raster.advance);
    try testing.expectEqual(expected_x0, rect_tab.x0);

    // I numeri di riga nel gutter non fanno match.
    var r_gutter = try doc_search.searchText(gpa, src, " 2 ", 100, null);
    defer r_gutter.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), r_gutter.results.text.len);
}

test "traduzione match Markdown: grassetto a cavallo di wrap, link e tabella" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    const src =
        \\Paragrafo con parole iniziali lunghe per forzare **ciao** mondo qui
        \\e un [link utile](https://example.org).
        \\
        \\| ColA | ColB |
        \\|------|------|
        \\| uno  | ciao |
    ;
    var parsed: MdParsed = .{};
    defer parsed.deinit();
    const blocks = try parsed.get(gpa, 1, src);

    const dec: decoder_mod.Decoded = .{ .markdown = .{ .content = src } };
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var metrics: Metrics = undefined;
    // Larghezza stretta per forzare il wrap tra "ciao" e "mondo".
    var dl = try layoutDoc(gpa, &cache, &dec, "doc.md", .{ .width = 240, .pointsize = 15 }, blocks, &lines, &metrics);
    defer dl.deinit();

    var r = try doc_search.searchMarkdown(gpa, blocks, "ciao mondo", 100, null);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r.results.markdown.len);
    const hit = r.results.markdown[0];
    const rect = mdMatchRect(&dl, hit);
    try testing.expect(rect != null);
    try testing.expect(rect.?.x1 > rect.?.x0);

    // Verifica anche match nella seconda cella della tabella Markdown.
    var r_tbl = try doc_search.searchMarkdown(gpa, blocks, "ciao", 100, null);
    defer r_tbl.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), r_tbl.results.markdown.len);
    const rect_cell = mdMatchRect(&dl, r_tbl.results.markdown[1]);
    try testing.expect(rect_cell != null);
    try testing.expect(rect_cell.?.y0 > rect.?.y0);
}

test "traduzione match tabella CSV: header, colonna fuori vista a destra e cella troncata" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    var hdr = [_][]const u8{ "Col0", "Col1", "Col2", "Destra" };
    var long_cell_buf: [200]u8 = @splat('x');
    @memcpy(long_cell_buf[180..187], "NASCOST");
    var r0 = [_][]const u8{ "val0", "val1", "val2", "fuori_vista" };
    var r1 = [_][]const u8{ &long_cell_buf, "b", "c", "d" };
    var rows = [_][][]const u8{ &r0, &r1 };
    const csv: decoder_mod.CsvData = .{ .headers = &hdr, .rows = &rows };
    const dec: decoder_mod.Decoded = .{ .csv = csv };

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var metrics: Metrics = undefined;
    var dl = try layoutDoc(gpa, &cache, &dec, "dati.csv", .{ .width = 300, .pointsize = 15 }, null, &lines, &metrics);
    defer dl.deinit();

    // Match nell'ultima colonna (x0 > 300: fuori vista a destra in finestra stretta).
    var r_right = try doc_search.searchTable(gpa, csv, "fuori_vista", 100, null);
    defer r_right.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_right.results.table.len);
    const rect_r = tableMatchRect(&dl, r_right.results.table[0]).?;
    try testing.expect(rect_r.x0 > 0);
    try testing.expect(rect_r.x1 > rect_r.x0);
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y + dl.table.?.row_h)), rect_r.y0);

    // Match dentro una cella troncata oltre max_col_px: comunque trovato ed evidenziabile.
    var r_trunc = try doc_search.searchTable(gpa, csv, "nascost", 100, null);
    defer r_trunc.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_trunc.results.table.len);
    const rect_t = tableMatchRect(&dl, r_trunc.results.table[0]).?;
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y + 2 * dl.table.?.row_h)), rect_t.y0);

    // Match nell'intestazione (row 0) e verifica firstVisibleMatchIndex.
    var r_hdr = try doc_search.searchTable(gpa, csv, "destra", 100, null);
    defer r_hdr.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_hdr.results.table.len);
    const rect_h = tableMatchRect(&dl, r_hdr.results.table[0]).?;
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y)), rect_h.y0);
    try testing.expectEqual(@as(usize, 0), firstVisibleMatchIndex(&dl, r_hdr.results, 0, 0));
}

fn expectLayoutEqual(inc_dl: *const DocLayout, inc_lines: []const []const u8, full_dl: *const DocLayout, full_lines: []const []const u8, src: []const u8) !void {
    try testing.expectEqual(full_dl.height, inc_dl.height);
    try testing.expectEqual(full_dl.width, inc_dl.width);
    try testing.expectEqual(full_dl.gutter_cols, inc_dl.gutter_cols);
    try testing.expectEqual(full_dl.rows.len, inc_dl.rows.len);
    try testing.expectEqual(full_dl.row_spans.len, inc_dl.row_spans.len);
    try testing.expectEqual(full_lines.len, inc_lines.len);
    for (full_dl.rows, inc_dl.rows) |frow, irow| {
        try testing.expectEqual(frow.len, irow.len);
        for (frow, irow) |fr, ir| {
            try testing.expectEqual(fr.role, ir.role);
            try testing.expectEqual(fr.style, ir.style);
            try testing.expectEqualStrings(fr.slice(src), ir.slice(src));
        }
    }
    for (full_dl.row_spans, inc_dl.row_spans) |fs, is| {
        try testing.expectEqual(fs, is);
    }
    for (full_lines, inc_lines) |fl, il| {
        try testing.expectEqualStrings(fl, il);
    }
}

test "layout incrementale equivalente al layout completo su pezzi casuali (tab, UTF-8 spezzato, wrap, CRLF)" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    // Costruisce un sorgente ricco di casi limite: CRLF, righe lunghe con wrap,
    // tab multipli che si spezzano a capo, accenti UTF-8 multi-byte, emoji 4-byte,
    // righe vuote, commenti e keyword Zig.
    const corpus =
        "const x = 42; // caffè e perché\r\n" ++
        "\t\tlinea con tab iniziali e una coda molto lunga 0123456789abcdefghijKLMNOPQRSTUVWXYZ per forzare il wrap su piu righe\r\n" ++
        "\r\n" ++
        "UTF-8 multi-byte: àèìòù Σπυρίδων Жизнь 🚀🎉🔥 fine\n" ++
        "pub fn main() void {\n" ++
        "\tconst s = \"stringa\tcon\ttab\te\taccenti: èéàòù\";\n" ++
        "}\r\n" ++
        "riga finale senza newline e con\ttab\te\tcaratteri\tmulti-byte: 日本語テスト 1234567890abcdefghij";

    const names = [_][]const u8{ "app.zig", "note.unknownext" };
    for (names) |name| {
        const opts = RenderOpts{ .width = 240, .pointsize = 15 };
        var prng = std.Random.DefaultPrng.init(0xC0FFEE_82);
        const rnd = prng.random();

        var cur_buf: std.ArrayList(u8) = .empty;
        defer cur_buf.deinit(gpa);

        var inc_lines: std.ArrayList([]const u8) = .empty;
        defer {
            for (inc_lines.items) |l| gpa.free(l);
            inc_lines.deinit(gpa);
        }
        var inc_metrics: Metrics = undefined;
        const dec0: decoder_mod.Decoded = .{ .text = "" };
        var inc_dl = try layoutDoc(gpa, &cache, &dec0, name, opts, null, &inc_lines, &inc_metrics);
        defer inc_dl.deinit();

        var pos: usize = 0;
        while (pos < corpus.len) {
            // Pezzi da 1 a 19 byte (così spezziamo spesso UTF-8, `\r\n`, tab e parole).
            const step = @min(corpus.len - pos, rnd.intRangeAtMost(usize, 1, 19));
            try cur_buf.appendSlice(gpa, corpus[pos .. pos + step]);
            pos += step;

            const res = try inc_dl.appendText(cur_buf.items, &inc_lines);
            switch (res) {
                .appended => {},
                .need_full_rebuild => {
                    inc_dl.deinit();
                    for (inc_lines.items) |l| gpa.free(l);
                    inc_lines.clearRetainingCapacity();
                    const dec_r: decoder_mod.Decoded = .{ .text = cur_buf.items };
                    inc_dl = try layoutDoc(gpa, &cache, &dec_r, name, opts, null, &inc_lines, &inc_metrics);
                },
                .no_change => unreachable,
            }

            // Confronta a OGNI passo col layout completo costruito da zero.
            var full_lines: std.ArrayList([]const u8) = .empty;
            defer {
                for (full_lines.items) |l| gpa.free(l);
                full_lines.deinit(gpa);
            }
            var full_metrics: Metrics = undefined;
            const dec_f: decoder_mod.Decoded = .{ .text = cur_buf.items };
            var full_dl = try layoutDoc(gpa, &cache, &dec_f, name, opts, null, &full_lines, &full_metrics);
            defer full_dl.deinit();

            try expectLayoutEqual(&inc_dl, inc_lines.items, &full_dl, full_lines.items, cur_buf.items);
        }
    }
}

test "layout incrementale: allargamento gutter richiede rebuild e buffer spostato resta valido" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    // 97 righe con '\n' (98 righe logiche, gutter a 2 cifre); +1 → 99 (ancora 2 cifre,
    // incrementale); +1 → 100 (3 cifre → need_full_rebuild).
    var b1: std.ArrayList(u8) = .empty;
    for (0..97) |i| try b1.print(gpa, "riga {d}\n", .{i + 1});
    const buf1 = try b1.toOwnedSlice(gpa);

    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var metrics: Metrics = undefined;
    const dec1: decoder_mod.Decoded = .{ .text = buf1 };
    const opts = RenderOpts{ .width = 360, .pointsize = 15 };
    var dl = try layoutDoc(gpa, &cache, &dec1, "server.log", opts, null, &lines, &metrics);
    defer dl.deinit();

    // Alloca un NUOVO buffer a indirizzo diverso, libera il vecchio e verifica
    // che né appendText né paintDocViewport leggano memoria liberata.
    const extra = "riga 99\n";
    const buf2 = try gpa.alloc(u8, buf1.len + extra.len);
    defer gpa.free(buf2);
    @memcpy(buf2[0..buf1.len], buf1);
    @memcpy(buf2[buf1.len..], extra);
    gpa.free(buf1); // buf1 non esiste più!

    const r_ok = try dl.appendText(buf2, &lines);
    try testing.expect(r_ok == .appended);
    const frame = try gpa.alignedAlloc(u8, .@"4", 360 * 120 * 4);
    defer gpa.free(frame);
    try paintDocViewport(&dl, buf2, frame, 360, 120, 0, 0, 0, &ui_theme.dark);

    // Ora supera 99 righe → 3 cifre nel gutter → need_full_rebuild.
    const more = "riga 100\nriga 101\n";
    const buf3 = try gpa.alloc(u8, buf2.len + more.len);
    defer gpa.free(buf3);
    @memcpy(buf3[0..buf2.len], buf2);
    @memcpy(buf3[buf2.len..], more);
    const r_reb = try dl.appendText(buf3, &lines);
    try testing.expect(r_reb == .need_full_rebuild);
}
