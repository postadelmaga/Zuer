//! Stato condiviso di zuer-gui.
//!
//! Contiene `GuiAppState` — il fascio di stato condiviso tra thread finestra
//! (callback input), render worker e thread loader/prefetch — con i campi
//! raggruppati in sotto-struct ESPLICITE per lock (`shared`/`nav`/`pf`, vedi i
//! doc-comment dei tipi), più gli helper che appartengono allo stato stesso
//! (`resetScroll`, `freeTextLines`) e quelli contesi tra gui.zig e
//! input.zig (`isPdfPath`, `minimalFrame`).

const std = @import("std");
const gpu = @import("gpu_renderer.zig");
const image_gpu_mod = @import("image_gpu.zig");
const voxel = @import("voxel.zig");
const decoder_mod = @import("decoder.zig");
const loader_mod = @import("loader.zig");
const print_mod = @import("print.zig");
const text_render = @import("text_render.zig");
// Player video nativo (libav): puntato da `GuiAppState.video`.
const videomod = @import("video.zig");
const anim_ctrl = @import("anim_ctrl.zig");
const follow_mod = @import("follow.zig");
// Ricerca YouTube (overlay tasto `y`): stato puro in `yt_state.zig`.
const yt_state = @import("yt_state.zig");
// Esploratore file (overlay tasto `e`): stesso schema dell'overlay YouTube.
const file_explorer = @import("file_explorer.zig");
// Schermata iniziale (avvio senza argomenti, #88).
const home_mod = @import("home.zig");
const search_bar = @import("search_bar.zig");
const hud_mod = @import("hud.zig");
const info_popup = @import("info_popup.zig");
const context_menu = @import("context_menu.zig");
const update_popup = @import("update_popup.zig");
const ui_theme = @import("ui_theme.zig");
const wake_mod = @import("wake.zig");
const compose = @import("compose.zig");
const TabBarState = compose.TabBarState;
const zrame = @import("zrame");
const zicro = @import("zicro");
const zscroll = zicro.scroll;

/// Un file già decodificato (e, se mesh, già "staged" su memfd) tenuto in cache
/// dal thread di prefetch, pronto per uno swap istantaneo alla navigazione.
/// Lo staging è pura CPU/memfd (`stageToGpu`), NON tocca il renderer Vulkan.
pub const Prefetched = struct {
    decoded: decoder_mod.Decoded,
    stage: ?loader_mod.GpuStage = null,
    /// Immagini: buffer RGBA32 preso in possesso dal decoder (o parcheggiato
    /// alla navigazione), con mip già preparate fuori lock, così il cache-hit è
    /// un semplice swap di puntatore.
    rgba: ?[]align(4) u8 = null,
    /// Catena mip dell'immagine (costruita fuori lock su `rgba`), pronta allo swap.
    mips: compose.MipChain = .{},
    /// Byte effettivi occupati dal contenuto decodificato (per il cap di RAM
    /// della cache, `ZUER_PREFETCH_MAX_MB`): la dimensione su disco non basta,
    /// un GLB da 40 MB espande in centinaia di MB.
    bytes: usize = 0,

    pub fn deinit(self: *Prefetched, gpa: std.mem.Allocator) void {
        self.mips.deinit(gpa);
        self.decoded.deinit(gpa);
        if (self.stage) |*s| s.buffer.deinit(gpa);
        if (self.rgba) |r| gpa.free(r);
        self.rgba = null;
    }
};

/// Tetto della cronologia di navigazione tramite link Markdown (Backspace).
pub const max_link_history: usize = 50;

/// Voce della cronologia link: documento e posizione di scorrimento da ripristinare.
pub const LinkHistoryEntry = struct {
    path: []u8,
    scroll_y: f32,
    scroll_x: f32,
};

/// Azione differita legata a un caricamento specifico: ancora `#sezione` di
/// `altro.md#sezione` oppure ripristino della posizione di scorrimento di
/// `Backspace`. Possiede l'eventuale stringa `anchor` (liberata con `deinit`).
pub const PendingAction = union(enum) {
    none,
    anchor: []u8,
    restore_scroll: struct { y: f32, x: f32 },

    pub fn deinit(self: *PendingAction, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .anchor => |a| gpa.free(a),
            .none, .restore_scroll => {},
        }
        self.* = .none;
    }
};

/// Stato dell'azione post-caricamento dentro `Shared` (protetto da `shared.mutex`):
/// - `.requested`: pubblicata nella STESSA sezione critica di `nav.gen += 1` e
///   `loading = true` (o subito `.committed` sul cache-hit). Una navigazione più
///   recente o un errore di caricamento la annullano.
/// - `.committed`: `commitInstallLocked` ha installato il contenuto con `load_seq`;
///   `renderWorker` la consuma SOLO quando il layout di QUEL `load_seq`
///   (`text_doc != null` e `text_doc_seq == load_seq`) è stato installato.
pub const PendingPostLoad = struct {
    stage: enum { none, requested, committed } = .none,
    gen: u32 = 0,
    load_seq: u32 = 0,
    action: PendingAction = .none,

    pub fn clear(self: *PendingPostLoad, gpa: std.mem.Allocator) void {
        self.action.deinit(gpa);
        self.* = .{};
    }
};

/// Il decode iniziale gira mentre main aspetta di creare la finestra: pubblica
/// la forma del contenuto (così la finestra nasce già della taglia giusta) e poi
/// aspetta la finestra prima di installare (player video e presenter la usano).
pub const Startup = struct {
    /// Taglia della finestra per il contenuto, `(w << 32) | h`; 0 = non ancora nota.
    size: std.atomic.Value(u64) = .init(0),
    /// Zoom iniziale del contenuto (bit di un f32), scritto prima di `size`.
    zoom_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1.0))),
    /// 1 = la finestra esiste e `win` è impostato: il decode può installare.
    win_ready: std.atomic.Value(u32) = .init(0),
};

pub const RetiredStatic = image_gpu_mod.RetiredStatic;

