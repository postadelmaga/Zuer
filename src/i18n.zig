//! Internazionalizzazione di Zuer (lato host: GUI, TUI, Android): lingua decisa
//! UNA sola volta all'avvio prima di creare thread o finestra, tabelle di testi
//! controllate in compilazione e helper di formattazione.
//!
//! Le definizioni prive di dipendenze (`Lang`, `Plural`, `pickPlural`, `fmt*`)
//! vivono in `i18n_core.zig`, posseduto dal modulo `decoder` così i plugin
//! dinamici e i decoder linkati su Android lo raggiungono senza importare `zicro`
//! né le tabelle della GUI.
//!
//! Priorità della scelta della lingua:
//!   1. `ZUER_LANG` se impostata e valida (`it`, `en`, o tag completo come `it-IT`);
//!   2. lingue preferite dal sistema via `zicro.locale`;
//!   3. inglese (predefinito).

const std = @import("std");
const zicro = @import("zicro");
pub const core = @import("i18n_core");

pub const Lang = core.Lang;
pub const default_lang = core.default_lang;
pub const supported_tags = core.supported_tags;
pub const Plural = core.Plural;
pub const pickPlural = core.pickPlural;
pub const fmtBuf = core.fmtBuf;
pub const fmtAlloc = core.fmtAlloc;
pub const fmtBufPlural = core.fmtBufPlural;
pub const fmtAllocPlural = core.fmtAllocPlural;

