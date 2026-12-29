//! Palette unica della GUI desktop, costruita dai token di `zicro.theme` (#86).
//!
//! Tutti i moduli dell'interfaccia (overlay, popup, barra di ricerca, testo,
//! codice, Markdown, tabelle, linguette, selezioni, occorrenze) leggono i colori
//! da `Theme`. Restano intenzionalmente fuori solo due categorie:
//! - i colori di stampa su carta (`md_paper_theme` e `printColor` in `text_render.zig`);
//! - ciò che si disegna sopra un video o una foto (`video_ui.zig`, durata sulle
//!   miniature in `overlay_ui.zig`, etichette sopra media), che resta chiaro su
//!   velo scuro in entrambi i temi.

const std = @import("std");
const zicro = @import("zicro");
const paint = zicro.paint;
const glyph = @import("glyph.zig");
const md_layout = @import("md_layout.zig");
const Rgb = glyph.Rgb;

pub const Mode = enum(u8) {
    dark = 0,

    pub fn fromU8(v: u8) Mode {
        return switch (v) {
            0 => .dark,
            else => .dark,
        };
    }
};

pub const Theme = struct {
    mode: Mode,
    /// Accenti di categoria da `zicro.theme` (usati dai distintivi di `file_kind`).
    accent_palette: zicro.theme.Accent,

    // ── Superfici e pannelli (overlay_ui, home, file_explorer, yt_search, popup) ──
    backdrop: paint.Color,
    panel_bg: paint.Color,
    panel_border: paint.Color,
    surface: paint.Color,
    surface_hi: paint.Color,
    divider: paint.Color,
    accent: paint.Color,
    accent_rgb: [3]u8,
    on_accent: [3]u8,
    input_sel: paint.Color,
    spinner: paint.Color,

    // ── Testo nei pannelli e negli overlay ──
    fg: [3]u8,
    value_fg: [3]u8,
    dim: [3]u8,
    faint: [3]u8,
    warn: [3]u8,
    warn_bg: paint.Color,
    warn_border: paint.Color,
    err: [3]u8,
    link: [3]u8,

    // ── Icona cartella nell'esploratore e nella schermata iniziale ──
    folder_tab: paint.Color,
    folder_body: paint.Color,

    // ── Barre e pillole flottanti (ricerca, etichetta nome file, micro-HUD su testo) ──
    bar_bg: paint.Color,
    bar_bg_hi: paint.Color,
    bar_border: paint.Color,
    bar_border_hi: paint.Color,
    field_bg: paint.Color,
    pill_bg: paint.Color,
    pill_bg_hi: paint.Color,
    pill_border: paint.Color,
    pill_border_hi: paint.Color,

    // ── Vetro della finestra (`minimalFrame`) ──
    glass_tint: paint.Color,
    glass_sheen: f32,
    edge_ring_alpha: f32,

    // ── Testo, codice e gutter (`text_render`) ──
    /// Fondo di fusione per l'anti-aliasing dei glifi disegnati sul vetro
    /// (mai usato come key: la key resta sempre `#080810`).
    doc_aa_bg: Rgb,
    doc_fg: Rgb,
    doc_line_no: Rgb,
    doc_gutter_bg: Rgb,
    doc_gutter_border: Rgb,
    doc_keyword: Rgb,
    doc_string: Rgb,
    doc_comment: Rgb,
    doc_md_code: Rgb,
    doc_md_link: Rgb,

    // ── Markdown a schermo (`md_layout`) ──
    md: md_layout.Theme,

    // ── Tabelle e linguette workbook (`text_render`) ──
    table_bg: Rgb,
    table_zebra: Rgb,
    table_header_bg: Rgb,
    table_th: Rgb,
    table_gutter: Rgb,
    table_grid: Rgb,
    tab_bar_bg: Rgb,
    tab_active_bg: Rgb,
    tab_accent: Rgb,
    tab_text: Rgb,
    tab_text_active: Rgb,

    // ── Selezione, riga archivio e risultati di ricerca (`compose`, `text_render`) ──
    sel_color: [3]u8,
    sel_alpha: u8,
    row_hl_color: [3]u8,
    row_hl_alpha: u8,
    match_other_rgb: [3]u8,
    match_other_alpha: u8,
    match_active_rgb: [3]u8,
    match_active_alpha: u8,
    match_active_border: [3]u8,
    match_active_border_alpha: u8,
};

