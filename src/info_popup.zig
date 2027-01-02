//! Scheda informazioni sul file (tasto `i`): nome, tipo, dimensioni del contenuto,
//! peso su disco, data di modifica, posizione nella cartella. Resta aperta finché
//! non si ripreme `i` (o Esc) e segue il file mentre si naviga con le frecce: il
//! render worker la ricostruisce a ogni nuovo contenuto (`load_seq`).

const std = @import("std");
const builtin = @import("builtin");
const zicro = @import("zicro");
const paint = zicro.paint;
const glyph = @import("glyph.zig");
const ui_theme = @import("ui_theme.zig");
const overlay_ui = @import("overlay_ui.zig");
const decoder_mod = @import("decoder.zig");
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const i18n = @import("i18n.zig");
const has_video = @import("build_options").video;
const info_fmt = @import("info_format.zig");
const grouped = info_fmt.grouped;
const decimal = info_fmt.decimal;
const humanSize = info_fmt.humanSize;
const dateTime = info_fmt.dateTime;
const utf8Floor = info_fmt.utf8Floor;
const ellipsize = info_fmt.ellipsize;

const max_rows = 12;
const label_cols = 13; // colonna delle etichette, in caratteri
const value_cols = 40;

// Verifica in compilazione che ogni etichetta in ogni lingua stia nella colonna.
comptime {
    const label_fields = [_]i18n.Field{
        .info_lbl_type,     .info_lbl_resolution, .info_lbl_address,  .info_lbl_page,
        .info_lbl_vertices, .info_lbl_faces,      .info_lbl_bounds,   .info_lbl_entries,
        .info_lbl_rows,     .info_lbl_columns,    .info_lbl_sheets,   .info_lbl_incomplete,
        .info_lbl_archive,  .info_lbl_size,       .info_lbl_modified, .info_lbl_folder,
        .info_lbl_position, .info_lbl_duration,
    };
    for (@typeInfo(i18n.Lang).@"enum".field_values) |val| {
        const l: i18n.Lang = @fromBackingInt(@intCast(val));
        const t = i18n.table(l);
        for (label_fields) |f| {
            const s = @field(t, @tagName(f));
            const cps = std.unicode.utf8CountCodepoints(s) catch @compileError("UTF-8 non valido");
            if (cps >= label_cols) @compileError("etichetta scheda info troppo lunga: " ++ s);
        }
    }
}

/// Testo di una riga, in un buffer fisso: la scheda vive nello stato condiviso.
const Buf = struct {
    b: [192]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Buf) []const u8 {
        return self.b[0..self.len];
    }

    fn set(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(&self.b, fmt, args) catch {
            // Troppo lungo: si tiene quello che ci sta, tagliato su un carattere intero.
            var w: std.Io.Writer = .fixed(&self.b);
            w.print(fmt, args) catch {};
            self.len = utf8Floor(self.b[0..w.end]);
            return;
        };
        self.len = out.len;
    }
    fn setText(self: *Buf, txt: []const u8) void {
        if (txt.len <= self.b.len) {
            @memcpy(self.b[0..txt.len], txt);
            self.len = txt.len;
        } else {
            @memcpy(&self.b, txt[0..self.b.len]);
            self.len = utf8Floor(&self.b);
        }
    }
};

const Row = struct { label: []const u8, value: Buf = .{} };

pub const Card = struct {
    /// `load_seq` del contenuto descritto (0 = da costruire).
    seq: u32 = 0,
    title: Buf = .{},
    rows: [max_rows]Row = undefined,
    n: usize = 0,

    fn add(self: *Card, label: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.n == max_rows) return;
        self.rows[self.n] = .{ .label = label };
        self.rows[self.n].value.set(fmt, args);
        self.n += 1;
    }

    fn addText(self: *Card, label: []const u8, txt: []const u8) void {
        if (self.n == max_rows) return;
        self.rows[self.n] = .{ .label = label };
        self.rows[self.n].value.setText(txt);
        self.n += 1;
    }

    fn addTr(self: *Card, label: []const u8, comptime field: i18n.Field, args: anytype) void {
        if (self.n == max_rows) return;
        self.rows[self.n] = .{ .label = label };
        switch (i18n.lang()) {
            inline else => |cl| {
                const fmt = comptime @field(i18n.table(cl), @tagName(field));
                self.rows[self.n].value.set(fmt, args);
            },
        }
        self.n += 1;
    }

    fn addPlural(self: *Card, label: []const u8, comptime field: i18n.Field, n: anytype, args: anytype) void {
        if (self.n == max_rows) return;
        self.rows[self.n] = .{ .label = label };
        switch (i18n.lang()) {
            inline else => |cl| {
                const p: i18n.Plural = comptime @field(i18n.table(cl), @tagName(field));
                if (n == 1) self.rows[self.n].value.set(p.one, args) else self.rows[self.n].value.set(p.other, args);
            },
        }
        self.n += 1;
    }
};

