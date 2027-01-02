//! Guida dei tasti: popup aperto e chiuso da `h`, chiuso anche da Esc
//! (`Shared.help`). L'elenco è scritto a mano: va aggiornato insieme a `input.zig`,
//! `yt_search.zig` e `file_explorer.zig` quando cambia un tasto (e con lui la tabella
//! del README). Non elenca le convenzioni di sistema che valgono comunque: F11,
//! Ctrl+W e Ctrl+Q (⌘ su macOS), il doppio click (come `0`), i tasti di modifica
//! nel campo di ricerca.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const zicro = @import("zicro");
const paint = zicro.paint;
const glyph = @import("glyph.zig");
const ui_theme = @import("ui_theme.zig");
const overlay_ui = @import("overlay_ui.zig");
const update_popup = @import("update_popup.zig");
const i18n = @import("i18n.zig");

const Entry = struct { k: []const u8, d: []const u8 };
const Section = struct { title: []const u8, entries: []const Entry };

/// Il modificatore delle scorciatoie come lo chiama il sistema: Cmd su macOS.
const mod = if (builtin.os.tag == .macos) "⌘" else "Ctrl+";

/// Costruisce a comptime le sezioni della guida nella lingua `l`.
pub fn sectionsFor(comptime l: i18n.Lang) [5]Section {
    const s = i18n.table(l);
    return .{
        .{ .title = s.help_sec_everywhere, .entries = &.{
            .{ .k = "↑ ↓", .d = s.help_desc_prev_next_file },
            .{ .k = "← →", .d = s.help_desc_file_or_pdf_page },
            .{ .k = s.help_key_home_end, .d = s.help_desc_start_end },
            .{ .k = s.help_key_zoom, .d = s.help_desc_zoom },
            .{ .k = "0", .d = s.help_desc_fit_actual },
            .{ .k = "r   f", .d = s.help_desc_rotate_fullscreen },
            .{ .k = "t", .d = s.help_desc_theme },
            .{ .k = "i   h", .d = s.help_desc_info_help },
            .{ .k = "e   y", .d = s.help_desc_explorer_youtube },
            .{ .k = mod ++ "C  " ++ mod ++ "P", .d = s.help_desc_copy_print },
            .{ .k = s.help_key_click_name, .d = s.help_desc_reveal },
            .{ .k = s.help_key_right_click, .d = s.help_desc_menu_drag },
            .{ .k = "Esc", .d = s.help_desc_close },
        } },
        .{ .title = s.help_sec_media, .entries = &.{
            .{ .k = s.help_key_space, .d = s.help_desc_play_pause },
            .{ .k = "← →", .d = s.help_desc_seek },
            .{ .k = "+ -", .d = s.help_desc_pitch_step },
            .{ .k = "0", .d = s.help_desc_pitch_reset },
            .{ .k = "v", .d = s.help_desc_audio_video },
            .{ .k = "c  n  o", .d = s.help_desc_yt_sub_queue_web },
        } },
        .{ .title = s.help_sec_docs, .entries = &.{
            .{ .k = s.help_key_page_up_down, .d = s.help_desc_scroll_page },
            .{ .k = s.help_key_click_pdf_page, .d = s.help_desc_jump_pdf_page },
            .{ .k = mod ++ "F", .d = s.help_desc_find },
            .{ .k = s.help_key_enter_shift_enter, .d = s.help_desc_next_prev_match },
            .{ .k = mod ++ "A", .d = s.help_desc_select_all },
            .{ .k = "Backspace", .d = s.help_desc_md_back },
            .{ .k = "v", .d = s.help_desc_alpha_voxel },
            .{ .k = s.help_key_enter_esc, .d = s.help_desc_archive_open_list },
        } },
        .{ .title = s.help_sec_youtube, .entries = &.{
            .{ .k = s.help_key_arrows_pg, .d = s.help_desc_yt_pick },
            .{ .k = s.help_key_enter, .d = s.help_desc_yt_search_open },
            .{ .k = mod ++ s.help_key_enter_right, .d = s.help_desc_yt_queue_toggle },
            .{ .k = mod ++ "O", .d = s.help_desc_open_browser },
        } },
        .{ .title = s.help_sec_explorer, .entries = &.{
            .{ .k = s.help_key_arrows_enter, .d = s.help_desc_explorer_pick },
            .{ .k = mod ++ "F  /", .d = s.help_desc_explorer_filter },
            .{ .k = "Backspace", .d = s.help_desc_parent_dir },
        } },
    };
}

fn activeSections() []const Section {
    return switch (i18n.lang()) {
        inline else => |l| &comptime sectionsFor(l),
    };
}

const key_cols = 21; // larghezza della colonna tasti, in caratteri
const desc_cols = 31;

/// Righe di una sezione: titolo, voci e una riga vuota dopo.
fn sectionRows(s: Section) usize {
    return s.entries.len + 2;
}