pub const GuiAppState = struct {
    /// Stato condiviso protetto da `shared.mutex` (l'ex `state.mutex`): tutto
    /// ciò che thread finestra (callback input), render worker (rasterizzazione
    /// testo, compose) e thread loader (`commitInstall`) leggono/scrivono in
    /// concorrenza. REGOLA: ogni accesso a questi campi (e a `state.video`)
    /// avviene con `shared.mutex` acquisito.
    pub const Source = union(enum) {
        /// Nessun contenuto (avvio da zero, es. `zuer-gui` con overlay YouTube).
        none,
        /// File o frammento (`#page=N`, `#voce`, `#sheet=N`) su disco.
        file: []u8,
        /// Stream YouTube aperto: il titolo vive qui, mai in `current_file_path`.
        youtube: struct { title: []u8 },
        /// Messaggio di errore/stato al posto del contenuto (mai parcheggiato in
        /// cache di prefetch). `path` è il percorso su disco (eventualmente vuoto).
        message: struct { path: []u8 },

        pub fn deinit(self: *Source, gpa: std.mem.Allocator) void {
            switch (self.*) {
                .none => {},
                .file => |p| gpa.free(p),
                .youtube => |y| gpa.free(y.title),
                .message => |m| gpa.free(m.path),
            }
            self.* = .none;
        }

        /// Percorso su disco (solo per `.file` e `.message`); vuoto su `.none` e `.youtube`.
        pub fn filePath(self: Source) []const u8 {
            return switch (self) {
                .file => |p| p,
                .message => |m| m.path,
                .none, .youtube => &.{},
            };
        }

        /// Titolo dello stream YouTube se aperto, vuoto altrove.
        pub fn streamTitle(self: Source) []const u8 {
            return switch (self) {
                .youtube => |y| y.title,
                else => &.{},
            };
        }

        pub fn isMessage(self: Source) bool {
            return self == .message;
        }
    };

    pub const Shared = struct {
        // Protegge lo stato condiviso tra thread finestra (callback input,
        // loadFile) e thread di rendering (rasterizzazione testo, compose).
        mutex: std.Io.Mutex = .init,

        /// Sorgente aperta (union esplicita, posseduta): file su disco, stream
        /// YouTube, messaggio d'errore o vuota. Aggiornata solo dal punto unico
        /// di commit (`setSourceLocked`).
        source: Source = .none,

        /// Vista non posseduta di `source.filePath()`: contiene ESCLUSIVAMENTE
        /// percorsi su disco (vuota per stream YouTube e avvio da zero).
        current_file_path: []const u8 = &.{},

        // Variabili Zicro/Loader
        decoded: decoder_mod.Decoded = .{ .text = "" },
        /// `decoded` è l'anteprima a bassa risoluzione (tier coarse) di un file il
        /// cui decode pieno deve ancora arrivare: non va messa nella cache di prefetch.
        decoded_is_coarse: bool = false,
        // Pin del decode con contatore di riferimenti per gli accessi fuori-lock
        // concorrenti (`rasterizeText` sul render worker e ricerca asincrona in
        // `search_bar` sullo scheduler): chiunque sostituisca o riallochi
        // `decoded` (`clearOutgoingContentLocked`, `followPoll`) con
        // `decoded_pin_count > 0` parcheggia il vecchio valore in
        // `decoded_retired` invece di liberarlo. L'ultimo de-pin (contatore a 0)
        // svuota la lista e libera i `Decoded` ritirati FUORI da `shared.mutex`.
        decoded_pin_count: u32 = 0,
        decoded_retired: std.ArrayList(decoder_mod.Decoded) = .empty,
        stage_opt: ?loader_mod.GpuStage = null,

        // Variabili di stato rendering
        is_mesh: bool = false,
        is_text: bool = true,
        // Vero per le tabelle (csv/xls/ods...): abilita l'ancoraggio dell'header di
        // colonna durante lo scroll verticale (vedi `table_render.paintViewport`).
        is_table: bool = false,
        // Barra delle linguette dei fogli (solo workbook multi-foglio).
        tab_bar: TabBarState = .{},
        file_changed: bool = false,
        /// Guida dei tasti visibile (`h` la apre e la chiude, Esc la chiude).
        help: bool = false,
        /// Scheda informazioni sul file visibile (`i`, Esc la chiude).
        info: bool = false,
        /// Tonalità dell'audio in semitoni (`+`/`-`/`0` durante la riproduzione).
        /// Resta da un file all'altro finché la finestra è aperta: il render worker
        /// la porta al player del momento (`video.applyPitch`).
        audio_pitch: i8 = 0,
        /// Contenuto della scheda: il render worker la ricostruisce quando cambia
        /// il contenuto (`info_card.seq != load_seq`).
        info_card: info_popup.Card = .{},
        /// Menu del tasto destro.
        menu: context_menu.Ui = .{},
        /// Pannello della stampa (Ctrl+P): conferma, avanzamento, esito.
        print: print_mod.Ui = .{},
        /// Stato interfaccia dell'aggiornamento automatico (#90).
        update: update_popup.Ui = .{},
        // Vero mentre il decoder del file iniziale gira su un thread di background:
        // il worker mostra lo spinner di caricamento invece del contenuto.
        loading: bool = false,
        // Incrementato a ogni load: il worker ri-rasterizza il testo solo quando
        // cambiano file, larghezza o zoom — mai per un semplice scroll.
        load_seq: u32 = 1,
        zoom: f32 = 1.0,
        // Allineato a 4 nel TIPO, non solo nell'alloc: compose/text_render
        // aliasano questo buffer come `[]u32` (color-key, blit a word), e da Zig
        // 0.17 `SafeAllocator` verifica l'allineamento anche in `free` — un campo
        // `[]u8` lo farebbe decadere a 1 e il free andrebbe in panico.
        static_rgba: []align(4) u8 = &.{},
        static_w: u32 = 0,
        static_h: u32 = 0,
        /// Pin di `static_rgba` e `mips` per letture fuori da `shared.mutex`
        /// (upload texture GPU): riserva i posti al pin così il ritiro non può
        /// mai fallire su OOM.
        static_pin_pool: image_gpu_mod.StaticPinPool = .{},
        /// Vero se `static_rgba` proviene da un'immagine con pixel trasparenti
        /// (`ImageData.has_alpha`): abilita la composizione su sfondo e il tasto `v`.
        static_has_alpha: bool = false,
        /// Nitidezza allo zoom profondo (#73): dimensioni originali dell'immagine
        /// (0 se non ridotta oltre 4096 px), copia del buffer base conservata SOLO
        /// mentre è attivo un buffer hi-res (`hires_active`) per liberare la RAM
        /// tornando indietro senza ridecodificare, livello corrente (DPI o max_dim)
        /// e contatore di generazione per annullare i job al cambio file/pagina.
        orig_w: u32 = 0,
        orig_h: u32 = 0,
        base_rgba: []align(4) u8 = &.{},
        base_w: u32 = 0,
        base_h: u32 = 0,
        hires_active: bool = false,
        hires_level: u32 = 0,
        hires_gen: u64 = 0,
        hires_inflight: bool = false,
        /// Livello che non è riuscito (file sparito, decode fallito): non si richiede
        /// più finché il contenuto è questo, o si riproverebbe senza fine.
        hires_failed: u32 = 0,
        hires_debounce_s: f32 = 0,
        hires_last_zoom: f32 = 1.0,
        /// Immagine animata attiva (GIF/WebP/APNG, #72): `Spazio` mette in pausa,
        /// `anim_frame` conta i fotogrammi mostrati. Zero lavoro sulle immagini ferme.
        anim_active: bool = false,
        anim_paused: bool = false,
        anim_frame: u32 = 0,
        /// Sfondo di presentazione per le immagini con trasparenza (tasto `v`):
        /// inizia sulla scacchiera neutra e si mantiene fra immagini nella sessione.
        alpha_bg: compose.AlphaBg = .checker,
        /// Larghezza di finestra per cui il documento testuale/tabella/markdown
        /// corrente è stato impaginato (`rasterizeText`): usata da `compose.textBlitGeom`
        /// e `compose.textScrollContentW` per tenere stabile il testo e non far
        /// comparire la scrollbar orizzontale durante il debounce del resize.
        text_layout_w: u32 = 0,
        /// Soglia di centratura del layout corrente (da `DocLayout.center_min_w`:
        /// > 0 solo per il markdown oltre `max_text_width + 2*pad_x`).
        text_center_min_w: u32 = 0,
        mesh_center: [3]f32 = .{ 0, 0, 0 },
        mesh_max_size: f32 = 1,
        mesh_material: gpu.Material = .{},
        // Modalità voxel (tasto V): ray-march della griglia voxel invece della mesh.
        voxel_mode: bool = false,
        voxel_bbox_min: [3]f32 = .{ 0, 0, 0 },
        voxel_bbox_size: [3]f32 = .{ 1, 1, 1 },
        voxel_dim: u32 = 0,

        // Rotazione 3D e pan: letti dal renderWorker e AZZERATI da `applyDecoded`
        // sotto `mutex` — incrementi a nudo potrebbero far perdere il reset.
        yaw: f32 = 0,
        pitch: f32 = 0,
        pan_x: f32 = 0,
        pan_y: f32 = 0,
        /// La prossima pagina PDF si apre dal FONDO (ci si arriva scorrendo in su
        /// dalla pagina dopo), non dall'alto. Consumato da `applyDecoded`.
        pdf_land_bottom: bool = false,
        // Rotazione della vista (tasto R): quarti di giro orari già APPLICATI a
        // `static_rgba` (immagini/pagine PDF). Persiste tra le pagine dello stesso
        // documento (`applyDecoded` la riapplica), si azzera su un file diverso.
        rotation: u2 = 0,
        // Secondi dall'ultima attività dell'utente (mouse/tasti/nuovo file): guida
        // l'auto-hide dell'etichetta nome file (visibile 2.5 s, poi sfuma).
        ui_idle_s: f32 = 0,
        // Catena mip dell'immagine statica (box-filter 2×, costruita pigramente
        // dal worker quando `static_rgba` cambia): compose campiona bilineare dal
        // livello più vicino alla scala di presentazione → niente aliasing.
        mips: compose.MipChain = .{},
        /// Cresce a ogni sostituzione di `static_rgba` (chi lo assegna lo
        /// incrementa nella riga prima). È la chiave della catena mip: il solo
        /// puntatore non basta, un'immagine nuova con le stesse dimensioni può
        /// essere allocata all'indirizzo di quella appena liberata.
        static_serial: u32 = 0,
        /// Ultima ricarica dopo la caduta della sorgente video (ms, 0 = mai): vedi
        /// `nav.streamFailedLocked`.
        stream_fail_ms: i64 = 0,
        // Offset di scroll corrente (asse Y e X), rispecchiato dalla primitiva `sc` a
        // ogni frame del worker; i consumatori (compose/selezione/header) leggono questi.
        scroll_y: f32 = 0,
        scroll_x: f32 = 0,
        // Scrollbar flottanti egui (zicro.scroll): proprietarie dell'offset, della
        // kinetica e del drag del thumb. Condivise tra thread finestra (callback input:
        // onWheel/onButton*/onMotion) e worker (setViewport/setContent/tick/draw), quindi
        // ogni accesso è sotto `mutex`.
        sc: zscroll.Scroll = .{},

        // Modalità follow (-f, #82): quando non è nullo, `decoded.text` è una
        // vista prefisso `backing[0..len]` e il vero blocco da liberare con
        // `gpa.free` è `follow_backing.?` (crescita geometrica senza realloc in
        // lock, coerente col controllo di lunghezza di `SafeAllocator`).
        follow_backing: ?[]u8 = null,
        /// Identificatore della sessione file aperta (incrementato solo al cambio
        /// file in `commitInstallLocked`, mai sui reset/rebuild di `-f`).
        follow_session: u32 = 1,

        // Layout ritenuto del documento testuale (testo/codice/markdown): righe
        // visive + raster glifi. La pittura avviene per viewport a ogni compose
        // (`paintDocViewport`), mai sull'intero documento — `static_rgba` per
        // questi contenuti resta vuoto e `static_w/h` sono le dimensioni LOGICHE
        // del documento (scrollbar/selezione/hit-test ragionano su quelle).
        // Anche le tabelle (csv/workbook) sono un layout ritenuto (`TableLayout`),
        // dipinte per viewport da `paintTableViewport`: niente bitmap intera.
        text_doc: ?text_render.DocLayout = null,
        /// `load_seq` del contenuto a cui appartiene `text_doc` (0 se assente):
        /// consente al render worker di applicare azioni post-caricamento solo
        /// quando il layout del contenuto corrente è davvero installato.
        text_doc_seq: u32 = 0,

        // Selezione testo (solo percorso CPU): testo semplice per riga visiva e
        // metriche della griglia monospazio per l'hit-testing; ancora/estremo della
        // selezione in coordinate (riga, colonna).
        text_lines: std.ArrayList([]const u8) = .empty,
        text_metrics: text_render.Metrics = .{ .advance = 1, .line_h = 1, .pad_x = 20, .pad_y = 14 },
        sel_active: bool = false,
        sel_selecting: bool = false,
        sel_a: [2]i32 = .{ 0, 0 },
        sel_b: [2]i32 = .{ 0, 0 },

        // Riga selezionata nel listato di un archivio (>= 0 solo quando si mostra
        // la tabella di un archivio): ↑/↓ la spostano, Invio apre la voce. -1 = la
        // selezione non è attiva (contenuto non-archivio). Impostata in
        // `applyDecoded`, letta dall'input e dall'overlay di compose.
        table_sel_row: i32 = -1,

        // Overlay di ricerca YouTube (tasto `y`): query, risultati e stato dei
        // worker yt-dlp. Come tutto in `Shared`, ogni accesso sotto `mutex`.
        yt: yt_state.YtState = .{},

        // Esploratore file (tasto `e`): cartella corrente, voci e miniature.
        // Come tutto in `Shared`, ogni accesso sotto `mutex`.
        fx: file_explorer.FxState = .{},

        // Schermata iniziale (#88): recenti verificati e azioni rapide.
        home: home_mod.State = .{},
        /// Vero se il contenuto corrente è il file iniziale aperto da una
        /// cartella (CLI o clic destro): finché l'utente non cambia file, alla
        /// chiusura non si aggiunge il primo file sopra la cartella nei recenti.
        opened_as_dir: bool = false,

        // Ricerca nel documento (`Ctrl+F` / `⌘F`, #70): query, risultati e stato
        // del worker asincrono. Ogni accesso sotto `mutex`.
        search: search_bar.State = .{},

        // Link cliccabili nei Markdown (#76): posizione puntatore rispecchiata
        // sotto lock così `renderWorker` ricalcola l'hover dopo scorrimento, zoom
        // e nuovo layout senza mai conservare puntatori al `Doc` precedente.
        mouse_x: f32 = -1,
        mouse_y: f32 = -1,
        /// Indice in `text_doc.?.md.?.doc.links` del link sotto il puntatore
        /// (mai un puntatore dentro il layout).
        md_hover_link: ?u32 = null,
        /// Breve messaggio in basso a sinistra (schema rifiutato, file mancante,
        /// link locale in archivio, sezione non trovata, copia immagine, zoom,
        /// tonalità audio) e secondi residui. Uno alla volta, il più recente vince.
        hud_kind: enum { none, status, pdf_page } = .none,
        link_msg: ?[]u8 = null,
        link_msg_s: f32 = 0,
        link_msg_warn: bool = true,
        /// Il puntatore è sopra l'etichetta nome file in alto a destra (#76).
        label_hover: bool = false,
        /// Motivo strutturato del troncamento se un tetto ha tagliato davvero il
        /// contenuto (vuoto se integro, #89). Posseduto, liberato in `deinitLinkState`.
        truncation_reason: []u8 = &.{},
        /// Il puntatore è sopra il badge «incompleto» accanto al nome file (#89).
        trunc_hover: bool = false,
        /// Il puntatore è sopra l'indicatore pagina PDF «N / Tot» (#89).
        pdf_hud_hover: bool = false,
        /// Modalità salto a pagina PDF attiva (clic sull'indicatore «N / Tot», #89).
        page_jump_open: bool = false,
        page_jump_buf: [10]u8 = undefined,
        page_jump_len: u8 = 0,
        /// Cronologia dei salti da link Markdown (tasto `Backspace`, tetto 50).
        link_history: std.ArrayList(LinkHistoryEntry) = .empty,
        /// Azione differita legata a `nav.gen` / `load_seq` (ancora `#sezione`
        /// o ripristino scroll di `Backspace`), pubblicata atomicamente con la
        /// richiesta di caricamento e consumata solo a layout di quel contenuto pronto.
        pending_post_load: PendingPostLoad = .{},

        // Sorgenti A/V del player corrente (percorso locale o URL yt), possedute:
        // servono al toggle 'v' (video ↔ solo audio) e alla ripartenza del motore
        // per riaprire video e traccia audio (anche con tracce DASH separate dopo
        // un avvio su FFmpeg). `av_src_audio` è null quando coincide con `av_src_video`.
        // `av_has_video` = la sorgente HA uno stream video (per gli mp3 il toggle
        // non ha senso).
        av_src_video: ?[]u8 = null,
        av_src_audio: ?[]u8 = null,
        av_has_video: bool = false,

        /// Sostituisce `source` (liberando il precedente) e riallinea la vista
        /// `current_file_path`. Infallibile: da chiamare sotto `shared.mutex`.
        pub fn setSourceLocked(self: *Shared, gpa: std.mem.Allocator, new_source: Source) void {
            self.source.deinit(gpa);
            self.source = new_source;
            self.current_file_path = self.source.filePath();
        }
    };

    /// Thread di caricamento asincrono per la navigazione a cache-miss: decodifica
    /// fuori dal thread finestra così il worker può animare lo spinner (il thread
    /// finestra resta libero di committare). `gen` = latest-wins: il thread
    /// applica solo se la sua generazione è ancora quella corrente.
    /// Tutti i campi sono protetti da `nav.mutex` (l'ex `ld_mutex`).
    pub const Nav = struct {
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        req: ?[]u8 = null, // percorso (posseduto) da caricare, null = nessuna richiesta
        gen: u32 = 0,
        stop: bool = false,
    };

    /// Prefetch dei file adiacenti (navigazione istantanea): un thread di
    /// background decodifica (e stage-a, se mesh) i vicini del file corrente in
    /// `cache`. Alla freccia lo swap è immediato se già in cache; altrimenti si
    /// ricade sul decode sincrono. Il thread NON tocca mai il renderer (solo
    /// decode+stage: CPU/memfd) → nessun accesso Vulkan da più thread.
    /// `applyDecoded` (unico a toccare il renderer) resta sul thread main.
    /// Tutti i campi sono protetti da `pf.mutex` (l'ex `pf_mutex`).
    pub const Pf = struct {
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        cache: std.StringHashMapUnmanaged(Prefetched) = .empty,
        want: [2]?[]u8 = .{ null, null }, // percorsi (posseduti) dei vicini da tenere in cache
        stop: bool = false,
        dirty: bool = false, // richiesta nuova da processare: `want`
        // è uno stato persistente, non una coda, quindi non si può usare per capire
        // se c'è lavoro nuovo — senza questo flag il worker gira a vuoto al 100% di CPU
    };

    // --- Campi senza lock: immutabili post-init o confinati a un thread -------

    gpa: std.mem.Allocator,
    io: std.Io,

    /// Cache dei rasterizzatori glifo, chiave (famiglia, corpo in px). Senza di
    /// essa ogni impaginazione rifà il parse dei TTF e soprattutto RIBUTTA la
    /// cache dei glifi già rasterizzati. CONFINATA AL RENDER WORKER: la usano
    /// solo `rasterizeText` e la pittura per viewport, che girano entrambe lì —
    /// per questo non è protetta da lock. I `Raster` non vengono mai sfrattati,
    /// così i layout ritenuti possono tenerne il puntatore senza possederlo.
    /// Da liberare a fine vita con `raster_cache.deinit(gpa)`.
    raster_cache: text_render.RasterCache = .{},
    /// Blocchi analizzati del markdown aperto (`text_render.MdParsed`): lo zoom
    /// rifà il layout, non l'analisi. CONFINATI AL RENDER WORKER come la cache qui
    /// sopra. Da liberare a fine vita con `md_parsed.deinit()`.
    md_parsed: text_render.MdParsed = .{},

    // Finestra zrame, impostata dopo la sua creazione — dal main, PRIMA di
    // `win.run()` (quindi prima che partano callback e worker); da lì in poi
    // solo letta. Serve alla navigazione per ridimensionare (con animazione)
    // la finestra sulla dimensione del contenuto.
    win: ?*zrame.Window = null,

    // Renderer Vulkan offscreen (posseduto): inizializzato dal main solo se
    // `native`, altrimenti resta `undefined` e nessun call site lo tocca (tutti
    // esclusi a comptime). Le chiamate che lo toccano (setMesh/render/
    // setVoxels/…) sono serializzate da `renderer_mutex`, NON da `shared.mutex`:
    // così il worker può renderizzare la mesh (fence Vulkan di ms) senza tenere
    // il lock condiviso e affamare i callback input.
    // Ordine di lock: chi li prende entrambi acquisisce shared.mutex PRIMA di
    // renderer_mutex (applyDecoded, toggleVoxel); nessuno prende shared.mutex
    // tenendo renderer_mutex.
    renderer: gpu.Renderer = undefined,
    /// Il renderer è inizializzato LAZY (`ensureRendererLocked`): l'init Vulkan
    /// (instance+device+pipeline mesh) costa e per testo/immagini CPU non serve.
    renderer_ready: bool = false,
    /// Init già tentata e fallita: non riprovare (e non ri-loggare) a ogni frame.
    renderer_failed: bool = false,
    /// Ultimo errore del renderer (init fallita o device perso), per il messaggio
    /// mostrato al posto della mesh.
    renderer_error: ?anyerror = null,
    /// Device persi finora: oltre `max_renderer_losses` il renderer resta spento.
    renderer_losses: u8 = 0,
    /// Percorso GPU 2D per immagini opache e pagine PDF (#81): sotto `renderer_mutex`.
    /// Perdite ed errori contati a parte da `renderer_losses`/`renderer_failed`
    /// così un guasto qui non spegne mai il 3D.
    image_gpu: image_gpu_mod.ImageGpu = .{},
    image_gpu_disabled: bool = false,
    image_gpu_losses: u8 = 0,
    /// Generazione del device Vulkan corrente (incrementa a ogni creazione/perdita,
    /// sotto `renderer_mutex`): impedisce al thread di preparazione immagini di
    /// pubblicare una texture preparata su un device ormai distrutto.
    renderer_gen: u64 = 0,
    /// Numero di operazioni fuori `renderer_mutex` che usano `renderer.device`
    /// (`image_gpu.prepareUpload`): `destroyRendererOnLossLocked` attende che
    /// scenda a 0 (rilasciando temporaneamente `renderer_mutex`) prima di `deinit`.
    renderer_device_users: std.atomic.Value(u32) = .init(0),
    /// Contatore di annullamento per il thread di preparazione GPU immagini:
    /// incrementato su perdita device, cambio file o chiusura finestra.
    renderer_prep_cancel: std.atomic.Value(u64) = .init(0),
    renderer_mutex: std.Io.Mutex = .init,
    /// Serializza la lettura/scrittura del file coda YouTube (`ytqueue.tsv` +
    /// `.tmp`). Ordine di lock fisso: `yt_queue_io_mutex` → `shared.mutex`
    /// (mai acquisire `yt_queue_io_mutex` mentre si tiene `shared.mutex`), così
    /// chi salva la coda serializza lo stato corrente DOPO aver acquisito il
    /// mutex di scrittura e due salvataggi concorrenti non si sovrascrivono mai.
    yt_queue_io_mutex: std.Io.Mutex = .init,
    // Player video nativo (posseduto; player null = nessun video). Lo stato
    // interno del player è condiviso col worker sotto `shared.mutex`
    // (`isActive()` è letto anche senza lock dal thread finestra — storico).
    video: videomod.VideoState = .{},
    // Controller del thread per immagini animate (GIF/WebP/APNG, #72): avviato
    // pigramente solo sulle immagini candidate, fermo a 0% CPU in pausa o nascosto.
    anim: anim_ctrl.Controller = .{},
    // Modalità follow (-f, stile tail -f): thread dedicato (`follow.Watcher`) che
    // sorveglia crescita e rotazione fuori da `shared.mutex`. Immutabile post-init.
    follow: bool = false,
    follow_watcher: follow_mod.Watcher = .{},
    /// Tema grafico attivo, letto da un solo punto atomico (nessuna globale nuda):
    /// tutti i thread usano `themeMode()` / `uiTheme()`.
    theme_mode: std.atomic.Value(u8) = .init(@backingInt(ui_theme.Mode.dark)),
    /// Ultimo tema di sistema rilevato in background (0 = ignoto, 1 = dark, 2 = light).
    system_theme: std.atomic.Value(u8) = .init(0),
    /// Segnale per il thread finestra (`on_draw`): riapplicare `win.setStyle`
    /// (tema di sistema rilevato dopo l'avvio, o `media_active` cambiato).
    style_dirty: std.atomic.Value(bool) = .init(false),
    /// C'è un video o un audio sullo schermo: lo scrive il render worker.
    media_active: std.atomic.Value(bool) = .init(false),
    /// Tema del vetro applicato alla finestra (diagnostica, riga `[state]`).
    glass_mode: std.atomic.Value(u8) = .init(@backingInt(ui_theme.Mode.dark)),
    /// Sveglia del render worker a riposo (Linux futex, #92): notificata dai
    /// callback di input e da `nav.commitInstall` così il primo input dopo una
    /// pausa non aspetta il giro successivo a 20 Hz.
    render_wake: wake_mod.Wake = .{},
    /// Stato fuori lock dell'aggiornamento automatico (lock istanza, cancel,
    /// avanzamento download, idoneità piattaforma, #90).
    update_rt: update_popup.Runtime = .{},

    // Stato file (lista della cartella): popolata da `initFileList` prima dello
    // spawn dei thread; `current_file_index` è poi mutato solo dal thread
    // finestra (`navigate`) e letto da `schedulePrefetchAround` anche sui
    // thread loader senza lock — comportamento storico.
    file_list: std.ArrayList([]const u8) = .empty,
    current_file_index: ?usize = null,
    /// Cartella a cui si riferisce `file_list` ("" = i nomi valgono così come
    /// sono, relativi alla cartella corrente del processo). Campo proprio, scritto
    /// insieme alla lista sotto `shared.mutex`: ricavarla dal percorso corrente
    /// non funziona quando ciò che è aperto non è un file della lista.
    list_dir: []u8 = &.{},
    /// Vero se la finestra iniziale è già stata dimensionata sulle dimensioni
    /// reali del contenuto (header immagine letto in main, tabella sincrona):
    /// `decodeInitial` allora NON richiede un resize dopo l'apply.
    initial_size_known: bool = false,
    /// Avvio senza salti: il decode iniziale parte PRIMA della finestra (vedi
    /// `nav.awaitWindow` e `main` in gui.zig).
    startup: Startup = .{},

    // Stato di trascinamento e ultima posizione nota del puntatore: toccati
    // SOLO dal thread finestra (callback input). -1 = puntatore ancora fuori:
    // tiene nascoste le scrollbar flottanti finché il puntatore non entra
    // davvero (0,0 sarebbe già "dentro" e le mostrerebbe subito).
    dragging: bool = false,
    /// La pressione in corso è di un pulsante a schermo (stampa, nome del file, pagina
    /// PDF): solo in quel caso il rilascio è suo. Un trascinamento finito lì sopra deve
    /// invece arrivare a chi lo ha cominciato, o resta attaccato al puntatore.
    chrome_press: bool = false,
    last_x: f32 = -1,
    /// Dove è stato premuto il destro, finché non si sa se è un clic (menu)
    /// o un trascinamento (sposta la finestra). Solo thread finestra.
    right_press: ?[2]f32 = null,
    last_y: f32 = -1,
    // Stato pressione/trascinamento su un link Markdown (solo thread finestra).
    md_link_down_id: ?u32 = null,
    md_link_down_x: f32 = 0,
    md_link_down_y: f32 = 0,
    md_link_dragged: bool = false,
    // Stato del tasto Ctrl (per Ctrl+C = copia negli appunti). Solo thread finestra.
    ctrl_down: bool = false,
    // Stato del tasto Shift (Shift+rotella = scroll orizzontale). Solo thread finestra.
    shift_down: bool = false,
    /// Ultimo cambio pagina PDF dato dalla rotella (ms): una rotellata veloce
    /// sfoglia una pagina alla volta, non dieci.
    pdf_wheel_turn_ms: i64 = 0,
    /// Ultima taglia (logica) chiesta alla finestra dallo zoom e quando: gli scatti
    /// di una rotellata arrivano prima che la finestra l'abbia applicata, e devono
    /// partire da lì, non dalla taglia vecchia (sennò se ne perdono metà).
    zoom_win_req: [2]f32 = .{ 0, 0 },
    zoom_win_req_ms: i64 = 0,

    // Gruppi di campi per lock (vedi i doc-comment dei rispettivi tipi).
    shared: Shared = .{},
    nav: Nav = .{},
    pf: Pf = .{},

    pub fn themeMode(self: *const GuiAppState) ui_theme.Mode {
        return ui_theme.Mode.fromU8(self.theme_mode.load(.acquire));
    }

    pub fn uiTheme(self: *const GuiAppState) *const ui_theme.Theme {
        return ui_theme.get(self.themeMode());
    }

    /// Tema del vetro: sotto un video o un audio è sempre quello scuro, o un film a
    /// schermo intero avrebbe le bande chiare e l'oscilloscopio un fondo grigio.
    pub fn windowTheme(self: *const GuiAppState) *const ui_theme.Theme {
        return if (self.media_active.load(.acquire)) &ui_theme.dark else self.uiTheme();
    }

    pub fn knownSystemTheme(self: *const GuiAppState) ?ui_theme.Mode {
        return switch (self.system_theme.load(.acquire)) {
            1 => .dark,
            2 => .light,
            else => null,
        };
    }

    pub fn setSystemTheme(self: *GuiAppState, mode: ui_theme.Mode) void {
        const v: u8 = switch (mode) {
            .dark => 1,
            .light => 2,
        };
        self.system_theme.store(v, .release);
    }

    /// Ricostruisce la geometria dal buffer staging (il vertex buffer GPU: vertici
    /// interleaved pos+normal+uv+tangent a stride 48, poi indici u32) e la
    /// voxelizza. Così la geometria CPU può essere liberata dopo l'upload
    /// (`freeMeshCpuData`) e rigenerata solo quando serve (tasto V). Colore dai
    /// base_color dei submesh (le texture sorgente sono già liberate).
    pub fn voxelizeFromStage(self: *GuiAppState, dim: u32) ?voxel.Grid {
        const stage = self.shared.stage_opt orelse return null;
        if (self.shared.decoded != .mesh) return null;
        const buf = stage.buffer.ptr;
        const stride: usize = 48;
        const vcount = stage.vertex_bytes / stride;
        const icount = stage.index_bytes / 4;
        if (vcount == 0 or icount < 3 or (vcount * stride) > buf.len) return null;

        const rdF = struct {
            fn f(b: []const u8, o: usize) f32 {
                return @bitCast(std.mem.readInt(u32, b[o..][0..4], .little));
            }
        }.f;

        const verts = self.gpa.alloc([3]f32, vcount) catch return null;
        defer self.gpa.free(verts);
        const uvs = self.gpa.alloc([2]f32, vcount) catch return null;
        defer self.gpa.free(uvs);
        var bbmin = [3]f32{ std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32) };
        var bbmax = [3]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (0..vcount) |i| {
            const o = i * stride;
            const p = [3]f32{ rdF(buf, o), rdF(buf, o + 4), rdF(buf, o + 8) };
            verts[i] = p;
            uvs[i] = .{ rdF(buf, o + 24), rdF(buf, o + 28) };
            inline for (0..3) |k| {
                bbmin[k] = @min(bbmin[k], p[k]);
                bbmax[k] = @max(bbmax[k], p[k]);
            }
        }

        const nfaces = icount / 3;
        const faces = self.gpa.alloc(decoder_mod.Face, nfaces) catch return null;
        defer self.gpa.free(faces);
        const ibase = stage.vertex_bytes;
        for (0..nfaces) |f| {
            faces[f] = .{
                .v1 = std.mem.readInt(u32, buf[ibase + (f * 3 + 0) * 4 ..][0..4], .little),
                .v2 = std.mem.readInt(u32, buf[ibase + (f * 3 + 1) * 4 ..][0..4], .little),
                .v3 = std.mem.readInt(u32, buf[ibase + (f * 3 + 2) * 4 ..][0..4], .little),
            };
        }

        var m = self.shared.decoded.mesh; // copia scalari + puntatore submesh (metadati vivi)
        m.vertices = verts;
        m.faces = faces;
        m.uvs = uvs;
        m.bbox_min = bbmin;
        m.bbox_max = bbmax;
        return voxel.voxelize(self.gpa, m, dim);
    }
};

