//! Layout ritenuto e pittura per viewport delle tabelle (CSV e fogli di
//! workbook) più la barra delle linguette dei workbook (#85).
//!
//! Usa font proporzionale (`glyph.Family.sans`): larghezze colonna e
//! rilevamento numerico sono stimati su un campione (`table_sample_rows`) una
//! volta sola per (dati, larghezza, zoom), poi `paintViewport` dipinge solo le
//! righe visibili con header ancorato, zebra e gridline.

const std = @import("std");
const i18n = @import("i18n.zig");
const utf8_lossy = @import("utf8_lossy.zig");
const decoder_mod = @import("decoder.zig");
const glyph = @import("glyph.zig");
const doc_search = @import("doc_search.zig");
const ui_theme = @import("ui_theme.zig");
const Rgb = glyph.Rgb;

/// Margini tipografici della tabella (allineati a `text_render.zig`).
pub const pad_x: i32 = 6;
pub const pad_y: i32 = 6;

/// Righe campionate per stimare le larghezze di colonna e la numericità di una
/// tabella. Misurare TUTTE le celle di un csv da 12k righe costa quanto
/// rasterizzarlo; l'header più le prime righe danno colonne indistinguibili
/// nella pratica (le celle più lunghe che arrivano dopo vengono troncate oltre
/// `max_col_px`).
const table_sample_rows: usize = 2000;

/// Corpo base del testo tabellare (celle/header csv/xlsx) in pixel a zoom 1.
/// 13.5 = esattamente il `TextStyle::Body` di egui in ../viewer; abbinato allo
/// scaling per-em in glyph.zig (`.sans`) la resa è identica a viewer.
const table_body_px_1x: f32 = 13.5;

const cell_pad_x: i32 = 12; // padding orizzontale dentro le celle
const row_extra: i32 = 8; // altezza extra per riga (respiro verticale)
const max_col_px: i32 = 380; // larghezza massima di una colonna

// Barra delle linguette (workbook multi-foglio).
const tab_bar_h: i32 = 30;
const tab_pad_x: i32 = 16;

fn pxHeight(pointsize: usize) f32 {
    return @as(f32, @floatFromInt(pointsize)) * 96.0 / 72.0;
}

fn tableTextPx(pointsize: usize) f32 {
    return table_body_px_1x * (@as(f32, @floatFromInt(pointsize)) / 15.0);
}

/// Layout ritenuto di una tabella (csv, o foglio attivo di un workbook):
/// larghezze di colonna, colonne numeriche e metriche di riga, calcolati UNA
/// volta per (dati, larghezza, zoom). La pittura avviene per viewport
/// (`paintViewport`), senza bitmap intera.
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

/// Risultato della costruzione del layout tabellare (usato da `text_render.layoutDoc`).
pub const Built = struct {
    table: TableLayout,
    raster: *glyph.Raster,
    width: usize,
    height: usize,
};