/// Tutti i testi dell'interfaccia. Nessun campo ha un valore predefinito:
/// omettere un testo in `i18n_it.zig` o `i18n_en.zig` è un errore di compilazione.
pub const Strings = struct {
    // Menu del tasto destro (`context_menu.zig`)
    menu_copy: []const u8,
    menu_copy_all: []const u8,
    menu_copy_link: []const u8,
    menu_copy_page: []const u8,
    menu_copy_image: []const u8,
    menu_copy_path: []const u8,
    menu_select_all: []const u8,
    menu_find: []const u8,
    menu_minimize: []const u8,
    menu_maximize: []const u8,
    menu_restore: []const u8,
    menu_fullscreen: []const u8,
    menu_exit_fullscreen: []const u8,
    menu_close: []const u8,

    // Guida dei tasti (`help_popup.zig`): titoli sezione
    help_sec_everywhere: []const u8,
    help_sec_media: []const u8,
    help_sec_docs: []const u8,
    help_sec_youtube: []const u8,
    help_sec_explorer: []const u8,

    // Guida dei tasti: nomi dei tasti dipendenti dalla lingua
    help_key_home_end: []const u8,
    help_key_zoom: []const u8,
    help_key_click_name: []const u8,
    help_key_right_click: []const u8,
    help_key_space: []const u8,
    help_key_page_up_down: []const u8,
    help_key_click_pdf_page: []const u8,
    help_key_enter_shift_enter: []const u8,
    help_key_enter_esc: []const u8,
    help_key_arrows_pg: []const u8,
    help_key_enter: []const u8,
    /// Parte dopo il modificatore (`Ctrl+` / `⌘`) nella voce coda YouTube.
    help_key_enter_right: []const u8,
    help_key_arrows_enter: []const u8,

    // Guida dei tasti: descrizioni
    help_desc_prev_next_file: []const u8,
    help_desc_file_or_pdf_page: []const u8,
    help_desc_start_end: []const u8,
    help_desc_zoom: []const u8,
    help_desc_fit_actual: []const u8,
    help_desc_rotate_fullscreen: []const u8,
    help_desc_theme: []const u8,
    help_desc_info_help: []const u8,
    help_desc_explorer_youtube: []const u8,
    help_desc_copy_print: []const u8,
    help_desc_reveal: []const u8,
    help_desc_menu_drag: []const u8,
    help_desc_close: []const u8,
    help_desc_play_pause: []const u8,
    help_desc_seek: []const u8,
    help_desc_pitch_step: []const u8,
    help_desc_pitch_reset: []const u8,
    help_desc_audio_video: []const u8,
    help_desc_yt_sub_queue_web: []const u8,
    help_desc_scroll_page: []const u8,
    help_desc_jump_pdf_page: []const u8,
    help_desc_find: []const u8,
    help_desc_next_prev_match: []const u8,
    help_desc_select_all: []const u8,
    help_desc_md_back: []const u8,
    help_desc_alpha_voxel: []const u8,
    help_desc_archive_open_list: []const u8,
    help_desc_yt_pick: []const u8,
    help_desc_yt_search_open: []const u8,
    help_desc_yt_queue_toggle: []const u8,
    help_desc_open_browser: []const u8,
    help_desc_explorer_pick: []const u8,
    help_desc_explorer_filter: []const u8,
    help_desc_parent_dir: []const u8,

    // Piè di pagina guida (toggle aggiornamenti)
    help_updates_off: []const u8,
    help_updates_yes: []const u8,
    help_updates_no: []const u8,

    // Scheda informazioni (`info_popup.zig`): etichette (max 12 caratteri)
    info_lbl_type: []const u8,
    info_lbl_resolution: []const u8,
    info_lbl_address: []const u8,
    info_lbl_page: []const u8,
    info_lbl_vertices: []const u8,
    info_lbl_faces: []const u8,
    info_lbl_bounds: []const u8,
    info_lbl_entries: []const u8,
    info_lbl_rows: []const u8,
    info_lbl_columns: []const u8,
    info_lbl_sheets: []const u8,
    info_lbl_incomplete: []const u8,
    info_lbl_archive: []const u8,
    info_lbl_size: []const u8,
    info_lbl_modified: []const u8,
    info_lbl_folder: []const u8,
    info_lbl_position: []const u8,
    info_lbl_duration: []const u8,

    // Scheda informazioni: valori e formati
    info_val_midi: []const u8,
    info_val_video_stream: []const u8,
    info_val_audio_stream: []const u8,
    info_val_video_ext: []const u8,
    info_val_audio_ext: []const u8,
    info_val_unreadable_ext: []const u8,
    info_val_unreadable: []const u8,
    info_val_pdf: []const u8,
    info_val_page_of: []const u8,
    info_val_image_ext: []const u8,
    info_val_mesh_ext: []const u8,
    info_val_archive_ext: []const u8,
    info_val_table_ext: []const u8,
    info_val_spreadsheet_ext: []const u8,
    info_val_sheets_open: []const u8,
    info_val_doc_ext: []const u8,
    info_val_markdown: []const u8,
    info_val_text_ext: []const u8,
    info_val_text: []const u8,
    info_val_size_bytes: []const u8,
    info_val_bytes_only: Plural,
    info_val_pos_in_folder: []const u8,
    info_hint_close: []const u8,

    // Micro-HUD e controlli player (`hud.zig`, `video_ui.zig`)
    hud_pitch_orig: []const u8,
    hud_pitch_pos: []const u8,
    hud_pitch_neg: []const u8,
    /// Prefisso della pillola di salto pagina PDF prima delle cifre digitate.
    hud_page_prefix: []const u8,
    video_pitch_semitones: Plural,

    // Stampa (`print.zig`)
    print_what_pdf: []const u8,
    print_what_image: []const u8,
    print_what_text: []const u8,
    print_what_markdown: []const u8,
    print_summary_pages: Plural,
    print_title: []const u8,
    print_unavailable_title: []const u8,
    print_unavailable_detail: []const u8,
    print_choose_printer: []const u8,
    print_preparing: []const u8,
    print_failed_title: []const u8,
    print_spawn_failed: []const u8,
    print_sent_title: []const u8,
    print_layout_failed: []const u8,
    print_cache_unavailable: []const u8,
    print_pdf_write_failed: []const u8,
    /// Pulsante di conferma nel dialogo di stampa del portale Linux.
    print_portal_accept: []const u8,
    print_portal_no_reply: []const u8,
    print_pdf_unreadable: []const u8,
    print_pdf_locked: []const u8,
    print_portal_failed: []const u8,
    print_to_chosen: []const u8,
    print_mac_failed: []const u8,
    print_to_default: []const u8,
    print_opened_viewer: []const u8,
    print_no_pdf_app: []const u8,
    print_lp_not_started: []const u8,
    print_lp_missing: []const u8,
    print_lp_error: []const u8,
    print_to_printer_job: []const u8,
    print_hint_enter: []const u8,
    print_hint_esc: []const u8,

    // Barra di ricerca (`search_bar.zig`)
    search_placeholder: []const u8,
    search_no_results: []const u8,
    /// Stato barra di ricerca quando il backend PDF non supporta la ricerca testo.
    search_unsupported: []const u8,
    /// Versione breve di `search_unsupported` su finestra stretta.
    search_unsupported_short: []const u8,

    // Comuni tra schermata iniziale, esploratore e messaggi
    kind_folder: []const u8,
    badge_incomplete: []const u8,
    err_file_not_found: []const u8,
    err_ambiguous_unicode: []const u8,
    err_file_unreadable: []const u8,

    // Schermata iniziale (`home.zig`)
    home_act_explore: []const u8,
    home_act_youtube: []const u8,
    home_act_help: []const u8,
    home_subtitle: []const u8,
    home_recent_title: []const u8,
    home_recent_hint: []const u8,
    home_empty_title: []const u8,
    home_empty_desc: []const u8,
    home_update_avail: []const u8,
    home_update_avail_short: []const u8,
    home_err_dir_gone: []const u8,
    home_err_dir_denied: []const u8,
    home_err_file_gone: []const u8,

    // Esploratore file (`file_explorer.zig`)
    fx_sort_name: []const u8,
    fx_sort_date: []const u8,
    fx_sort_size: []const u8,
    fx_loading: []const u8,
    fx_items_count: Plural,
    fx_filter_placeholder: []const u8,
    fx_err_dir_denied: []const u8,
    fx_err_oom: []const u8,
    fx_err_truncated: []const u8,
    fx_err_no_files: []const u8,

    // Ricerca YouTube (`yt_search.zig`, `yt_backend.zig`)
    yt_search_placeholder: []const u8,
    yt_queue_chip: []const u8,
    yt_opening_stream: []const u8,
    yt_queue_empty: []const u8,
    yt_empty_prompt: []const u8,
    yt_empty_press_enter: []const u8,
    yt_hint_queue: []const u8,
    yt_hint_open_page: []const u8,
    yt_hint_close: []const u8,
    yt_queued_badge: []const u8,
    yt_queued_badge_short: []const u8,
    yt_err_missing_mac: []const u8,
    yt_err_missing_win: []const u8,
    yt_err_missing_linux: []const u8,
    yt_err_search_start: []const u8,
    yt_err_search_timeout: []const u8,
    yt_err_not_runnable: []const u8,
    yt_err_search_failed: []const u8,
    yt_err_open_start: []const u8,
    yt_err_stream_dropped: []const u8,
    yt_err_resolve_timeout: []const u8,
    yt_err_resolve_canceled: []const u8,
    yt_err_not_playable: []const u8,
    yt_err_no_url: []const u8,

    // Avvisi della finestra (`input.zig`, `anim_ctrl.zig`, `render_worker.zig`)
    msg_copied: []const u8,
    msg_waiting_full_image: []const u8,
    msg_image_too_large_copy: []const u8,
    msg_copying_full_res: []const u8,
    msg_copy_no_memory: []const u8,
    msg_wl_copy_missing: []const u8,
    msg_xclip_missing: []const u8,
    msg_copy_image_failed: []const u8,
    msg_png_failed: []const u8,
    msg_full_res_failed: []const u8,
    msg_open_folder_failed: []const u8,
    msg_paused: []const u8,
    msg_playing: []const u8,

    // Link nei documenti (`input.zig`, `render_worker.zig`, `md_link.zig`)
    link_section_missing: []const u8,
    link_local_in_archive: []const u8,
    link_unresolved: []const u8,
    link_folder_denied: []const u8,
    link_empty: []const u8,
    link_bad_address: []const u8,
    link_network_path: []const u8,
    link_bad_scheme: []const u8,
    link_bad_web: []const u8,

    // Documento al posto del file, o aperto solo in parte (`nav.zig`, `md_parse.zig`, `table_render.zig`)
    doc_load_error: []const u8,
    doc_show_error: []const u8,
    doc_3d_no_gpu: []const u8,
    doc_unknown_reason: []const u8,
    doc_3d_no_faces: []const u8,
    doc_3d_no_vertices: []const u8,
    doc_log_cut: []const u8,
    doc_md_nesting: []const u8,
    doc_md_columns: []const u8,
    doc_empty_table: []const u8,

    // Scheda aggiornamento (`update_popup.zig`)
    upd_pill: []const u8,
    upd_title: []const u8,
    upd_title_waiting: []const u8,
    upd_title_failed: []const u8,
    upd_title_available: []const u8,
    upd_current_version: []const u8,
    upd_new_version: []const u8,
    upd_btn_update: []const u8,
    upd_btn_page: []const u8,
    upd_btn_notes: []const u8,
    upd_btn_skip: []const u8,
    upd_btn_cancel: []const u8,
    upd_btn_retry: []const u8,
    upd_downloading: []const u8,
    upd_downloading_short: []const u8,
    upd_verifying: []const u8,
    upd_installing: []const u8,
    upd_restarting: []const u8,
    upd_close_others: []const u8,
    upd_failed_generic: []const u8,
    upd_start_failed: []const u8,
    upd_hint_close: []const u8,
    upd_hint_wait: []const u8,
};