fn toU8(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

pub fn colorToRgb3(c: paint.Color) [3]u8 {
    return .{ toU8(c.r), toU8(c.g), toU8(c.b) };
}

pub fn colorToRgb(c: paint.Color) Rgb {
    return .{ .r = toU8(c.r), .g = toU8(c.g), .b = toU8(c.b) };
}

fn mixColor(a: paint.Color, b: paint.Color, t: f32) paint.Color {
    const it = 1.0 - t;
    return .{
        .r = a.r * it + b.r * t,
        .g = a.g * it + b.g * t,
        .b = a.b * it + b.b * t,
        .a = a.a * it + b.a * t,
    };
}

fn mixRgb(a: paint.Color, b: paint.Color, t: f32) Rgb {
    return colorToRgb(mixColor(a, b, t));
}

fn mixRgb3(a: paint.Color, b: paint.Color, t: f32) [3]u8 {
    return colorToRgb3(mixColor(a, b, t));
}

fn buildDark() Theme {
    const tk = zicro.theme.dark;
    const alpha = zicro.theme.alpha;

    // Accento morbido derivato da `tk.primary` e `tk.on_surface`, coerente col vetro scuro.
    const soft_link = mixColor(tk.primary, tk.on_surface, 0.36);
    const soft_kw = mixColor(tk.accent.indigo, tk.on_surface, 0.45);
    const soft_str = mixColor(tk.accent.green, tk.on_surface, 0.42);
    const soft_code = mixColor(tk.accent.green, tk.accent.yellow, 0.28);
    const soft_code_tuned = mixColor(soft_code, tk.on_surface, 0.25);
    const soft_warn = mixColor(tk.accent.orange, tk.on_surface, 0.28);
    const soft_err = mixColor(tk.accent.red, tk.on_surface, 0.18);

    const doc_fg = mixRgb(tk.on_surface, tk.surface, 0.12);
    const doc_heading = colorToRgb(tk.on_surface);
    const doc_muted = mixRgb(tk.on_surface_var, tk.surface, 0.12);
    const doc_line_no = mixRgb(tk.on_surface_var, tk.accent.indigo, 0.14);
    const doc_comment = mixRgb(tk.on_surface_var, tk.surface, 0.30);
    const doc_keyword = colorToRgb(soft_kw);
    const doc_string = colorToRgb(soft_str);
    const doc_md_code = colorToRgb(soft_code_tuned);
    const doc_md_link = colorToRgb(soft_link);

    // Superfici tabellari opache e distinte dalla key di trasparenza (#080810).
    const table_bg = colorToRgb(tk.surface);
    const table_zebra = colorToRgb(tk.surface_1);
    const table_header_bg = colorToRgb(tk.surface_2);
    const table_grid = colorToRgb(tk.outline);

    return .{
        .mode = .dark,
        .accent_palette = tk.accent,

        .backdrop = alpha(tk.surface, 0.985),
        .panel_bg = alpha(tk.surface_1, 0.97),
        .panel_border = alpha(tk.outline, 0.90),
        .surface = alpha(tk.surface_2, 0.86),
        .surface_hi = alpha(tk.surface_3, 0.94),
        .divider = alpha(tk.outline, 0.72),
        .accent = soft_link,
        .accent_rgb = colorToRgb3(soft_link),
        .on_accent = colorToRgb3(tk.surface),
        .input_sel = alpha(soft_link, 0.40),
        .spinner = alpha(tk.on_surface, 0.88),

        .fg = colorToRgb3(tk.on_surface),
        .value_fg = mixRgb3(tk.on_surface, tk.on_surface_var, 0.30),
        .dim = colorToRgb3(tk.on_surface_var),
        .faint = mixRgb3(tk.on_surface_var, tk.surface_2, 0.32),
        .warn = colorToRgb3(soft_warn),
        .warn_bg = alpha(mixColor(tk.surface_1, tk.accent.orange, 0.14), 0.85),
        .warn_border = alpha(soft_warn, 0.55),
        .err = colorToRgb3(soft_err),
        .link = colorToRgb3(soft_link),

        .folder_tab = mixColor(tk.accent.orange, tk.on_surface, 0.15),
        .folder_body = mixColor(tk.accent.yellow, tk.accent.orange, 0.55),

        .bar_bg = alpha(tk.surface_1, 0.94),
        .bar_bg_hi = alpha(tk.surface_2, 0.96),
        .bar_border = alpha(tk.outline, 0.85),
        .bar_border_hi = alpha(soft_link, 0.65),
        .field_bg = alpha(tk.surface_2, 0.88),
        .pill_bg = alpha(tk.surface_1, 0.78),
        .pill_bg_hi = alpha(tk.primary_container, 0.90),
        .pill_border = alpha(tk.outline, 0.70),
        .pill_border_hi = alpha(soft_link, 0.65),

        .glass_tint = .{ .r = 0.044, .g = 0.044, .b = 0.053, .a = 0.85 },
        .glass_sheen = 0.14,
        .edge_ring_alpha = 0.10,

        // Nel tema scuro il vetro è quasi nero: anti-alias contro la key scura.
        .doc_aa_bg = Rgb.fromHex("#080810"),
        .doc_fg = doc_fg,
        .doc_line_no = doc_line_no,
        .doc_gutter_bg = colorToRgb(mixColor(tk.surface, tk.surface_1, 0.55)),
        .doc_gutter_border = table_grid,
        .doc_keyword = doc_keyword,
        .doc_string = doc_string,
        .doc_comment = doc_comment,
        .doc_md_code = doc_md_code,
        .doc_md_link = doc_md_link,

        .md = .{
            .text = doc_fg,
            .heading = doc_heading,
            .muted = doc_muted,
            .link = doc_md_link,
            .inline_code = doc_md_code,
            .inline_code_bg = colorToRgb(tk.surface_2),
            .code = doc_fg,
            .code_bg = colorToRgb(tk.surface_1),
            .keyword = doc_keyword,
            .string = doc_string,
            .comment = doc_comment,
            .quote_bar = colorToRgb(mixColor(tk.outline, tk.on_surface_var, 0.25)),
            .quote_text = mixRgb(tk.on_surface, tk.on_surface_var, 0.75),
            .rule = table_grid,
            .table_border = table_grid,
            .table_head_bg = colorToRgb(tk.surface_2),
            .table_zebra = colorToRgb(tk.surface_1),
            .marker = doc_muted,
            .check = doc_md_link,
        },

        .table_bg = table_bg,
        .table_zebra = table_zebra,
        .table_header_bg = table_header_bg,
        .table_th = doc_heading,
        .table_gutter = doc_muted,
        .table_grid = table_grid,
        .tab_bar_bg = colorToRgb(tk.surface_1),
        .tab_active_bg = table_bg,
        .tab_accent = colorToRgb(tk.primary),
        .tab_text = doc_muted,
        .tab_text_active = doc_heading,

        .sel_color = colorToRgb3(mixColor(tk.primary, tk.primary_container, 0.35)),
        .sel_alpha = 96,
        .row_hl_color = colorToRgb3(mixColor(tk.primary, tk.primary_container, 0.35)),
        .row_hl_alpha = 80,
        .match_other_rgb = colorToRgb3(mixColor(tk.accent.yellow, tk.accent.orange, 0.35)),
        .match_other_alpha = 78,
        .match_active_rgb = colorToRgb3(mixColor(tk.accent.orange, tk.accent.red, 0.28)),
        .match_active_alpha = 145,
        .match_active_border = colorToRgb3(mixColor(tk.accent.yellow, tk.accent.orange, 0.55)),
        .match_active_border_alpha = 235,
    };
}

pub const dark: Theme = buildDark();

pub fn get(mode: Mode) *const Theme {
    return switch (mode) {
        .dark => &dark,
    };
}

test "dark: le superfici opache non coincidono mai con la key di trasparenza #080810" {
    const key = Rgb.fromHex("#080810");
    const opaque_bgs = [_]Rgb{
        dark.table_bg,
        dark.table_zebra,
        dark.table_header_bg,
        dark.doc_gutter_bg,
        dark.tab_bar_bg,
        dark.md.code_bg,
        dark.md.inline_code_bg,
    };
    for (opaque_bgs) |c| {
        try std.testing.expect(!(c.r == key.r and c.g == key.g and c.b == key.b));
    }
}
