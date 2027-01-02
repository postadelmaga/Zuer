//! Testi dell'interfaccia in inglese.
//! Ogni campo di `i18n.Strings` è obbligatorio (nessun default): se ne manca uno
//! la compilazione fallisce.

const Strings = @import("i18n.zig").Strings;

pub const strings: Strings = .{
    // Menu del tasto destro (`context_menu.zig`)
    .menu_copy = "Copy",
    .menu_copy_all = "Copy All",
    .menu_copy_link = "Copy Link",
    .menu_copy_page = "Copy Page",
    .menu_copy_image = "Copy Image",
    .menu_copy_path = "Copy Path",
    .menu_select_all = "Select All",
    .menu_find = "Find",
    .menu_minimize = "Minimize",
    .menu_maximize = "Maximize",
    .menu_restore = "Restore",
    .menu_fullscreen = "Full Screen",
    .menu_exit_fullscreen = "Exit Full Screen",
    .menu_close = "Close",

    // Guida dei tasti (`help_popup.zig`): titoli sezione
    .help_sec_everywhere = "Everywhere",
    .help_sec_media = "Video & Audio",
    .help_sec_docs = "Images, Text, PDF, 3D",
    .help_sec_youtube = "YouTube Search",
    .help_sec_explorer = "File Browser",

    // Guida dei tasti: nomi dei tasti dipendenti dalla lingua
    .help_key_home_end = "Home  End",
    .help_key_zoom = "+ -  wheel",
    .help_key_click_name = "click file name",
    .help_key_right_click = "right click",
    .help_key_space = "Space",
    .help_key_page_up_down = "PgUp  PgDn",
    .help_key_click_pdf_page = "click PDF page",
    .help_key_enter_shift_enter = "Enter  Shift+Enter",
    .help_key_enter_esc = "Enter  Esc",
    .help_key_arrows_pg = "arrows  PgUp PgDn",
    .help_key_enter = "Enter",
    .help_key_enter_right = "Enter  r-click",
    .help_key_arrows_enter = "arrows  Enter",

    // Guida dei tasti: descrizioni
    .help_desc_prev_next_file = "previous / next file",
    .help_desc_file_or_pdf_page = "file (PDF: page)",
    .help_desc_start_end = "start / end",
    .help_desc_zoom = "zoom",
    .help_desc_fit_actual = "fit / actual pixels",
    .help_desc_rotate_fullscreen = "rotate / full screen",
    .help_desc_theme = "light / dark theme",
    .help_desc_info_help = "info / this help",
    .help_desc_explorer_youtube = "file browser / YouTube search",
    .help_desc_copy_print = "copy text/PNG / print",
    .help_desc_reveal = "show in folder",
    .help_desc_menu_drag = "menu (drag: move)",
    .help_desc_close = "close",
    .help_desc_play_pause = "play / pause (animations too)",
    .help_desc_seek = "∓5 s (with Shift ∓30 s)",
    .help_desc_pitch_step = "pitch ± 1 semitone",
    .help_desc_pitch_reset = "original pitch",
    .help_desc_audio_video = "audio only / video",
    .help_desc_yt_sub_queue_web = "YouTube: captions, queue, web",
    .help_desc_scroll_page = "scroll / page",
    .help_desc_jump_pdf_page = "jump to a page",
    .help_desc_find = "find in document",
    .help_desc_next_prev_match = "next / previous match",
    .help_desc_select_all = "select all text",
    .help_desc_md_back = "Markdown: go back",
    .help_desc_alpha_voxel = "transparency / 3D voxels",
    .help_desc_archive_open_list = "archives: open entry / list",
    .help_desc_yt_pick = "choose video (↑: search box)",
    .help_desc_yt_search_open = "search / open",
    .help_desc_yt_queue_toggle = "add / remove from queue",
    .help_desc_open_browser = "open in browser",
    .help_desc_explorer_pick = "choose / open",
    .help_desc_explorer_filter = "filter by name",
    .help_desc_parent_dir = "parent folder",

    // Piè di pagina guida (toggle controllo aggiornamenti)
    .help_updates_off = "Update check: disabled",
    .help_updates_yes = "Update check: on",
    .help_updates_no = "Update check: off",
};