/// Registra le sorgenti A/V correnti del player in `Shared` prendendo possesso
/// di `src_owned` e `audio_owned` (già duplicate fuori lock): infallibile sotto
/// `shared.mutex`. `audio_owned` è null quando coincide col video.
pub fn setAvSrcOwned(state: *GuiAppState, src_owned: ?[]u8, audio_owned: ?[]u8, src_has_video: bool) void {
    if (state.shared.av_src_video) |o| state.gpa.free(o);
    if (state.shared.av_src_audio) |o| state.gpa.free(o);
    state.shared.av_src_video = src_owned;
    state.shared.av_src_audio = audio_owned;
    state.shared.av_has_video = src_has_video;
}

/// Inizializza il renderer Vulkan alla prima necessità (mesh/voxel/testo GPU).
/// Da chiamare con `renderer_mutex` GIÀ acquisito. false = init impossibile
/// (loggato una volta): il chiamante salta il lavoro GPU.
pub fn ensureRendererLocked(state: *GuiAppState) bool {
    if (comptime !@import("build_options").gpu) return false;
    if (state.renderer_ready) return true;
    if (state.renderer_failed) return false;
    state.renderer = gpu.Renderer.init(state.gpa, .{}) catch |e| {
        state.renderer_failed = true;
        state.renderer_error = e;
        std.debug.print("zuer: init renderer Vulkan fallita: {s} (mesh/3D non disponibili)\n", .{@errorName(e)});
        return false;
    };
    state.renderer_ready = true;
    state.renderer_gen +%= 1;
    return true;
}