/// Disegna il popup al centro del frame `W`×`H` (due colonne se c'è posto),
/// con versione di Zuer e interruttore cliccabile del controllo aggiornamenti (#90).
/// Con `shared.mutex` acquisito o comunque fuori da altre scritture del buffer.
pub fn draw(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, th: *const ui_theme.Theme, upd: *const update_popup.Ui) void {
    update_popup.help_toggle_rect.clear();
    if (W < 200 or H < 160) return;
    const adv = raster.advance;
    const line_h = raster.ascent - raster.descent + 4;
    const pad: i32 = 18;
    const col_w = (key_cols + desc_cols) * adv;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);

    const sections = activeSections();
    var total: usize = 0;
    for (sections) |s| total += sectionRows(s);
    const two = 2 * col_w + 3 * pad <= wi - 32;
    // Divisione in due colonne a sezione intera, la prima la più lunga.
    var split: usize = sections.len;
    var rows_a: usize = total;
    if (two) {
        var acc: usize = 0;
        for (sections, 0..) |s, i| {
            if (acc >= (total + 1) / 2) {
                split = i;
                break;
            }
            acc += sectionRows(s);
        }
        rows_a = acc;
    }
    const rows: i32 = @intCast(if (two) @max(rows_a, total - rows_a) else total);
    const footer_h: i32 = line_h + 12;
    const pw = @min(wi - 32, if (two) 2 * col_w + 3 * pad else col_w + 2 * pad);
    const ph = @min(hi - 32, rows * line_h + 2 * pad - line_h + footer_h);
    const px = @divTrunc(wi - pw, 2);
    const py = @divTrunc(hi - ph, 2);

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    canvas.fillRoundedRect(@floatFromInt(px - 1), @floatFromInt(py - 1), @floatFromInt(pw + 2), @floatFromInt(ph + 2), 15.0, th.panel_border);
    canvas.fillRoundedRect(@floatFromInt(px), @floatFromInt(py), @floatFromInt(pw), @floatFromInt(ph), 14.0, th.panel_bg);

    const y_end = py + ph - pad - footer_h + line_h;
    var col: i32 = 0;
    var y = py + pad;
    for (sections, 0..) |s, si| {
        if (two and si == split) {
            col = 1;
            y = py + pad;
        }
        const x = px + pad + col * (col_w + pad);
        const max_w = px + pw - pad - x;
        if (y + line_h <= y_end) _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, s.title, th.accent_rgb, max_w);
        y += line_h;
        for (s.entries) |e| {
            if (y + line_h > y_end) break;
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x, y + raster.ascent, e.k, th.fg, @min(max_w, (key_cols - 1) * adv));
            _ = overlay_ui.drawMonoText(buf, W, H, raster, x + key_cols * adv, y + raster.ascent, e.d, th.dim, max_w - key_cols * adv);
            y += line_h;
        }
        y += line_h;
    }

    // Piè di pagina: versione di Zuer e toggle cliccabile controllo aggiornamenti (#90).
    const foot_y = py + ph - pad - line_h;
    const inner_w = pw - 2 * pad;
    canvas.fillRoundedRect(@floatFromInt(px + pad), @floatFromInt(foot_y - 7), @floatFromInt(inner_w), 1.0, 0, th.divider);
    var vbuf: [64]u8 = undefined;
    const vtxt = std.fmt.bufPrint(&vbuf, "Zuer {s}", .{build_options.version}) catch "Zuer";
    _ = overlay_ui.drawMonoText(buf, W, H, raster, px + pad, foot_y + raster.ascent, vtxt, th.dim, inner_w);

    const tr = i18n.tr();
    const toggle_txt: []const u8 = if (upd.env_disabled)
        tr.help_updates_off
    else if (upd.auto_enabled)
        tr.help_updates_yes
    else
        tr.help_updates_no;
    const t_cols: i32 = @intCast(std.unicode.utf8CountCodepoints(toggle_txt) catch toggle_txt.len);
    const tw: i32 = t_cols * adv + 14;
    const th_box: i32 = line_h + 2;
    const tx: i32 = px + pw - pad - tw;
    const ty: i32 = foot_y - 2;
    if (tx > px + pad + @as(i32, @intCast(vtxt.len + 2)) * adv) {
        if (!upd.env_disabled) {
            update_popup.help_toggle_rect.store(tx, ty, tw, th_box);
            const bg = if (upd.help_toggle_hover) th.surface_hi else th.surface;
            const brd = if (upd.help_toggle_hover) th.accent else th.divider;
            canvas.fillRoundedRect(@floatFromInt(tx), @floatFromInt(ty), @floatFromInt(tw), @floatFromInt(th_box), 6.0, bg);
            canvas.strokeRoundedRect(@floatFromInt(tx), @floatFromInt(ty), @floatFromInt(tw), @floatFromInt(th_box), 6.0, 1.0, brd);
        }
        const fg = if (upd.env_disabled) th.faint else if (upd.help_toggle_hover) th.accent_rgb else th.fg;
        _ = overlay_ui.drawMonoText(buf, W, H, raster, tx + 7, foot_y + raster.ascent, toggle_txt, fg, tw - 10);
    }
}

// Ogni voce sta nelle sue colonne in TUTTE le lingue (controllato in compilazione).
comptime {
    @setEvalBranchQuota(200_000);
    const info = @typeInfo(i18n.Lang).@"enum";
    for (info.field_names, info.field_values) |name, val| {
        const l: i18n.Lang = @fromBackingInt(@intCast(val));
        for (sectionsFor(l)) |s| for (s.entries) |e| {
            if ((std.unicode.utf8CountCodepoints(e.k) catch unreachable) >= key_cols)
                @compileError("tasto troppo lungo (" ++ name ++ "): " ++ e.k);
            if ((std.unicode.utf8CountCodepoints(e.d) catch unreachable) > desc_cols)
                @compileError("descrizione troppo lunga (" ++ name ++ "): " ++ e.d);
        };
    }
}