pub const Field = std.meta.FieldEnum(Strings);

/// Restituisce la tabella costante per la lingua `l` nota in compilazione.
pub fn table(comptime l: Lang) Strings {
    return switch (l) {
        .it => @import("i18n_it.zig").strings,
        .en => @import("i18n_en.zig").strings,
    };
}

// Verifica a comptime che entrambe le tabelle siano analizzate e complete.
comptime {
    for (@typeInfo(Lang).@"enum".field_values) |val| {
        const l: Lang = @fromBackingInt(@intCast(val));
        _ = table(l);
    }
}

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

var initialized: bool = false;

/// Interpreta il valore di `ZUER_LANG` (`it`, `en`, o un tag come `it-IT`).
/// Ritorna `null` se vuoto o non corrisponde a una lingua supportata.
pub fn parseEnv(raw: []const u8) ?Lang {
    var buf: [64]u8 = undefined;
    const tag = zicro.locale.parseTag(raw, &buf) orelse return null;
    const idx = zicro.locale.choose(&.{tag}, &supported_tags) orelse return null;
    return @fromBackingInt(@intCast(idx));
}

/// Risolve la lingua secondo la priorità: `env_lang` valida → `sys_tags` → inglese.
pub fn resolve(env_lang: ?[]const u8, sys_tags: []const []const u8) Lang {
    if (env_lang) |raw| {
        if (parseEnv(raw)) |l| return l;
    }
    if (zicro.locale.choose(sys_tags, &supported_tags)) |idx| {
        return @fromBackingInt(@intCast(idx));
    }
    return default_lang;
}