pub const max_renderer_losses = 2;
pub const max_image_gpu_losses = 2;

/// Sposta fuori `state.renderer`/`image_gpu`, annulla eventuali staging in corso
/// e attende (senza tenere `renderer_mutex`, evitando deadlock) che nessun thread
/// usi più `old_r.device` prima di chiamare `deinit`. Chiamata e restituita con
/// `renderer_mutex` acquisito.
fn destroyRendererOnLossLocked(state: *GuiAppState) bool {
    if (comptime !@import("build_options").gpu) return false;
    if (!state.renderer_ready) return false;
    var old_ig = state.image_gpu;
    state.image_gpu = .{};
    var old_r = state.renderer;
    state.renderer_ready = false;
    state.renderer_gen +%= 1;
    _ = state.renderer_prep_cancel.fetchAdd(1, .release);
    state.renderer_mutex.unlock(state.io);
    while (state.renderer_device_users.load(.acquire) != 0) {
        state.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    if (old_ig.ready) old_ig.deinit(&old_r);
    old_r.deinit();
    state.renderer_mutex.lockUncancelable(state.io);
    return true;
}

/// Device Vulkan perso (`error.VulkanDeviceLost` da un render): distrugge il
/// renderer, che non è più utilizzabile. Ritorna true se si può ricostruirlo
/// (alla prossima `ensureRendererLocked`, con ricarica del file corrente da
/// parte del chiamante); false = troppe perdite, il renderer resta spento e la
/// GUI prosegue senza GPU. Da chiamare con `renderer_mutex` acquisito.
pub fn rendererLostLocked(state: *GuiAppState) bool {
    if (comptime !@import("build_options").gpu) return false;
    if (!destroyRendererOnLossLocked(state)) return false;
    state.renderer_error = error.VulkanDeviceLost;
    state.renderer_losses += 1;
    if (state.renderer_losses > max_renderer_losses) {
        state.renderer_failed = true;
        std.debug.print("zuer: device Vulkan perso {d} volte, renderer GPU spento (mesh/3D non disponibili)\n", .{state.renderer_losses});
        return false;
    }
    std.debug.print("zuer: device Vulkan perso, ricostruisco il renderer ({d}/{d})\n", .{ state.renderer_losses, max_renderer_losses });
    return true;
}

/// Device Vulkan perso durante il rendering GPU 2D delle immagini (#81): distrugge
/// `image_gpu` e `renderer` (il device non è più valido), ma conta le perdite in
/// `image_gpu_losses` senza intaccare `renderer_losses` né `renderer_failed` del 3D.
/// Oltre `max_image_gpu_losses` spegne solo il percorso immagini GPU. Con `renderer_mutex`.
pub fn imageGpuLostLocked(state: *GuiAppState) void {
    if (comptime !@import("build_options").gpu) return;
    _ = destroyRendererOnLossLocked(state);
    state.image_gpu_losses += 1;
    if (state.image_gpu_losses > max_image_gpu_losses) {
        state.image_gpu_disabled = true;
    }
}

/// Riporta la scrollbar all'origine azzerando offset, kinetica e coda di smoothing.
/// Il chiamante deve già detenere il `mutex`. Usato ai cambi di foglio/file.
pub fn resetScroll(sc: *zscroll.Scroll) void {
    sc.offset = .{ 0, 0 };
    sc.vel = .{ 0, 0 };
    sc.unprocessed = .{ 0, 0 };
}

/// Libera il testo per-riga trattenuto per la selezione.
pub fn freeTextLines(state: *GuiAppState) void {
    for (state.shared.text_lines.items) |l| state.gpa.free(l);
    state.shared.text_lines.clearRetainingCapacity();
}

/// Libera il layout ritenuto del documento testuale (righe + raster glifi).
/// Da chiamare con `state.shared.mutex` acquisito, come `freeTextLines`.
pub fn freeTextDoc(state: *GuiAppState) void {
    if (state.shared.text_doc) |*doc| doc.deinit();
    state.shared.text_doc = null;
    state.shared.text_doc_seq = 0;
    state.shared.text_layout_w = 0;
    state.shared.text_center_min_w = 0;
}

/// Proporzioni (`w << 32 | h`) a cui bloccare la finestra per un'immagine o una
/// pagina PDF, così ridimensionandola non compaiono bande ai lati; 0 = libere
/// (testo, tabelle, mesh, nessun contenuto). Le forme estreme (oltre 4:1) restano
/// libere: una finestra 10:1 sarebbe inservibile, lì le bande sono il male minore.
/// `s` è `GuiAppState.Shared`, letto con `mutex` acquisito.
pub fn imageAspectLocked(s: anytype) u64 {
    if (s.decoded != .image or s.is_text or s.is_mesh) return 0;
    const dims = compose.rotatedDims(s.static_w, s.static_h, s.rotation);
    const w = dims[0];
    const h = dims[1];
    if (w == 0 or h == 0 or w > 4 * h or h > 4 * w) return 0;
    return @as(u64, w) << 32 | h;
}

/// Percorso della pagina `page` (1-based) del PDF `clean_path` (senza frammento).
/// Delega al formatter canonico `DocTarget` così navigazione e prefetch producono
/// sempre la stessa chiave cache.
pub fn pdfPagePath(gpa: std.mem.Allocator, clean_path: []const u8, page: usize) ![]u8 {
    return (decoder_mod.DocTarget{ .path = clean_path, .sel = .{ .page = page } }).formatAlloc(gpa);
}

pub fn isPdfPath(path: []const u8) bool {
    const clean_path = decoder_mod.DocTarget.parse(path).path;
    return std.mem.endsWith(u8, clean_path, ".pdf") or std.mem.endsWith(u8, clean_path, ".PDF");
}

/// Vero quando è mostrato il LISTATO di un archivio (nessuna voce selezionata nel
/// path): abilita selezione di riga + Invio per aprire la voce.
pub fn isArchiveListing(path: []const u8) bool {
    const t = decoder_mod.DocTarget.parse(path);
    return t.sel == .none and decoder_mod.isArchiveExt(decoder_mod.getExtension(t.path));
}

/// Vero quando si è DENTRO un archivio (`archivio#voce`): Esc torna al listato.
pub fn isInsideArchive(path: []const u8) bool {
    return decoder_mod.DocTarget.parse(path).archiveEntry() != null;
}

/// Zoom "contain": scala il frame così che stia interamente nella finestra
/// mantenendo l'aspetto (il lato limitante tocca il bordo).
/// Restringe il "vuoto" attorno alla finestra: gutter (margin) più stretto e ombra
/// più contenuta, mantenendo il carattere di ogni preset. Un solo frame di vetro,
/// minimale ed elegante, uguale per ogni tipo di file (immagine, video, pdf, mesh…).
/// Il margin resta abbastanza ampio da ospitare l'ombra senza tagliarla.
pub fn minimalFrame(s: zrame.Style, th: *const ui_theme.Theme) zrame.Style {
    var out = s;
    // Il contenuto occupa TUTTA la finestra: nessun gutter, nessuna ombra (che
    // dovrebbe vivere nel gutter). Della cornice resta solo la forma: gli angoli
    // arrotondati del pannello (`corner_radius`) ritagliano il contenuto in modo
    // concentrico e anti-aliasato, senza fascia di dissolvenza lungo i bordi —
    // il vetro/fumo del preset si vede solo negli angoli, dove il contenuto è
    // ritagliato, non come cornice.
    // Nessun gutter e nessuna ombra: con una fascia trasparente intorno al
    // pannello il compositor vi applicava blur/tinta e l'ombra diventava una banda
    // scura netta (provato: non va). La definizione la danno l'anello da 1 px e
    // la dissolvenza degli angoli qui sotto.
    out.margin = 0;
    out.shadow_blur = 0;
    out.shadow_offset_y = 0;
    // Vetro di ciò che resta scoperto (angoli, contenuti con alpha, documenti di
    // testo col fondo trasparente): quasi nero o quasi bianco secondo il tema, e
    // coprente, così il testo stacca sul blur del compositor; lo sheen dà il
    // gradiente «fumo» verticale.
    out.glass = th.glass_tint;
    out.sheen = th.glass_sheen;
    out.content_fade_width = 0;
    out.content_radius = out.corner_radius; // concentrico: margine 0
    // Niente dissolvenza negli angoli: il pannello di vetro sta SOTTO il contenuto,
    // quindi sfumare il contenuto scopre il vetro e l'angolo mostra un arco invece
    // di fondersi col desktop (provato: non va). Il ritaglio anti-aliasato basta.
    out.corner_fade_width = 0;
    // Anello di definizione 1 px sopra il contenuto (chiaro in alto, scuro in
    // basso): una finestra chiara senza cornice altrimenti «sparisce» su fondo chiaro.
    out.edge_ring_alpha = th.edge_ring_alpha;
    return out;
}

/// Applica alla finestra il vetro giusto (`windowTheme`) conservando la geometria
/// di schermo intero. Da chiamare SEMPRE sul thread della finestra.
pub fn applyWindowStyle(state: *GuiAppState, win: *zrame.Window) void {
    const th = state.windowTheme();
    var st = minimalFrame(zrame.Style.fluent(), th);
    if (win.fullscreen) {
        st.margin = 0;
        st.corner_radius = 0;
        st.content_radius = 0;
    }
    win.setStyle(st) catch return;
    state.glass_mode.store(@backingInt(th.mode), .release);
}

/// Nome da mostrare per ciò che è aperto: il titolo dello stream, o il nome del
/// file. Con `shared.mutex` acquisito (la slice punta dentro lo stato).
pub fn labelName(state: *const GuiAppState) []const u8 {
    const st = state.shared.source.streamTitle();
    if (st.len > 0) return st;
    return std.fs.path.basename(state.shared.current_file_path);
}

/// Riallinea `decoded.text` al blocco completo `follow_backing` (se presente)
/// prima di liberarlo o parcheggiarlo in `decoded_retired`. Con `shared.mutex`.
pub fn restoreFollowBackingLocked(state: *GuiAppState) void {
    if (state.shared.follow_backing) |b| {
        if (state.shared.decoded == .text) state.shared.decoded.text = b;
        state.shared.follow_backing = null;
    }
}

/// Incrementa il contatore di pin su `shared.decoded` (da chiamare prima di
/// rilasciare `shared.mutex` per usare un payload decodificato fuori dal lock).
pub fn pinDecodedLocked(state: *GuiAppState) void {
    state.shared.decoded_pin_count += 1;
}

/// Parcheggia un `Decoded` sostituito mentre `decoded_pin_count > 0` così che
/// i lettori fuori-lock non accedano a memoria liberata. Con `shared.mutex`.
pub fn retireDecodedLocked(state: *GuiAppState, old: decoder_mod.Decoded) void {
    state.shared.decoded_retired.append(state.gpa, old) catch {
        // Su OOM della minuscola lista, preferiamo rinunciare al free rispetto
        // a un use-after-free sui worker attivi.
    };
}

/// Decrementa `decoded_pin_count`; se raggiunge 0, trasferisce al chiamante
/// l'eventuale lista di `decoded_retired` da liberare FUORI da `shared.mutex`
/// con `freeRetiredDecoded`.
pub fn unpinDecodedTakeRetiredLocked(state: *GuiAppState) std.ArrayList(decoder_mod.Decoded) {
    std.debug.assert(state.shared.decoded_pin_count > 0);
    state.shared.decoded_pin_count -= 1;
    if (state.shared.decoded_pin_count == 0 and state.shared.decoded_retired.items.len > 0) {
        const taken = state.shared.decoded_retired;
        state.shared.decoded_retired = .empty;
        return taken;
    }
    return .empty;
}

/// Libera una lista di `Decoded` ritirati (da chiamare FUORI da `shared.mutex`).
pub fn freeRetiredDecoded(gpa: std.mem.Allocator, list: *std.ArrayList(decoder_mod.Decoded)) void {
    for (list.items) |*d| d.deinit(gpa);
    list.deinit(gpa);
}

/// Pinna `static_rgba` e `mips` prima di rilasciare `shared.mutex` (es. upload
/// texture GPU fuori lock), pre-riservando i posti in `static_pin_pool.retired`
/// così il parcheggio al cambio file non può fallire su OOM. Con `shared.mutex`.
pub fn pinStaticLocked(state: *GuiAppState) !void {
    try state.shared.static_pin_pool.pin(state.gpa, state.shared.static_rgba, &state.shared.mips);
}

/// Vero mentre almeno un lettore fuori lock tiene un pin su `static_rgba`/`mips`.
pub fn hasStaticPinLocked(state: *const GuiAppState) bool {
    return state.shared.static_pin_pool.count > 0;
}

/// Libera `buf` (`static_rgba` sostituito) oppure lo parcheggia in `static_pin_pool`
/// se quel puntatore è pinnato fuori lock. Infallibile. Con `shared.mutex`.
pub fn retireOrFreeStaticRgbaLocked(state: *GuiAppState, buf: []align(4) u8) void {
    state.shared.static_pin_pool.retireOrFreeRgba(state.gpa, buf);
}

/// Rilascia `shared.mips` oppure lo parcheggia in `static_pin_pool` se quel
/// buffer mip è pinnato fuori lock. Infallibile. Con `shared.mutex`.
pub fn retireOrReleaseMipsLocked(state: *GuiAppState) void {
    state.shared.static_pin_pool.retireOrReleaseMips(state.gpa, &state.shared.mips);
}

/// `shared.mips` della sorgente corrente (`MipChain.ensure`). Se appartengono a un
/// altro buffer (versione hi-res arrivata, contenuto nuovo) `ensure` li libererebbe:
/// passano prima da `static_pin_pool`, perché l'upload GPU può starli ancora
/// copiando fuori lock. Unico modo di aggiornarli nel render worker. Con `shared.mutex`.
pub fn ensureMipsLocked(state: *GuiAppState) void {
    const sh = &state.shared;
    if (sh.mips.src_ptr != sh.static_rgba.ptr or sh.mips.src_serial != sh.static_serial) retireOrReleaseMipsLocked(state);
    sh.mips.ensure(state.gpa, sh.static_rgba, sh.static_w, sh.static_h, sh.static_serial, sh.static_has_alpha);
}

/// Rilascia un pin su `static_rgba`/`mips`; se scende a 0 trasferisce i buffer
/// ritirati da liberare FUORI da `shared.mutex` con `freeRetiredStatic`.
pub fn unpinStaticTakeRetiredLocked(state: *GuiAppState) std.ArrayList(RetiredStatic) {
    return state.shared.static_pin_pool.unpinTakeRetired();
}

/// Libera i buffer `static_rgba` e `MipChain` ritirati FUORI da `shared.mutex`.
pub fn freeRetiredStatic(gpa: std.mem.Allocator, list: *std.ArrayList(RetiredStatic)) void {
    image_gpu_mod.StaticPinPool.freeRetiredList(gpa, list);
}

/// Accoda `(path, scroll_y, scroll_x)` nella cronologia Backspace (tetto 50).
/// Con `shared.mutex` acquisito.
pub fn pushLinkHistoryLocked(state: *GuiAppState, path: []const u8, scroll_y: f32, scroll_x: f32) void {
    if (path.len == 0) return;
    const dup = state.gpa.dupe(u8, path) catch return;
    const h = &state.shared.link_history;
    if (h.items.len >= max_link_history) {
        const oldest = h.orderedRemove(0);
        state.gpa.free(oldest.path);
    }
    h.append(state.gpa, .{ .path = dup, .scroll_y = scroll_y, .scroll_x = scroll_x }) catch {
        state.gpa.free(dup);
    };
}

/// Estrae l'ultimo salto dalla cronologia Backspace (il chiamante libera `path`).
/// Con `shared.mutex` acquisito.
pub fn popLinkHistoryLocked(state: *GuiAppState) ?LinkHistoryEntry {
    return state.shared.link_history.pop();
}

/// Svuota la cronologia Backspace (es. al cambio file con le frecce).
/// Con `shared.mutex` acquisito.
pub fn clearLinkHistoryLocked(state: *GuiAppState) void {
    const h = &state.shared.link_history;
    for (h.items) |e| state.gpa.free(e.path);
    h.clearRetainingCapacity();
}

/// Libera eventuali ancora o ripristino scroll pendenti. Con `shared.mutex`.
pub fn clearPendingLinkNavLocked(state: *GuiAppState) void {
    state.shared.pending_post_load.clear(state.gpa);
}

/// Rettangolo dell'etichetta nome file cliccabile («Mostra nella cartella», #76)
/// impacchettato in 4 × u16 `(x | y<<16 | w<<32 | h<<48)`; 0 = non cliccabile.
pub var label_rect: std.atomic.Value(u64) = .init(0);
/// Rettangolo del badge discreto «incompleto» accanto al nome file (#89).
pub var trunc_badge_rect: hud_mod.RectAtom = .{};
/// Rettangolo dell'indicatore pagina PDF «N / Tot» cliccabile (#89).
pub var pdf_hud_rect: hud_mod.RectAtom = .{};

pub fn packLabelRect(x: i32, y: i32, w: i32, h: i32) u64 {
    return hud_mod.packRect(x, y, w, h);
}

pub fn labelRectHit(x: f32, y: f32) bool {
    return hud_mod.rectHit(label_rect.load(.monotonic), x, y);
}

/// Aggiorna il motivo strutturato di troncamento del contenuto corrente (#89).
/// Slice vuota = documento integro (nessun badge). Con `shared.mutex`.
pub fn setTruncationReasonLocked(state: *GuiAppState, reason: []const u8) void {
    if (std.mem.eql(u8, state.shared.truncation_reason, reason)) return;
    if (state.shared.truncation_reason.len > 0) state.gpa.free(state.shared.truncation_reason);
    if (reason.len == 0) {
        state.shared.truncation_reason = &.{};
    } else {
        state.shared.truncation_reason = state.gpa.dupe(u8, reason) catch &.{};
    }
    state.shared.file_changed = true;
}

/// Chiude la modalità salto a pagina PDF (se aperta). Con `shared.mutex`.
pub fn closePageJumpLocked(state: *GuiAppState) void {
    if (!state.shared.page_jump_open) return;
    state.shared.page_jump_open = false;
    state.shared.page_jump_len = 0;
    state.shared.file_changed = true;
}

/// Mostra un breve messaggio in basso a sinistra (avviso in colore `warn`).
/// Con `shared.mutex` acquisito.
pub fn setLinkMsgLocked(state: *GuiAppState, msg: []const u8) void {
    setStatusMsgLocked(state, msg, true, 3.5);
}

/// Come `setLinkMsgLocked`, scegliendo se usare tinta di avviso (`is_warn`) o
/// informativa (`fg`) e la durata in secondi. Uno alla volta: il più recente
/// vince su qualunque indicatore precedente (anche «N / Tot»). Con `shared.mutex`.
pub fn setStatusMsgLocked(state: *GuiAppState, msg: []const u8, is_warn: bool, dur_s: f32) void {
    if (state.shared.link_msg) |old| state.gpa.free(old);
    state.shared.link_msg = state.gpa.dupe(u8, msg) catch null;
    if (state.shared.link_msg != null) {
        state.shared.hud_kind = .status;
        state.shared.link_msg_s = dur_s;
        state.shared.link_msg_warn = is_warn;
    } else {
        state.shared.hud_kind = .none;
        state.shared.link_msg_s = 0;
    }
    state.shared.file_changed = true;
}

/// Mostra l'indicatore di pagina PDF «N / Tot» se il documento corrente è un
/// PDF con più di una pagina. Vince sull'indicatore precedente (latest-wins).
/// Con `shared.mutex` acquisito.
pub fn showPdfPageHudLocked(state: *GuiAppState) void {
    const sh = &state.shared;
    if (sh.decoded != .image or sh.decoded.image.total_pages <= 1 or !isPdfPath(sh.current_file_path)) return;
    if (sh.link_msg) |old| {
        state.gpa.free(old);
        sh.link_msg = null;
    }
    sh.hud_kind = .pdf_page;
    sh.link_msg_s = hud_mod.pdf_page_dur_s;
    sh.link_msg_warn = false;
    sh.file_changed = true;
}

/// Mostra lo zoom corrente nel micro-HUD. Con `shared.mutex`.
pub fn showZoomHudLocked(state: *GuiAppState, zoom: f32) void {
    var buf: [32]u8 = undefined;
    const txt = hud_mod.formatZoom(&buf, zoom);
    if (txt.len > 0) setStatusMsgLocked(state, txt, false, hud_mod.status_dur_s);
}

/// Mostra lo spostamento di tonalità audio nel micro-HUD. Con `shared.mutex`.
pub fn showPitchHudLocked(state: *GuiAppState, semitones: i8) void {
    var buf: [48]u8 = undefined;
    const txt = hud_mod.formatPitch(&buf, semitones);
    if (txt.len > 0) setStatusMsgLocked(state, txt, false, hud_mod.status_dur_s);
}

/// Spegne l'indicatore micro-HUD corrente. Con `shared.mutex`.
pub fn clearLinkMsgLocked(state: *GuiAppState) void {
    if (state.shared.link_msg) |old| state.gpa.free(old);
    state.shared.link_msg = null;
    state.shared.link_msg_s = 0;
    state.shared.hud_kind = .none;
}

/// Rilascia tutta la memoria della navigazione link e degli indicatori allo shutdown.
pub fn deinitLinkState(state: *GuiAppState) void {
    clearLinkHistoryLocked(state);
    state.shared.link_history.deinit(state.gpa);
    clearPendingLinkNavLocked(state);
    clearLinkMsgLocked(state);
    if (state.shared.truncation_reason.len > 0) {
        state.gpa.free(state.shared.truncation_reason);
        state.shared.truncation_reason = &.{};
    }
}