/// Ricostruisce `state.shared.info_card` per il contenuto corrente. Con
/// `state.shared.mutex` acquisito (legge `decoded`, il player, la lista dei file).
pub fn build(state: *GuiAppState) void {
    const tr = i18n.tr();
    const card = &state.shared.info_card;
    card.* = .{ .seq = state.shared.load_seq };
    // Uno stream non ha un percorso: si descrive col titolo e col suo indirizzo.
    var link_buf: [96]u8 = undefined;
    const stream_title = state.shared.source.streamTitle();
    const stream = stream_title.len > 0;
    const path = if (stream) streamLink(state, &link_buf) else state.shared.current_file_path;
    const target = decoder_mod.DocTarget.parse(path);
    const clean = target.path;
    const url = stream or std.mem.indexOf(u8, path, "://") != null;
    const entry_opt = target.archiveEntry();
    const in_archive = entry_opt != null;
    const ext = decoder_mod.getExtension(clean);
    var ext_up: [12]u8 = undefined;
    const EXT = std.ascii.upperString(ext_up[0..@min(ext.len, ext_up.len)], ext[0..@min(ext.len, ext_up.len)]);

    // Titolo: il nome del file (della voce, dentro un archivio).
    const name = if (stream) stream_title else if (entry_opt) |e| std.fs.path.basename(e) else if (url) path else std.fs.path.basename(clean);
    card.title.set("{s}", .{name});

    // Tipo e dettagli del contenuto.
    const vs = &state.video;
    if (comptime has_video) if (vs.isActive()) {
        const is_video = state.shared.av_has_video and !vs.audio_only;
        if (vs.midi != null) {
            card.addText(tr.info_lbl_type, tr.info_val_midi);
        } else if (url) {
            card.addText(tr.info_lbl_type, if (is_video) tr.info_val_video_stream else tr.info_val_audio_stream);
        } else if (is_video) {
            card.addTr(tr.info_lbl_type, .info_val_video_ext, .{ .ext = EXT });
        } else {
            card.addTr(tr.info_lbl_type, .info_val_audio_ext, .{ .ext = EXT });
        }
        if (vs.decoder) |d| if (d.src_w > 0 and d.src_h > 0)
            card.add(tr.info_lbl_resolution, "{d} × {d}", .{ d.src_w, d.src_h });
        if (vs.dur_s > 0) addDuration(card, vs.dur_s);
        if (url and path.len > 0) card.add(tr.info_lbl_address, "{s}", .{path});
        addFileRows(state, card, clean, in_archive, url);
        return;
    };
    // Al posto del contenuto c'è un messaggio d'errore (file illeggibile): niente
    // dettagli del contenuto, solo quelli del file.
    if (state.shared.source.isMessage()) {
        card.addTr(tr.info_lbl_type, .info_val_unreadable_ext, .{ .ext = if (EXT.len > 0) EXT else "?" });
        addFileRows(state, card, clean, in_archive, url);
        return;
    }
    switch (state.shared.decoded) {
        .image => |img| {
            if (gui_state_mod.isPdfPath(path)) {
                card.addText(tr.info_lbl_type, tr.info_val_pdf);
                const page = target.pageNumber();
                if (img.total_pages > 0) {
                    card.addTr(tr.info_lbl_page, .info_val_page_of, .{ .page = page, .total = img.total_pages });
                }
            } else {
                card.addTr(tr.info_lbl_type, .info_val_image_ext, .{ .ext = EXT });
                const mp = @as(f64, @floatFromInt(img.width * img.height)) / 1e6;
                var mp_buf: [16]u8 = undefined;
                card.add(tr.info_lbl_resolution, "{d} × {d} px  ({s} MP)", .{ img.width, img.height, decimal(&mp_buf, mp) });
            }
        },
        .mesh => |m| {
            card.addTr(tr.info_lbl_type, .info_val_mesh_ext, .{ .ext = EXT });
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            card.add(tr.info_lbl_vertices, "{s}", .{grouped(&b1, m.num_vertices)});
            card.add(tr.info_lbl_faces, "{s}", .{grouped(&b2, m.num_faces)});
            const sx = m.bbox_max[0] - m.bbox_min[0];
            const sy = m.bbox_max[1] - m.bbox_min[1];
            const sz = m.bbox_max[2] - m.bbox_min[2];
            var x1: [16]u8 = undefined;
            var x2: [16]u8 = undefined;
            var x3: [16]u8 = undefined;
            card.add(tr.info_lbl_bounds, "{s} × {s} × {s}", .{ decimal(&x1, sx), decimal(&x2, sy), decimal(&x3, sz) });
        },
        .csv => |c| {
            const archive = gui_state_mod.isArchiveListing(path);
            if (archive) {
                card.addTr(tr.info_lbl_type, .info_val_archive_ext, .{ .ext = EXT });
            } else {
                card.addTr(tr.info_lbl_type, .info_val_table_ext, .{ .ext = EXT });
            }
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            if (archive) {
                card.add(tr.info_lbl_entries, "{s}", .{grouped(&b1, c.rows.len)});
            } else {
                card.add(tr.info_lbl_rows, "{s}", .{grouped(&b1, c.rows.len)});
                card.add(tr.info_lbl_columns, "{s}", .{grouped(&b2, c.headers.len)});
            }
        },
        .workbook => |wb| {
            card.addTr(tr.info_lbl_type, .info_val_spreadsheet_ext, .{ .ext = EXT });
            const sh = wb.sheets[@min(wb.active, wb.sheets.len - 1)];
            card.addTr(tr.info_lbl_sheets, .info_val_sheets_open, .{ .count = wb.sheets.len, .name = sh.name });
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            card.add(tr.info_lbl_rows, "{s}", .{grouped(&b1, sh.data.rows.len)});
            card.add(tr.info_lbl_columns, "{s}", .{grouped(&b2, sh.data.headers.len)});
        },
        .markdown => |md| {
            if (isOffice(ext)) {
                card.addTr(tr.info_lbl_type, .info_val_doc_ext, .{ .ext = EXT });
            } else {
                card.addText(tr.info_lbl_type, tr.info_val_markdown);
                addLines(card, md.content);
            }
        },
        .text, .text_partial => {
            const tc = state.shared.decoded.textSlice().?;
            if (isOffice(ext)) {
                card.addTr(tr.info_lbl_type, .info_val_doc_ext, .{ .ext = EXT });
            } else if (ext.len > 0) {
                card.addTr(tr.info_lbl_type, .info_val_text_ext, .{ .ext = EXT });
            } else {
                card.addText(tr.info_lbl_type, tr.info_val_text);
            }
            addLines(card, tc);
        },
        .err => card.addText(tr.info_lbl_type, tr.info_val_unreadable),
    }
    if (state.shared.truncation_reason.len > 0) {
        card.add(tr.info_lbl_incomplete, "{s}", .{state.shared.truncation_reason});
    }
    addFileRows(state, card, clean, in_archive, url);
}