/// Decide la lingua UNA volta sola all'avvio, prima di creare thread e finestra.
/// Chiamate successive sono no-op.
pub fn init() void {
    if (initialized) return;
    initialized = true;
    const env_val: ?[]const u8 = if (getenv("ZUER_LANG")) |p| std.mem.span(p) else null;
    var tag_slots: [16][]const u8 = undefined;
    var buf: [256]u8 = undefined;
    const sys = zicro.locale.preferred(&tag_slots, &buf);
    core.active = resolve(env_val, sys);
}

/// Lingua attiva (immutabile dopo `init`).
pub fn lang() Lang {
    return core.active;
}

/// Tabella testi della lingua attiva (per stringhe senza segnaposto).
pub fn tr() *const Strings {
    return trLang(core.active);
}

pub fn trLang(l: Lang) *const Strings {
    return switch (l) {
        inline else => |cl| &comptime table(cl),
    };
}

pub fn bufPrint(buf: []u8, comptime field: Field, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBuf(table, core.active, buf, field, args);
}

pub fn bufPrintLang(l: Lang, buf: []u8, comptime field: Field, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBuf(table, l, buf, field, args);
}

pub fn allocPrint(allocator: std.mem.Allocator, comptime field: Field, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAlloc(table, core.active, allocator, field, args);
}

pub fn allocPrintLang(l: Lang, allocator: std.mem.Allocator, comptime field: Field, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAlloc(table, l, allocator, field, args);
}

pub fn bufPrintPlural(buf: []u8, comptime field: Field, n: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBufPlural(table, core.active, buf, field, n, args);
}

pub fn bufPrintPluralLang(l: Lang, buf: []u8, comptime field: Field, n: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBufPlural(table, l, buf, field, n, args);
}

pub fn allocPrintPlural(allocator: std.mem.Allocator, comptime field: Field, n: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAllocPlural(table, core.active, allocator, field, n, args);
}

pub fn allocPrintPluralLang(l: Lang, allocator: std.mem.Allocator, comptime field: Field, n: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAllocPlural(table, l, allocator, field, n, args);
}

// ── Test unitari ────────────────────────────────────────────────────────────

test {
    _ = core;
}

test "parseEnv e resolve: ZUER_LANG, poi sistema, poi inglese" {
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it"));
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it-CH"));
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it_IT.UTF-8"));
    try std.testing.expectEqual(@as(?Lang, .en), parseEnv("en"));
    try std.testing.expectEqual(@as(?Lang, .en), parseEnv("EN_US"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv("fr"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv("C"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv(""));

    // ZUER_LANG valida vince sul sistema.
    try std.testing.expectEqual(Lang.en, resolve("en", &.{"it-IT"}));
    try std.testing.expectEqual(Lang.it, resolve("it", &.{"en-US"}));
    // ZUER_LANG non valida lascia decidere al sistema.
    try std.testing.expectEqual(Lang.it, resolve("fr", &.{ "de-DE", "it-CH" }));
    try std.testing.expectEqual(Lang.en, resolve("", &.{"en-GB"}));
    // Nessuna lingua supportata dal sistema → inglese.
    try std.testing.expectEqual(Lang.en, resolve(null, &.{ "de-DE", "fr-FR" }));
    try std.testing.expectEqual(Lang.en, resolve(null, &.{}));
}