/// Costruisce il layout ritenuto di una tabella (allocando `col_w`, `col_x` e
/// `numeric` dentro `arena`).
pub fn buildLayout(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    cache: *glyph.RasterCache,
    c: decoder_mod.CsvData,
    min_width: usize,
    pointsize: usize,
) !Built {
    const raster = try cache.get(gpa, tableTextPx(pointsize), .sans);
    const row_h: i32 = raster.lineHeight() + row_extra;

    if (c.headers.len == 0) {
        return .{
            .table = .{ .csv = c, .col_w = &.{}, .numeric = &.{}, .row_h = row_h, .gutter_w = 0 },
            .raster = raster,
            .width = @max(min_width, 2 * @as(usize, @intCast(pad_x)) + 1),
            .height = @intCast(2 * pad_y + row_h),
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
        .table = .{ .csv = c, .col_w = cm.col_w, .col_x = col_x, .numeric = cm.numeric, .row_h = row_h, .gutter_w = cm.gutter_w },
        .raster = raster,
        .width = @max(min_width, @as(usize, @intCast(cm.content_w))),
        .height = @intCast(2 * pad_y + n_visual * row_h),
    };
}

/// Dipinge nel buffer RGBA della finestra (W×H) la porzione visibile di una
/// tabella: sfondo, zebra, gridline, header ancorato in cima (`header_band`) e
/// testo delle SOLE righe che intersecano il viewport.
pub fn paintViewport(
    tl: *const TableLayout,
    raster: *glyph.Raster,
    doc_w: usize,
    doc_h: usize,
    buf: []u8,
    W: u32,
    H: u32,
    off_y: u32,
    x_src: u32,
    x_dst: u32,
    header_band: u32,
    th: *const ui_theme.Theme,
) !void {
    const Wi: i32 = @intCast(W);
    const Hi: i32 = @intCast(H);
    const src_w: i32 = @intCast(doc_w);
    const src_h: i32 = @intCast(doc_h);
    const xd: i32 = @intCast(x_dst);
    const xs: i32 = @intCast(x_src);
    const off_i: i32 = @intCast(off_y);
    const hb: i32 = @min(@as(i32, @intCast(header_band)), Hi);
    const copy_w: i32 = @min(src_w, Wi);
    const dx: i32 = xd - xs;
    const cx0: i32 = @max(xd, 0);
    const cx1: i32 = @min(xd + copy_w, Wi);

    const row_h = tl.row_h;
    const n_visual: i32 = if (tl.col_w.len == 0) 1 else 1 + @as(i32, @intCast(tl.csv.rows.len));
    const body_bot: i32 = pad_y + n_visual * row_h;

    const words: []u32 = @as([*]u32, @ptrCast(@alignCast(buf.ptr)))[0 .. @as(usize, W) * H];
    const stride: usize = @intCast(W);

    // 1) Fondo per riga di destinazione: margini trasparenti (vetro), corpo a
    //    memset u32 con colore header / zebra / normale.
    var py: i32 = 0;
    while (py < Hi) : (py += 1) {
        const row = words[@as(usize, @intCast(py)) * stride ..][0..stride];
        @memset(row, 0);
        if (cx1 <= cx0) continue;
        const sy: i32 = if (py < hb) py else py + off_i;
        if (sy < 0 or sy >= src_h) continue;
        @memset(row[@intCast(cx0)..@intCast(cx1)], tableRowBgWord(sy, row_h, n_visual, tl.col_w.len == 0, th));
    }

    if (tl.col_w.len == 0) {
        const lut = glyph.RunLut.init(th.table_bg, th.doc_fg, true);
        try drawTextRgbaClip(raster, buf, Wi, cx0, cx1, 0, Hi, pad_x + dx, pad_y + raster.ascent, .regular, i18n.tr().doc_empty_table, th.doc_fg, Wi, &lut);
        return;
    }

    // 2) Gridline verticali ai confini di colonna (1 px).
    {
        const grid_w = opaqueWord(th.table_grid);
        var gx: i32 = pad_x + tl.gutter_w;
        var bi: usize = 0;
        while (true) {
            const wx = gx - 1 + dx;
            if (wx >= cx1) break;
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

    // 3) Testo delle sole linee che intersecano il viewport.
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

fn tableRowBgWord(sy: i32, row_h: i32, n_visual: i32, empty: bool, th: *const ui_theme.Theme) u32 {
    if (empty) return opaqueWord(th.table_bg);
    const body_bot = pad_y + n_visual * row_h;
    if (sy < pad_y or sy >= body_bot) return opaqueWord(th.table_bg);
    if (sy == pad_y + row_h - 1) return opaqueWord(th.table_grid);
    const line = @divTrunc(sy - pad_y, row_h);
    if (line == 0) return opaqueWord(th.table_header_bg);
    const ri = line - 1;
    return opaqueWord(if (@mod(ri, 2) == 1) th.table_zebra else th.table_bg);
}

inline fn opaqueWord(color: Rgb) u32 {
    return @as(u32, color.r) | (@as(u32, color.g) << 8) | (@as(u32, color.b) << 16) | (@as(u32, 0xff) << 24);
}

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
            if (x + dx >= cx1) break;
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

fn fillBackground(pixels: []u8, color: Rgb) void {
    var i: usize = 0;
    while (i + 4 <= pixels.len) : (i += 4) {
        pixels[i + 0] = color.r;
        pixels[i + 1] = color.g;
        pixels[i + 2] = color.b;
        pixels[i + 3] = 255;
    }
}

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

/// Vero se `t` (testo già trimmato) rappresenta un numero (per allineamento a
/// destra nelle colonne tabellari).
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

    var num_buf: [24]u8 = undefined;
    const last_num = std.fmt.bufPrint(&num_buf, "{d}", .{c.rows.len}) catch "0";
    const gutter_w: i32 = @max(try measureText(raster, .bold, "#"), try measureText(raster, .regular, last_num)) + 2 * cell_pad_x;

    var content_w: i32 = pad_x + gutter_w;
    for (col_w) |wd| content_w += wd;
    content_w += pad_x;
    return .{ .col_w = col_w, .numeric = numeric, .gutter_w = gutter_w, .content_w = content_w };
}

/// Dimensione NATURALE della tabella in pixel (larghezza = gutter + tutte le
/// colonne + margini; altezza = header + righe). Usata per dimensionare la
/// finestra sulle colonne.
pub fn naturalSize(gpa: std.mem.Allocator, c: decoder_mod.CsvData, pointsize: usize) !struct { w: usize, h: usize } {
    var raster = try glyph.Raster.initFamily(gpa, tableTextPx(pointsize), .sans);
    defer raster.deinit();
    const row_h: i32 = raster.lineHeight() + row_extra;
    const ncols = c.headers.len;
    const height: i32 = 2 * pad_y + (1 + @as(i32, @intCast(c.rows.len))) * row_h;
    if (ncols == 0) return .{ .w = 480, .h = @intCast(@max(height, 2 * pad_y + row_h)) };

    const cm = try measureColumns(gpa, &raster, c);
    defer gpa.free(cm.col_w);
    defer gpa.free(cm.numeric);
    return .{ .w = @intCast(cm.content_w), .h = @intCast(height) };
}

/// Rende la barra delle linguette di un workbook: una linguetta per foglio, con
/// il nome; quella `active` è evidenziata (sfondo del foglio + accent + testo in
/// grassetto). Riempie `bounds_out[i]` col bordo destro X della linguetta i (per
/// l'hit-test dei click), fino a `bounds_out.len` linguette.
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
            fillRect(pixels, w, h, x, 0, x_end, 2, th.tab_accent);
        }
        fillRect(pixels, w, h, x_end - 1, 0, x_end, h_i, th.table_grid);
        const col = if (i == active) th.tab_text_active else th.tab_text;
        try drawText(raster, pixels, w_i, h_i, x + tab_pad_x, base, if (i == active) .bold else .regular, s.name, col, x_end - tab_pad_x / 2);
        if (i < bounds_out.len) bounds_out[i] = @intCast(@max(x_end, 0));
        x = x_end;
    }

    return .{ .width = w, .height = h, .pixels = pixels, .name = try gpa.dupe(u8, "tabbar") };
}