/// Indirizzo della pagina dello stream in riproduzione ("" se non c'è).
fn streamLink(state: *GuiAppState, buf: []u8) []const u8 {
    const id = state.shared.yt.current_id orelse return "";
    return std.fmt.bufPrint(buf, "https://www.youtube.com/watch?v={s}", .{id}) catch "";
}

/// Righe comuni: peso, data, cartella, posizione nella cartella.
fn addFileRows(state: *GuiAppState, card: *Card, clean: []const u8, in_archive: bool, url: bool) void {
    const tr = i18n.tr();
    if (url) return;
    if (in_archive) {
        card.add(tr.info_lbl_archive, "{s}", .{std.fs.path.basename(clean)});
    } else if (std.Io.Dir.cwd().statFile(state.io, clean, .{})) |st| {
        var b: [32]u8 = undefined;
        var g: [32]u8 = undefined;
        if (st.size >= 1000) {
            card.addTr(tr.info_lbl_size, .info_val_size_bytes, .{ .human = humanSize(&b, st.size), .bytes = grouped(&g, st.size) });
        } else {
            card.addPlural(tr.info_lbl_size, .info_val_bytes_only, st.size, .{ .n = st.size });
        }
        const secs: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
        if (localTime(secs)) |tm| {
            var dbuf: [48]u8 = undefined;
            const dt = dateTime(&dbuf, @intCast(tm.year + 1900), @intCast(tm.mon + 1), @intCast(tm.mday), @intCast(tm.hour), @intCast(tm.min));
            card.addText(tr.info_lbl_modified, dt);
        }
    } else |_| {}
    const dir = std.fs.path.dirname(clean) orelse ".";
    const home = homeDir();
    if (home.len > 1 and std.mem.startsWith(u8, dir, home) and (dir.len == home.len or dir[home.len] == '/')) {
        card.add(tr.info_lbl_folder, "~{s}", .{dir[home.len..]});
    } else {
        card.add(tr.info_lbl_folder, "{s}", .{dir});
    }
    if (state.current_file_index) |i| if (state.file_list.items.len > 1)
        card.addTr(tr.info_lbl_position, .info_val_pos_in_folder, .{ .pos = i + 1, .total = state.file_list.items.len });
}

