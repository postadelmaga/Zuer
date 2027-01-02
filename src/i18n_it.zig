//! Testi dell'interfaccia in italiano.
//! Ogni campo di `i18n.Strings` è obbligatorio (nessun default): se ne manca uno
//! la compilazione fallisce.

const Strings = @import("i18n.zig").Strings;

pub const strings: Strings = .{
    // Menu del tasto destro (`context_menu.zig`)
    .menu_copy = "Copia",
    .menu_copy_all = "Copia tutto",
    .menu_copy_link = "Copia link",
    .menu_copy_page = "Copia pagina",
    .menu_copy_image = "Copia immagine",
    .menu_copy_path = "Copia percorso",
    .menu_select_all = "Seleziona tutto",
    .menu_find = "Cerca",
    .menu_minimize = "Riduci a icona",
    .menu_maximize = "Ingrandisci",
    .menu_restore = "Ripristina",
    .menu_fullscreen = "Schermo intero",
    .menu_exit_fullscreen = "Esci da schermo intero",
    .menu_close = "Chiudi",

    // Guida dei tasti (`help_popup.zig`): titoli sezione
    .help_sec_everywhere = "Ovunque",
    .help_sec_media = "Video e audio",
    .help_sec_docs = "Immagini, testo, PDF, 3D",
    .help_sec_youtube = "Ricerca YouTube",
    .help_sec_explorer = "Esplora file",

    // Guida dei tasti: nomi dei tasti dipendenti dalla lingua
    .help_key_home_end = "Home  Fine",
    .help_key_zoom = "+ -  rotella",
    .help_key_click_name = "clic sul nome",
    .help_key_right_click = "destro",
    .help_key_space = "Spazio",
    .help_key_page_up_down = "PagSu PagGiù",
    .help_key_click_pdf_page = "clic su pagina PDF",
    .help_key_enter_shift_enter = "Invio  Maiusc+Invio",
    .help_key_enter_esc = "Invio  Esc",
    .help_key_arrows_pg = "frecce  PagSu PagGiù",
    .help_key_enter = "Invio",
    .help_key_enter_right = "Invio  destro",
    .help_key_arrows_enter = "frecce  Invio",

    // Guida dei tasti: descrizioni
    .help_desc_prev_next_file = "file precedente / successivo",
    .help_desc_file_or_pdf_page = "file (nei PDF: pagina)",
    .help_desc_start_end = "inizio / fine",
    .help_desc_zoom = "zoom",
    .help_desc_fit_actual = "adatta / pixel reali",
    .help_desc_rotate_fullscreen = "ruota / schermo intero",
    .help_desc_theme = "tema chiaro / scuro",
    .help_desc_info_help = "informazioni / questa guida",
    .help_desc_explorer_youtube = "esplora file / cerca su YouTube",
    .help_desc_copy_print = "copia testo/PNG / stampa",
    .help_desc_reveal = "mostra nella cartella",
    .help_desc_menu_drag = "menu (trascina: sposta)",
    .help_desc_close = "chiudi",
    .help_desc_play_pause = "play / pausa (anche animazioni)",
    .help_desc_seek = "∓5 s (con Maiusc ∓30 s)",
    .help_desc_pitch_step = "tonalità ± 1 semitono",
    .help_desc_pitch_reset = "tonalità originale",
    .help_desc_audio_video = "solo audio / video",
    .help_desc_yt_sub_queue_web = "YouTube: sottotitoli, coda, web",
    .help_desc_scroll_page = "scorri / pagina",
    .help_desc_jump_pdf_page = "salta a una pagina",
    .help_desc_find = "cerca nel documento",
    .help_desc_next_prev_match = "occorrenza succ. / prec.",
    .help_desc_select_all = "seleziona tutto il testo",
    .help_desc_md_back = "Markdown: torna indietro",
    .help_desc_alpha_voxel = "sfondo trasparente / voxel 3D",
    .help_desc_archive_open_list = "archivi: apri voce / elenco",
    .help_desc_yt_pick = "scegli il video (↑: al campo)",
    .help_desc_yt_search_open = "cerca / apri",
    .help_desc_yt_queue_toggle = "aggiungi / togli dalla coda",
    .help_desc_open_browser = "apri nel browser",
    .help_desc_explorer_pick = "scegli / apri",
    .help_desc_explorer_filter = "filtra per nome",
    .help_desc_parent_dir = "cartella superiore",

    // Piè di pagina guida (toggle controllo aggiornamenti)
    .help_updates_off = "Controllo aggiornamenti: spento",
    .help_updates_yes = "Controllo aggiornamenti: sì",
    .help_updates_no = "Controllo aggiornamenti: no",
};