/// Fonde un rettangolo di evidenziazione ricerca nel buffer RGBA (condiviso
/// con `text_render.zig` senza dipendenze circolari).
pub fn blendMatchRect(buf: []u8, W: u32, H: u32, x0_in: i32, y0_in: i32, x1_in: i32, y1_in: i32, clip_x0: i32, clip_x1: i32, clip_y0: i32, clip_y1: i32, active: bool, th: *const ui_theme.Theme) void {
    const xa = @max(x0_in, clip_x0);
    const xb = @min(x1_in, clip_x1);
    const ya = @max(y0_in, clip_y0);
    const yb = @min(y1_in, clip_y1);
    if (xa >= xb or ya >= yb) return;
    const w_usize: usize = W;
    if (!active) {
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

/// Rettangolo logico (intera cella) di un match in una tabella CSV / workbook.
pub fn matchRect(tl: *const TableLayout, m: doc_search.TableMatch) ?doc_search.MatchRect {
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
pub fn drawMatches(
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

    const first_body_i: i32 = if (off_i + hb > pad_y) @divFloor(off_i + hb - pad_y, tl.row_h) else 0;
    const last_body_i: i32 = @min(n_visual - 1, @divFloor(off_i + Hi - pad_y, tl.row_h));
    if (last_body_i >= 0 and first_body_i <= last_body_i) {
        const first_row: u32 = @intCast(@max(first_body_i, if (hb > 0) @as(i32, 1) else 0));
        const last_row: u32 = @intCast(last_body_i);
        if (first_row <= last_row) {
            drawRange(buf, W, H, dx, cx0, cx1, hb, Hi, off_i, tl, matches, active_idx, first_row, last_row, th);
        }
    }

    if (hb > 0) {
        drawRange(buf, W, H, dx, cx0, cx1, 0, hb, 0, tl, matches, active_idx, 0, 0, th);
    }
}

/// Indice del primo match tabellare visibile a partire da `off_y`.
pub fn firstVisibleMatchIndex(tl: *const TableLayout, matches: []const doc_search.TableMatch, off_y: u32, header_band: u32) usize {
    if (matches.len == 0 or tl.row_h <= 0) return 0;
    const off_i: i32 = @intCast(off_y);
    const hb: i32 = @intCast(header_band);
    const first_row_i: i32 = if (off_i + hb > pad_y) @divFloor(off_i + hb - pad_y, tl.row_h) else 0;
    const row_u: u32 = @intCast(@max(first_row_i, 0));
    const idx = doc_search.firstTableMatchFromRow(matches, row_u);
    return if (idx < matches.len) idx else 0;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "traduzione match tabella CSV: header, colonna fuori vista a destra e cella troncata" {
    const gpa = testing.allocator;
    var cache = glyph.RasterCache{};
    defer cache.deinit(gpa);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var hdr = [_][]const u8{ "Col0", "Col1", "Col2", "Destra" };
    var long_cell_buf: [200]u8 = @splat('x');
    @memcpy(long_cell_buf[180..187], "NASCOST");
    var r0 = [_][]const u8{ "val0", "val1", "val2", "fuori_vista" };
    var r1 = [_][]const u8{ &long_cell_buf, "b", "c", "d" };
    var rows = [_][][]const u8{ &r0, &r1 };
    const csv: decoder_mod.CsvData = .{ .headers = &hdr, .rows = &rows };

    const built = try buildLayout(arena_state.allocator(), gpa, &cache, csv, 300, 15);
    const tl = &built.table;

    var r_right = try doc_search.searchTable(gpa, csv, "fuori_vista", 100, null);
    defer r_right.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_right.results.table.len);
    const rect_r = matchRect(tl, r_right.results.table[0]).?;
    try testing.expect(rect_r.x0 > 0);
    try testing.expect(rect_r.x1 > rect_r.x0);
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y + tl.row_h)), rect_r.y0);

    var r_trunc = try doc_search.searchTable(gpa, csv, "nascost", 100, null);
    defer r_trunc.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_trunc.results.table.len);
    const rect_t = matchRect(tl, r_trunc.results.table[0]).?;
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y + 2 * tl.row_h)), rect_t.y0);

    var r_hdr = try doc_search.searchTable(gpa, csv, "destra", 100, null);
    defer r_hdr.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r_hdr.results.table.len);
    const rect_h = matchRect(tl, r_hdr.results.table[0]).?;
    try testing.expectEqual(@as(f32, @floatFromInt(pad_y)), rect_h.y0);
    try testing.expectEqual(@as(usize, 0), firstVisibleMatchIndex(tl, r_hdr.results.table, 0, 0));
}