fn homeDir() []const u8 {
    const v = std.c.getenv(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return "";
    return std.mem.span(v);
}

fn addDuration(card: *Card, secs_f: f64) void {
    const tr = i18n.tr();
    const s: u64 = @intFromFloat(@round(secs_f));
    if (s >= 3600) {
        card.add(tr.info_lbl_duration, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s % 3600) / 60, s % 60 });
    } else {
        card.add(tr.info_lbl_duration, "{d}:{d:0>2}", .{ s / 60, s % 60 });
    }
}

fn addLines(card: *Card, text: []const u8) void {
    var n: usize = std.mem.count(u8, text, "\n");
    if (text.len > 0 and text[text.len - 1] != '\n') n += 1;
    var b: [32]u8 = undefined;
    card.add(i18n.tr().info_lbl_rows, "{s}", .{grouped(&b, n)});
}

fn isOffice(ext: []const u8) bool {
    inline for (.{ "docx", "doc", "odt", "pptx", "odp", "rtf", "epub" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// I primi campi di `struct tm`, uguali su glibc, macOS e MSVCRT; il resto
/// (tm_gmtoff, tm_zone…) cade nel margine.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    _rest: [64]u8 = undefined,
};
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern "c" fn _localtime64_s(out: *Tm, t: *const i64) c_int;

/// Ora locale di un istante Unix (secondi).
fn localTime(secs: i64) ?Tm {
    var tm: Tm = undefined;
    if (comptime builtin.os.tag == .windows) {
        if (_localtime64_s(&tm, &secs) != 0) return null;
    } else {
        if (localtime_r(&secs, &tm) == null) return null;
    }
    return tm;
}

/// Disegna la scheda al centro del frame `W`×`H`. Con `shared.mutex` acquisito.
pub fn draw(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, card: *const Card, th: *const ui_theme.Theme) void {
    if (W < 200 or H < 120) return;
    const adv = raster.advance;
    if (adv <= 0) return;
    const line_h = raster.ascent - raster.descent + 4;
    const pad: i32 = 18;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);

    // Larghezza sul contenuto, entro i limiti delle colonne e della finestra.
    var cols: usize = std.unicode.utf8CountCodepoints(card.title.slice()) catch 0;
    for (card.rows[0..card.n]) |*r| {
        const v = std.unicode.utf8CountCodepoints(r.value.slice()) catch 0;
        cols = @max(cols, label_cols + @min(v, value_cols));
    }
    cols = @max(cols, 24);
    const max_cols: usize = @intCast(@max(@divTrunc(wi - 32 - 2 * pad, adv), 10));
    cols = @min(cols, @min(max_cols, label_cols + value_cols));
    const rows: i32 = @intCast(card.n + 3); // titolo, riga vuota, righe, suggerimento
    const pw: i32 = @as(i32, @intCast(cols)) * adv + 2 * pad;
    const ph = @min(hi - 32, rows * line_h + 2 * pad - 4);
    const px = @divTrunc(wi - pw, 2);
    const py = @divTrunc(hi - ph, 2);

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    canvas.fillRoundedRect(@floatFromInt(px - 1), @floatFromInt(py - 1), @floatFromInt(pw + 2), @floatFromInt(ph + 2), 15.0, th.panel_border);
    canvas.fillRoundedRect(@floatFromInt(px), @floatFromInt(py), @floatFromInt(pw), @floatFromInt(ph), 14.0, th.panel_bg);

    const x = px + pad;
    const inner_w = pw - 2 * pad;
    const y_end = py + ph - pad;
    var y = py + pad;
    var tb: [256]u8 = undefined;
    _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, ellipsize(&tb, card.title.slice(), cols), th.fg, inner_w);
    y += line_h + @divTrunc(line_h, 2);
    const vcols = cols -| label_cols;
    for (card.rows[0..card.n]) |*r| {
        if (y + line_h > y_end) break;
        _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, r.label, th.accent_rgb, (label_cols - 1) * adv);
        var vb: [256]u8 = undefined;
        _ = overlay_ui.drawMonoText(buf, W, H, raster, x + label_cols * adv, y + raster.ascent, ellipsize(&vb, r.value.slice(), vcols), th.value_fg, inner_w - label_cols * adv);
        y += line_h;
    }
    if (y + line_h <= y_end + 4) {
        _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + @divTrunc(line_h, 2) + raster.ascent, i18n.tr().info_hint_close, th.faint, inner_w);
    }
}
