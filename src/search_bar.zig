//! Barra di ricerca nel documento (`Ctrl+F` / `⌘F`, #70): stato, worker
//! asincrono sullo scheduler globale, scorrimento verso il match attivo e
//! disegno della pillola compatta in alto a destra nello stile di `overlay_ui`.
//!
//! Memoria e thread:
//! - Nessuna scansione sul thread finestra né sotto `shared.mutex`: ogni
//!   ricerca (completa o incrementale `-f`) pinna `decoded` tramite
//!   `decoded_pin_count`, sottomette un task `.interactive` allo scheduler
//!   globale e rilascia il pin al termine, liberando eventuali `decoded_retired`
//!   fuori dal lock.
//! - Un `CancelToken` atomico con refcount (`State` + `SearchJob`) consente di
//!   annullare subito una ricerca superata o alla chiusura senza mai bloccare e
//!   senza rischi di use-after-free.

const std = @import("std");
const builtin = @import("builtin");
const zicro = @import("zicro");
const zrame = @import("zrame");
const paint = zicro.paint;
const LineEdit = zicro.line_edit.LineEdit;
const ui = @import("overlay_ui.zig");
const ui_theme = @import("ui_theme.zig");
const glyph = @import("glyph.zig");
const doc_search = @import("doc_search.zig");
const text_render = @import("text_render.zig");
const table_render = @import("table_render.zig");
const md_layout = @import("md_layout.zig");
const compose = @import("compose.zig");
const aspect_fit = @import("aspect_fit.zig");
const scheduler = @import("scheduler.zig");
const clipboard = @import("clipboard.zig");
const decoder_mod = @import("decoder.zig");
const gui_state_mod = @import("gui_state.zig");
const nav = @import("nav.zig");
const input = @import("input.zig");
const i18n = @import("i18n.zig");
const GuiAppState = gui_state_mod.GuiAppState;

pub const max_matches: usize = doc_search.default_max_matches;

/// Token di annullamento condiviso tra `State` (thread UI / nav / worker) e il
/// `SearchJob` in esecuzione sullo scheduler. Refcount iniziale = 2 (uno per
/// `State`, uno per il job): chi azzera il contatore lo libera.
pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(2),

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    pub fn release(self: *CancelToken, gpa: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            gpa.destroy(self);
        }
    }
};

/// Cache del fotogramma rasterizzato della barra: evita di rivalutare i 3
/// rettangoli arrotondati SDF + icone + glifi su ogni frame di scorrimento
/// quando testo, contatore e larghezza della barra non sono cambiati.
pub const BarCache = struct {
    rgba: []align(4) u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    key: u64 = 0,
    valid: bool = false,

    pub fn deinit(self: *BarCache, gpa: std.mem.Allocator) void {
        gpa.free(self.rgba);
        self.* = .{};
    }
};

/// Stato della barra di ricerca dentro `GuiAppState.Shared` (protetto da
/// `shared.mutex`).
pub const State = struct {
    open: bool = false,
    /// Evita che l'eventuale evento testo associato a `Ctrl+F` entri nel campo.
    swallow_text: bool = false,
    /// Query modificabile: riusa `zicro.line_edit.LineEdit` (come `yt_search`).
    /// Sopravvive alla chiusura della barra e al cambio file, così riaprendola
    /// si ritrova l'ultima ricerca già selezionata.
    query: LineEdit(256) = .{},
    /// Contatore di generazione (latest-wins): ogni nuova query, cambio file,
    /// chiusura o troncamento `-f` lo incrementa, scartando i risultati vecchi.
    gen: u64 = 0,
    searching: bool = false,
    /// Risultati della ricerca corrente (offset nel contenuto, invarianti a
    /// zoom/ridimensionamento). Per `.pdf` lo slice punta a `pdf_buf.items`.
    results: doc_search.Results = .none,
    /// Buffer dinamici per i risultati incrementali della ricerca PDF pagina per
    /// pagina (posseduti da `State`, liberati con `state.gpa`).
    pdf_buf: std.ArrayList(doc_search.PdfMatch) = .empty,
    pdf_rects: std.ArrayList(doc_search.PdfRect) = .empty,
    /// Vero se la query è cambiata (o è stata chiesta una ricerca) durante un
    /// caricamento/salto pagina in corso: la ricerca partirà al commit (o al
    /// termine del caricamento se fallito/superato) senza mai andare persa.
    pending_restart: bool = false,
    /// Vero solo quando la ricerca per la generazione `gen` corrente è stata
    /// davvero completata: impedisce di mostrare «nessun risultato» prima che
    /// la ricerca sulla query attuale sia terminata.
    search_done: bool = false,
    /// Vero se il backend PDF corrente non supporta la ricerca testuale (es.
    /// simboli assenti nella libreria di sistema).
    pdf_unsupported: bool = false,
    /// Vero se una ricerca PDF è stata chiesta mentre era a schermo il tier
    /// coarse (`total_pages == 0`): riparte appena `commitInstallLocked`
    /// installa il tier full dello stesso documento.
    pdf_waiting_full: bool = false,
    capped: bool = false,
    active: usize = 0,
    active_valid: bool = false,
    /// Richiede al render worker di portare in vista il match attivo appena
    /// `text_doc` è pronto (es. dopo nuova ricerca, Invio, zoom o resize).
    scroll_pending: bool = false,
    /// Lunghezza del testo `.text` già scansionata (per la coda incrementale `-f`).
    scanned_len: usize = 0,
    /// Token del job di ricerca attualmente in corso, se presente.
    active_cancel: ?*CancelToken = null,
    /// Cache della pillola rasterizzata (liberata in `deinit`).
    cache: BarCache = .{},
    /// Geometria effettiva dell'ultimo disegno (anche quando spostata sotto il
    /// match attivo) per hit-test del mouse e posizionamento del cursore.
    last_rect: doc_search.BarRect = .{},
    field_fw: i32 = 0,
    field_in_x0: i32 = 0,
    text_shift: i32 = 0,
    char_xs: [257]i32 = @splat(0),
    char_bytes: [257]u16 = @splat(0),
    char_count: u16 = 0,
    /// Stato trascinamento / doppio clic del mouse iniziato dentro la barra.
    dragging: bool = false,
    drag_in_field: bool = false,
    drag_anchor: usize = 0,
    last_click_ms: i64 = -1000,
    last_click_x: f32 = 0,
};

pub const QueryOp = union(enum) {
    insert: []const u8,
    backspace: bool,
    delete: bool,
    left: struct { word: bool = false, extend: bool = false },
    right: struct { word: bool = false, extend: bool = false },
    home: bool,
    end: bool,
    select_all,
    cut,
};

pub const ActivePolicy = enum {
    /// Sceglie il primo match a partire dal viewport corrente e scorre se serve.
    from_viewport,
    /// Mantiene `active` (se ancora valido) senza saltare lo scroll (`-f`).
    preserve,
};

/// Contenuto corrente ricercabile: testo, codice, Markdown, CSV, workbook e PDF
/// (su macOS CoreGraphics non ha ricerca testuale, quindi i PDF restano esclusi).
/// Con `shared.mutex` acquisito.
pub fn isSearchableLocked(state: *const GuiAppState) bool {
    if (state.shared.loading) return false;
    if (state.shared.is_text) {
        return switch (state.shared.decoded) {
            .text, .text_partial, .markdown, .csv, .workbook => true,
            else => false,
        };
    }
    if (state.shared.decoded == .image and gui_state_mod.isPdfPath(state.shared.current_file_path)) {
        if (comptime builtin.os.tag == .macos) return false;
        return true;
    }
    return false;
}

/// Libera `s.results` in sicurezza tenendo conto che `.pdf` è una vista di
/// `s.pdf_buf.items`. Se `free_pdf_buf` è vero libera anche la capacità di `pdf_buf`.
fn clearResultsLocked(s: *State, gpa: std.mem.Allocator, free_pdf_buf: bool) void {
    if (s.results == .pdf) {
        s.results = .none;
    } else {
        s.results.deinit(gpa);
    }
    if (free_pdf_buf) {
        s.pdf_buf.deinit(gpa);
        s.pdf_buf = .empty;
        s.pdf_rects.deinit(gpa);
        s.pdf_rects = .empty;
    } else {
        s.pdf_buf.clearRetainingCapacity();
        s.pdf_rects.clearRetainingCapacity();
    }
}

/// Annulla l'eventuale ricerca in corso senza bloccare. Con `shared.mutex` acquisito.
pub fn cancelActiveLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    if (s.active_cancel) |tok| {
        tok.cancel();
        tok.release(state.gpa);
        s.active_cancel = null;
    }
    s.searching = false;
}

/// Rilascia le risorse della barra allo shutdown. Da chiamare dopo aver
/// fermato o prima di fermare lo scheduler (annulla subito eventuali job attivi).
pub fn deinit(state: *GuiAppState) void {
    state.shared.mutex.lockUncancelable(state.io);
    const s = &state.shared.search;
    s.gen +%= 1;
    cancelActiveLocked(state);
    clearResultsLocked(s, state.gpa, true);
    s.cache.deinit(state.gpa);
    s.open = false;
    s.pending_restart = false;
    s.search_done = false;
    s.pdf_unsupported = false;
    s.pdf_waiting_full = false;
    s.active_valid = false;
    s.scroll_pending = false;
    state.shared.mutex.unlock(state.io);
}

/// Chiude la barra e svuota i risultati, conservando `query` per la prossima
/// apertura. Con `shared.mutex` acquisito.
pub fn closeLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    s.gen +%= 1;
    cancelActiveLocked(state);
    clearResultsLocked(s, state.gpa, true);
    s.cache.deinit(state.gpa);
    s.open = false;
    s.swallow_text = false;
    s.pending_restart = false;
    s.search_done = false;
    s.pdf_unsupported = false;
    s.pdf_waiting_full = false;
    s.capped = false;
    s.active = 0;
    s.active_valid = false;
    s.scroll_pending = false;
    s.scanned_len = 0;
    s.last_rect = .{};
    s.dragging = false;
    s.drag_in_field = false;
    state.shared.file_changed = true;
}

/// Svuota i risultati e annulla l'eventuale ricerca in corso lasciando la barra
/// aperta e la query intatta (usata sul cambio foglio nello stesso workbook).
/// Con `shared.mutex` acquisito.
pub fn resetResultsKeepOpenLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    s.gen +%= 1;
    cancelActiveLocked(state);
    clearResultsLocked(s, state.gpa, false);
    s.pending_restart = s.query.len > 0;
    s.search_done = false;
    s.searching = s.query.len > 0;
    s.pdf_unsupported = false;
    s.pdf_waiting_full = false;
    s.capped = false;
    s.active = 0;
    s.active_valid = false;
    s.scroll_pending = false;
    s.scanned_len = 0;
    state.shared.file_changed = true;
}

/// Chiamata quando `loading` torna `false` senza installare un file diverso
/// (es. caricamento fallito in `prepareFileInstall`): se c'era una ricerca in
/// attesa sulla query corrente la avvia subito. Con `shared.mutex` acquisito.
pub fn onLoadClearedLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    if (!s.open or !s.pending_restart or state.shared.loading) return;
    startSearchLocked(state, .from_viewport);
}

/// Chiamata da `nav.clearOutgoingContentLocked` al cambio file: chiude la
/// barra e scarta i risultati del file precedente, conservando `query`.
/// Con `shared.mutex` acquisito.
pub fn onContentReplacedLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    if (!s.open and s.results.len() == 0 and s.active_cancel == null) return;
    closeLocked(state);
}

/// Apre la barra (`Ctrl+F` / `⌘F`). Se è già aperta seleziona tutto il campo;
/// se viene riaperta con una query precedente la seleziona e riavvia subito la
/// ricerca sul documento corrente. Con `shared.mutex` acquisito.
pub fn openLocked(state: *GuiAppState) void {
    if (!isSearchableLocked(state)) return;
    const s = &state.shared.search;
    const was_open = s.open;
    s.open = true;
    s.swallow_text = true;
    s.query.selectAll();
    state.shared.file_changed = true;
    if (!was_open and s.query.len > 0) {
        startSearchLocked(state, .from_viewport);
    }
}

/// Applica un'operazione di modifica/movimento al campo di ricerca. Se il testo
/// cambia riavvia subito la ricerca (cancellando la precedente). Con `shared.mutex`.
pub fn editQueryLocked(state: *GuiAppState, op: QueryOp) void {
    const s = &state.shared.search;
    if (!s.open) return;
    var before: [256]u8 = undefined;
    const before_len = s.query.len;
    @memcpy(before[0..before_len], s.query.text());
    switch (op) {
        .insert => |t| s.query.insert(t),
        .backspace => |w| s.query.backspace(w),
        .delete => |w| s.query.delete(w),
        .left => |m| s.query.left(m.word, m.extend),
        .right => |m| s.query.right(m.word, m.extend),
        .home => |e| s.query.home(e),
        .end => |e| s.query.end(e),
        .select_all => s.query.selectAll(),
        .cut => {
            const sel = s.query.selectedText();
            if (sel.len == 0) return;
            copyTextAsync(state, sel);
            _ = s.query.deleteSelection();
        },
    }
    state.shared.file_changed = true;
    if (!std.mem.eql(u8, before[0..before_len], s.query.text())) {
        startSearchLocked(state, .from_viewport);
    }
}

fn copyTextAsync(state: *GuiAppState, txt: []const u8) void {
    const dup = state.gpa.dupe(u8, txt) catch return;
    const t = std.Thread.spawn(.{}, copyWorker, .{ state, dup }) catch {
        state.gpa.free(dup);
        return;
    };
    t.detach();
}

fn copyWorker(state: *GuiAppState, txt: []u8) void {
    clipboard.copy(txt);
    state.gpa.free(txt);
}

/// Ctrl+V a barra aperta: incolla dagli appunti su un thread separato.
/// Con `shared.mutex` acquisito.
pub fn startPasteLocked(state: *GuiAppState) void {
    const t = std.Thread.spawn(.{}, pasteWorker, .{state}) catch return;
    t.detach();
}

fn pasteWorker(state: *GuiAppState) void {
    const raw: []u8 = if (comptime builtin.os.tag == .windows)
        clipboard.pasteAlloc(state.gpa) orelse return
    else raw: {
        var res = decoder_mod.runCaptureTimeout(state.gpa, clipboard.paste_argv, 2_000) catch return;
        defer res.deinit(state.gpa);
        if (res.exit_code != 0 or res.stdout.len == 0) return;
        break :raw state.gpa.dupe(u8, res.stdout) catch return;
    };
    defer state.gpa.free(raw);

    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(state.gpa);
    for (raw) |ch| {
        if (ch == '\n' or ch == '\r' or ch == '\t') {
            clean.append(state.gpa, ' ') catch return;
        } else if (ch >= 0x20) {
            clean.append(state.gpa, ch) catch return;
        }
    }
    if (clean.items.len == 0) return;

    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    if (!state.shared.search.open) return;
    editQueryLocked(state, .{ .insert = clean.items });
}

/// Invio (`delta = 1`) o Maiusc+Invio (`delta = -1`): avanza o arretra con
/// wrap-around e chiede di portare il match attivo nel viewport.
/// Per i PDF, se il nuovo match attivo cade su un'altra pagina restituisce il
/// percorso `<clean>#<page>` (allocato con `state.gpa`, il chiamante chiama
/// `nav.postLoad` FUORI da `shared.mutex` e lo libera); altrimenti `null`.
/// Con `shared.mutex` acquisito.
pub fn stepLocked(state: *GuiAppState, delta: i32) ?[]u8 {
    const s = &state.shared.search;
    if (!s.open) return null;
    const total = s.results.len();
    if (total == 0) {
        // Se la ricerca era vuota ma c'è una query non ancora cercata (e non è
        // già in attesa di un caricamento in corso), avviala.
        if (s.query.len > 0 and !s.searching and !s.pending_restart) startSearchLocked(state, .from_viewport);
        return null;
    }
    if (!s.active_valid or s.active >= total) {
        s.active = if (delta < 0) total - 1 else 0;
        s.active_valid = true;
    } else if (delta > 0) {
        s.active = (s.active + 1) % total;
    } else if (delta < 0) {
        s.active = if (s.active == 0) total - 1 else s.active - 1;
    }
    s.scroll_pending = true;
    state.shared.file_changed = true;

    if (s.results == .pdf and s.active < s.results.pdf.matches.len) {
        const want_page = s.results.pdf.matches[s.active].page;
        const cur_target = decoder_mod.DocTarget.parse(state.shared.current_file_path);
        const cur_page: u32 = @intCast(cur_target.pageNumber());
        // Anche con `want_page == cur_page`, se `loading` è vero stavamo
        // saltando a un'altra pagina: postare `want_page` annulla il salto.
        if ((want_page != cur_page or state.shared.loading) and cur_target.path.len > 0) {
            return gui_state_mod.pdfPagePath(state.gpa, cur_target.path, want_page) catch null;
        }
    }
    return null;
}

/// Chiamata da `followPoll` quando il file `-f` è stato troncato/ruotato:
/// ricomincia la ricerca da capo se la barra è aperta. Con `shared.mutex`.
pub fn onFollowResetLocked(state: *GuiAppState) void {
    if (!state.shared.search.open) return;
    startSearchLocked(state, .from_viewport);
}

/// Chiamata da `followPoll` quando il file `-f` è cresciuto di nuovi byte:
/// se la ricerca precedente è già completata, cerca SOLO nella coda nuova (con
/// margine di sovrapposizione) senza far saltare il match attivo. Con `shared.mutex`.
pub fn onFollowAppendLocked(state: *GuiAppState, old_len: usize) void {
    const s = &state.shared.search;
    if (!s.open or s.query.len == 0) return;
    if (state.shared.decoded != .text) return;
    if (s.capped) return;
    // Se una ricerca completa era ancora in corso o non abbiamo uno stato `.text`
    // coerente, rilancia da capo preservando l'indice attivo se possibile.
    if (s.results != .text or s.scanned_len == 0 or s.scanned_len > old_len) {
        startSearchLocked(state, .preserve);
        return;
    }
    startTailSearchLocked(state);
}

// ── Worker asincrono sullo scheduler globale ─────────────────────────────────

const JobSource = union(enum) {
    text_full: []const u8,
    text_tail: struct {
        text: []const u8,
        old_len: usize,
        prev_last_end: u32,
        existing_count: usize,
    },
    markdown: []const u8,
    table: decoder_mod.CsvData,
};

const SearchJob = struct {
    task: scheduler.Task = .{
        .run_fn = run,
        .on_done = onDone,
        .priority = .interactive,
    },
    state: *GuiAppState,
    gen: u64,
    policy: ActivePolicy,
    source: JobSource,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,
    cancel: *CancelToken,
    pinned: bool = true,

    fn query(self: *const SearchJob) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    fn run(t: *scheduler.Task) void {
        const job: *SearchJob = @fieldParentPtr("task", t);
        const state = job.state;
        const gpa = state.gpa;
        const q = job.query();

        if (job.cancel.cancelled.load(.acquire)) {
            releasePin(job);
            return;
        }

        switch (job.source) {
            .text_full => |txt| {
                const outcome = doc_search.searchText(gpa, txt, q, max_matches, &job.cancel.cancelled) catch {
                    finishErr(job);
                    return;
                };
                commitFullResult(job, outcome, txt.len);
            },
            .text_tail => |tail| {
                var extra: std.ArrayList(doc_search.TextMatch) = .empty;
                errdefer extra.deinit(gpa);
                const tail_res = doc_search.searchTextTail(
                    gpa,
                    tail.text,
                    tail.old_len,
                    tail.prev_last_end,
                    q,
                    max_matches -| tail.existing_count,
                    &extra,
                    &job.cancel.cancelled,
                ) catch {
                    extra.deinit(gpa);
                    finishErr(job);
                    return;
                };
                commitTailResult(job, &extra, tail.text.len, tail_res.capped, tail_res.cancelled);
            },
            .markdown => |src| {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                const blocks = md_layout.parse(arena.allocator(), src) catch {
                    finishErr(job);
                    return;
                };
                if (job.cancel.cancelled.load(.acquire)) {
                    releasePin(job);
                    return;
                }
                const outcome = doc_search.searchMarkdown(gpa, blocks, q, max_matches, &job.cancel.cancelled) catch {
                    finishErr(job);
                    return;
                };
                commitFullResult(job, outcome, 0);
            },
            .table => |csv| {
                const outcome = doc_search.searchTable(gpa, csv, q, max_matches, &job.cancel.cancelled) catch {
                    finishErr(job);
                    return;
                };
                commitFullResult(job, outcome, 0);
            },
        }
    }

    fn onDone(t: *scheduler.Task) void {
        const job: *SearchJob = @fieldParentPtr("task", t);
        const gpa = job.state.gpa;
        // Se il task è stato svuotato dallo shutdown senza eseguire `run`,
        // rilascia comunque il pin così `decoded_pin_count` resta coerente.
        if (job.pinned) releasePin(job);
        job.cancel.release(gpa);
        gpa.destroy(job);
    }
};

fn releasePin(job: *SearchJob) void {
    if (!job.pinned) return;
    const state = job.state;
    var retired: std.ArrayList(decoder_mod.Decoded) = .empty;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        retired = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
        job.pinned = false;
    }
    gui_state_mod.freeRetiredDecoded(state.gpa, &retired);
}

fn finishErr(job: *SearchJob) void {
    const state = job.state;
    var retired: std.ArrayList(decoder_mod.Decoded) = .empty;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const s = &state.shared.search;
        if (job.gen == s.gen) {
            s.searching = false;
            if (s.active_cancel == job.cancel) {
                job.cancel.release(state.gpa);
                s.active_cancel = null;
            }
            state.shared.file_changed = true;
        }
        if (job.pinned) {
            retired = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
            job.pinned = false;
        }
    }
    gui_state_mod.freeRetiredDecoded(state.gpa, &retired);
}

fn commitFullResult(job: *SearchJob, outcome_in: doc_search.SearchOutcome, scanned_len: usize) void {
    var outcome = outcome_in;
    const state = job.state;
    var old_results: doc_search.Results = .none;
    var retired: std.ArrayList(decoder_mod.Decoded) = .empty;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const s = &state.shared.search;
        if (job.pinned) {
            retired = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
            job.pinned = false;
        }
        if (job.gen == s.gen and !outcome.cancelled) {
            if (s.results != .pdf) old_results = s.results;
            s.pdf_buf.clearRetainingCapacity();
            s.pdf_rects.clearRetainingCapacity();
            s.results = outcome.results;
            outcome.results = .none;
            s.capped = outcome.capped;
            s.searching = false;
            s.search_done = true;
            s.scanned_len = scanned_len;
            if (s.active_cancel == job.cancel) {
                job.cancel.release(state.gpa);
                s.active_cancel = null;
            }
            const total = s.results.len();
            if (total == 0) {
                s.active = 0;
                s.active_valid = false;
                s.scroll_pending = false;
            } else if (job.policy == .preserve and s.active_valid and s.active < total) {
                // Conserva il match attivo corrente senza saltare.
            } else {
                const off_y: u32 = @intFromFloat(@max(state.shared.scroll_y, 0));
                const header_band: u32 = if (state.shared.is_table) blk: {
                    const m = state.shared.text_metrics;
                    const hb = m.pad_y + m.line_h;
                    break :blk if (hb > 0) @intCast(hb) else 0;
                } else 0;
                s.active = if (state.shared.text_doc) |*dl|
                    text_render.firstVisibleMatchIndex(dl, s.results, off_y, header_band)
                else
                    0;
                s.active_valid = true;
                s.scroll_pending = true;
            }
            state.shared.file_changed = true;
        }
    }
    // Libera vecchi risultati / risultati scartati / decoded ritirati FUORI dal lock.
    outcome.deinit(state.gpa);
    old_results.deinit(state.gpa);
    gui_state_mod.freeRetiredDecoded(state.gpa, &retired);
}

fn commitTailResult(job: *SearchJob, extra: *std.ArrayList(doc_search.TextMatch), new_len: usize, tail_capped: bool, cancelled: bool) void {
    const state = job.state;
    const gpa = state.gpa;
    var retired: std.ArrayList(decoder_mod.Decoded) = .empty;
    var old_slice: ?[]doc_search.TextMatch = null;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const s = &state.shared.search;
        if (job.pinned) {
            retired = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
            job.pinned = false;
        }
        if (job.gen == s.gen and !cancelled and s.results == .text) {
            s.searching = false;
            s.search_done = true;
            if (s.active_cancel == job.cancel) {
                job.cancel.release(gpa);
                s.active_cancel = null;
            }
            if (extra.items.len > 0) {
                const cur = s.results.text;
                const total = @min(cur.len + extra.items.len, max_matches);
                const take = total - cur.len;
                if (gpa.alloc(doc_search.TextMatch, total)) |buf| {
                    @memcpy(buf[0..cur.len], cur);
                    @memcpy(buf[cur.len..][0..take], extra.items[0..take]);
                    old_slice = cur;
                    s.results = .{ .text = buf };
                    if (!s.active_valid and buf.len > 0) {
                        s.active = 0;
                        s.active_valid = true;
                    }
                } else |_| {}
            }
            s.scanned_len = new_len;
            if (tail_capped or s.results.len() >= max_matches) s.capped = true;
            state.shared.file_changed = true;
        }
    }
    if (old_slice) |sl| gpa.free(sl);
    extra.deinit(gpa);
    gui_state_mod.freeRetiredDecoded(gpa, &retired);
}

/// Worker PDF a priorità `.background`: scandisce UNA pagina alla volta
/// partendo dalla pagina corrente in avanti (con wrap-around alla 1), rilasciando
/// il lease `DocCache` dopo ogni pagina e cedendo subito lo scheduler se arriva
/// lavoro interattivo (es. cambio pagina). I risultati vengono pubblicati
/// incrementalmente così il contatore cresce in tempo reale.
const PdfSearchJob = struct {
    task: scheduler.Task = .{
        .run_fn = run,
        .on_done = onDone,
        .priority = .background,
    },
    state: *GuiAppState,
    gen: u64,
    clean_path: []u8,
    total_pages: u32,
    start_page: u32,
    next_step: u32 = 0,
    expected_nav_gen: u32,
    case_sensitive: bool,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,
    cancel: *CancelToken,
    resubmit: bool = false,

    fn query(self: *const PdfSearchJob) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    fn run(t: *scheduler.Task) void {
        const job: *PdfSearchJob = @fieldParentPtr("task", t);
        const state = job.state;
        const gpa = state.gpa;
        job.resubmit = false;

        if (job.cancel.cancelled.load(.acquire)) return;

        // Se è in corso un decode interattivo (es. giro pagina PDF dell'utente),
        // non competiamo col lease/CPU: cediamo subito e riprendiamo dopo una
        // breve pausa cooperativa.
        if (scheduler.foregroundActive()) {
            state.io.sleep(.fromMilliseconds(15), .awake) catch {};
            if (!job.cancel.cancelled.load(.acquire)) job.resubmit = true;
            return;
        }

        // Lavora al più una pagina (o fino a 4 se nessuno sta contendendo lo
        // scheduler), rilasciando comunque il lease DocCache a ogni singola
        // pagina dentro `decoder_mod.searchPdfPage`.
        var batch_pages: u32 = 0;
        while (job.next_step < job.total_pages and batch_pages < 4) : (batch_pages += 1) {
            if (job.cancel.cancelled.load(.acquire)) return;
            if (batch_pages > 0 and (scheduler.foregroundActive() or scheduler.shouldYield(.background))) {
                job.resubmit = true;
                return;
            }

            const page = doc_search.pdfPageOrder(job.start_page, job.total_pages, job.next_step);
            var out = decoder_mod.searchPdfPage(job.clean_path, page, job.query(), job.case_sensitive, state.io, gpa);
            defer out.deinit(gpa);

            if (job.cancel.cancelled.load(.acquire)) return;

            switch (out) {
                .unsupported => {
                    state.shared.mutex.lockUncancelable(state.io);
                    const s = &state.shared.search;
                    if (job.gen == s.gen) {
                        s.pdf_unsupported = true;
                        s.searching = false;
                        if (s.active_cancel == job.cancel) {
                            job.cancel.release(gpa);
                            s.active_cancel = null;
                        }
                        state.shared.file_changed = true;
                    }
                    state.shared.mutex.unlock(state.io);
                    return;
                },
                .err => {
                    // PDF cifrato, corrotto o cancellato durante la ricerca: termina
                    // pulitamente senza crash né spam.
                    state.shared.mutex.lockUncancelable(state.io);
                    const s = &state.shared.search;
                    if (job.gen == s.gen) {
                        s.searching = false;
                        s.search_done = true;
                        if (s.active_cancel == job.cancel) {
                            job.cancel.release(gpa);
                            s.active_cancel = null;
                        }
                        state.shared.file_changed = true;
                    }
                    state.shared.mutex.unlock(state.io);
                    return;
                },
                .ok => |rects| {
                    var jump_path: ?[]u8 = null;
                    var hit_cap = false;
                    if (rects.len > 0) {
                        state.shared.mutex.lockUncancelable(state.io);
                        const s = &state.shared.search;
                        if (job.gen == s.gen) {
                            const was_empty = !s.active_valid;
                            hit_cap = doc_search.appendPdfPageRects(gpa, &s.pdf_buf, &s.pdf_rects, page, rects, max_matches) catch false;
                            if (hit_cap) s.capped = true;
                            s.results = .{ .pdf = .{ .matches = s.pdf_buf.items, .rects = s.pdf_rects.items } };
                            if (was_empty and s.pdf_buf.items.len > 0) {
                                s.active = 0;
                                s.active_valid = true;
                                s.scroll_pending = true;
                                const cur_target = decoder_mod.DocTarget.parse(state.shared.current_file_path);
                                const cur_page: u32 = @intCast(cur_target.pageNumber());
                                if (page != cur_page and cur_target.path.len > 0) {
                                    jump_path = gui_state_mod.pdfPagePath(gpa, cur_target.path, page) catch null;
                                }
                            }
                            state.shared.file_changed = true;
                        }
                        state.shared.mutex.unlock(state.io);
                    }
                    if (jump_path) |jp| {
                        defer gpa.free(jp);
                        // Il salto automatico non deve mai superare una navigazione
                        // dell'utente più recente: verifica `nav.gen` nella stessa
                        // sezione critica che accoda il caricamento.
                        _ = nav.enqueueLoadIfGen(state, jp, job.expected_nav_gen);
                    }
                    job.next_step += 1;
                    if (hit_cap) {
                        job.next_step = job.total_pages;
                        break;
                    }
                },
            }
        }

        if (job.next_step < job.total_pages and !job.cancel.cancelled.load(.acquire)) {
            job.resubmit = true;
            return;
        }

        // Scansione completata (o cap raggiunto).
        state.shared.mutex.lockUncancelable(state.io);
        const s = &state.shared.search;
        if (job.gen == s.gen) {
            s.searching = false;
            s.search_done = true;
            if (s.active_cancel == job.cancel) {
                job.cancel.release(gpa);
                s.active_cancel = null;
            }
            state.shared.file_changed = true;
        }
        state.shared.mutex.unlock(state.io);
    }

    fn onDone(t: *scheduler.Task) void {
        const job: *PdfSearchJob = @fieldParentPtr("task", t);
        const gpa = job.state.gpa;
        const want_resubmit = job.resubmit;
        job.resubmit = false;
        if (t.state == .done and want_resubmit and !job.cancel.cancelled.load(.acquire)) {
            if (scheduler.get()) |sch| {
                if (sch.submit(&job.task)) |_| return else |_| {}
            }
        }
        // Se la risottomissione fallisce (scheduler in chiusura o coda piena),
        // o il task è stato svuotato prima di completare, spegni sempre lo
        // spinner se siamo ancora la generazione attiva.
        if (want_resubmit or t.state != .done) {
            job.state.shared.mutex.lockUncancelable(job.state.io);
            const s = &job.state.shared.search;
            if (job.gen == s.gen) {
                s.searching = false;
                if (s.active_cancel == job.cancel) {
                    job.cancel.release(gpa);
                    s.active_cancel = null;
                }
                job.state.shared.file_changed = true;
            }
            job.state.shared.mutex.unlock(job.state.io);
        }
        gpa.free(job.clean_path);
        job.cancel.release(gpa);
        gpa.destroy(job);
    }
};

fn submitPdfJobLocked(state: *GuiAppState) void {
    const gpa = state.gpa;
    const s = &state.shared.search;
    const sch = scheduler.get() orelse return;
    if (state.shared.decoded != .image) return;
    const total = state.shared.decoded.image.total_pages;
    if (total == 0) {
        // Ancora sul tier coarse (`total_pages == 0`): tieni acceso lo spinner
        // e avvia la ricerca appena `commitInstallLocked` installa il tier full.
        clearResultsLocked(s, gpa, false);
        s.pdf_unsupported = false;
        s.pdf_waiting_full = true;
        s.pending_restart = true;
        s.search_done = false;
        s.searching = true;
        state.shared.file_changed = true;
        return;
    }
    s.pdf_waiting_full = false;

    const target = decoder_mod.DocTarget.parse(state.shared.current_file_path);
    if (target.path.len == 0) return;

    clearResultsLocked(s, gpa, false);
    s.results = .{ .pdf = .{ .matches = s.pdf_buf.items, .rects = s.pdf_rects.items } };
    s.pdf_unsupported = false;
    s.capped = false;
    s.active = 0;
    s.active_valid = false;
    s.scroll_pending = false;

    const clean_copy = gpa.dupe(u8, target.path) catch return;
    const tok = gpa.create(CancelToken) catch {
        gpa.free(clean_copy);
        return;
    };
    tok.* = .{};
    const job = gpa.create(PdfSearchJob) catch {
        gpa.free(clean_copy);
        gpa.destroy(tok);
        return;
    };
    const cq = doc_search.CompiledQuery.compile(s.query.text());
    job.* = .{
        .state = state,
        .gen = s.gen,
        .clean_path = clean_copy,
        .total_pages = total,
        .start_page = @intCast(std.math.clamp(target.pageNumber(), 1, total)),
        .expected_nav_gen = nav.currentGenLocked(state),
        .case_sensitive = cq.case_sensitive,
        .query_len = s.query.len,
        .cancel = tok,
    };
    @memcpy(job.query_buf[0..s.query.len], s.query.text());

    s.active_cancel = tok;
    s.searching = true;
    state.shared.file_changed = true;

    sch.submit(&job.task) catch {
        s.active_cancel = null;
        s.searching = false;
        gpa.free(clean_copy);
        gpa.destroy(tok);
        gpa.destroy(job);
    };
}

/// Avvia una ricerca completa sul contenuto corrente. Con `shared.mutex` acquisito.
pub fn startSearchLocked(state: *GuiAppState, policy: ActivePolicy) void {
    const s = &state.shared.search;
    s.gen +%= 1;
    cancelActiveLocked(state);
    s.scanned_len = 0;
    s.pdf_unsupported = false;
    s.pdf_waiting_full = false;
    s.search_done = false;

    if (s.query.len == 0) {
        s.pending_restart = false;
        clearResultsLocked(s, state.gpa, false);
        s.capped = false;
        s.active = 0;
        s.active_valid = false;
        s.scroll_pending = false;
        state.shared.file_changed = true;
        return;
    }

    // Caricamento in corso (salto pagina PDF, cambio foglio .xlsx, ecc.): la
    // query nuova non va mai persa né marcata «nessun risultato». Resta in
    // attesa e parte automaticamente al commit (o al termine del caricamento).
    if (state.shared.loading) {
        clearResultsLocked(s, state.gpa, false);
        s.pending_restart = true;
        s.searching = true;
        s.capped = false;
        s.active = 0;
        s.active_valid = false;
        s.scroll_pending = false;
        state.shared.file_changed = true;
        return;
    }

    s.pending_restart = false;
    if (!isSearchableLocked(state)) {
        clearResultsLocked(s, state.gpa, false);
        s.capped = false;
        s.active = 0;
        s.active_valid = false;
        s.scroll_pending = false;
        state.shared.file_changed = true;
        return;
    }

    if (state.shared.decoded == .image and gui_state_mod.isPdfPath(state.shared.current_file_path)) {
        submitPdfJobLocked(state);
        return;
    }

    const src: JobSource = switch (state.shared.decoded) {
        .text => |t| .{ .text_full = t },
        .text_partial => |t| .{ .text_full = t.content },
        .markdown => |m| .{ .markdown = m.content },
        .csv => |c| .{ .table = c },
        .workbook => |w| .{ .table = w.activeCsv() },
        else => return,
    };

    submitJobLocked(state, src, policy);
}

/// Avvia una ricerca incrementale sulla coda di un file `-f`. Con `shared.mutex`.
fn startTailSearchLocked(state: *GuiAppState) void {
    const s = &state.shared.search;
    if (state.shared.decoded != .text or s.results != .text) return;
    s.gen +%= 1;
    cancelActiveLocked(state);

    const existing = s.results.text;
    const prev_last_end: u32 = if (existing.len > 0) existing[existing.len - 1].end else 0;
    const src: JobSource = .{
        .text_tail = .{
            .text = state.shared.decoded.text,
            .old_len = s.scanned_len,
            .prev_last_end = prev_last_end,
            .existing_count = existing.len,
        },
    };
    submitJobLocked(state, src, .preserve);
}

fn submitJobLocked(state: *GuiAppState, src: JobSource, policy: ActivePolicy) void {
    const gpa = state.gpa;
    const s = &state.shared.search;
    const sch = scheduler.get() orelse return;

    const tok = gpa.create(CancelToken) catch return;
    tok.* = .{};
    const job = gpa.create(SearchJob) catch {
        gpa.destroy(tok);
        return;
    };
    job.* = .{
        .state = state,
        .gen = s.gen,
        .policy = policy,
        .source = src,
        .query_len = s.query.len,
        .cancel = tok,
        .pinned = true,
    };
    @memcpy(job.query_buf[0..s.query.len], s.query.text());

    gui_state_mod.pinDecodedLocked(state);
    s.active_cancel = tok;
    s.searching = true;
    state.shared.file_changed = true;

    sch.submit(&job.task) catch {
        // Scheduler in chiusura o saturo: ripristina stato e pin senza leak.
        _ = gui_state_mod.unpinDecodedTakeRetiredLocked(state);
        s.active_cancel = null;
        s.searching = false;
        gpa.destroy(tok);
        gpa.destroy(job);
    };
}

// ── Geometria barra e scorrimento verso il match attivo ──────────────────────

pub const bar_h: i32 = doc_search.bar_h;
pub const bar_margin: i32 = doc_search.bar_margin;

/// Gestione mouse della barra di ricerca: consuma clic, doppio clic e
/// trascinamento nel proprio rettangolo (anche quando è spostata sotto il match
/// attivo) senza toccare la selezione del documento. Un clic nel campo posiziona
/// il cursore; un trascinamento seleziona nel campo; il doppio clic seleziona
/// tutta la query. La rotella continua a scorrere il documento e il tasto destro
/// resta «sposta finestra».
pub fn handleMouse(state: *GuiAppState, event: zrame.MouseEvent) bool {
    if (event.kind == .scroll) return false;
    if ((event.kind == .press or event.kind == .release) and event.button != 0x110) return false;

    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const s = &state.shared.search;
    if (!s.open or state.shared.fx.isActive() or state.shared.yt.isActive()) {
        s.dragging = false;
        s.drag_in_field = false;
        return false;
    }

    switch (event.kind) {
        .press => {
            const mx = state.last_x;
            const my = state.last_y;
            if (!s.last_rect.hit(mx, my)) return false;
            state.shared.ui_idle_s = 0;
            state.shared.file_changed = true;
            const fx0: f32 = @floatFromInt(s.last_rect.x + 6);
            const fx1: f32 = @floatFromInt(s.last_rect.x + 6 + s.field_fw);
            const in_field = s.field_fw > 0 and mx >= fx0 and mx < fx1;
            if (in_field) {
                const now = zicro.widget.nowMs();
                const near = @abs(mx - s.last_click_x) < 6.0;
                const dbl = (now - s.last_click_ms) < 350 and near;
                s.last_click_ms = now;
                s.last_click_x = mx;
                if (dbl) {
                    s.query.selectAll();
                    s.dragging = true;
                    s.drag_in_field = false;
                } else {
                    const pos = @min(
                        doc_search.cursorByteAtX(
                            s.field_in_x0,
                            s.text_shift,
                            s.char_xs[0..s.char_count],
                            s.char_bytes[0..s.char_count],
                            mx,
                        ),
                        s.query.len,
                    );
                    if (state.shift_down) {
                        if (s.query.anchor == null) s.query.anchor = s.query.cursor;
                        s.query.cursor = pos;
                        s.drag_anchor = s.query.anchor.?;
                    } else {
                        s.query.anchor = null;
                        s.query.cursor = pos;
                        s.drag_anchor = pos;
                    }
                    s.dragging = true;
                    s.drag_in_field = true;
                }
            } else {
                s.dragging = true;
                s.drag_in_field = false;
            }
            return true;
        },
        .motion => {
            if (!s.dragging) return false;
            state.last_x = event.x;
            state.last_y = event.y;
            if (s.drag_in_field) {
                const pos = @min(
                    doc_search.cursorByteAtX(
                        s.field_in_x0,
                        s.text_shift,
                        s.char_xs[0..s.char_count],
                        s.char_bytes[0..s.char_count],
                        event.x,
                    ),
                    s.query.len,
                );
                s.query.anchor = if (pos == s.drag_anchor) null else s.drag_anchor;
                s.query.cursor = pos;
                state.shared.file_changed = true;
            }
            return true;
        },
        .release => {
            // Consuma il rilascio SOLO se la pressione era iniziata sulla barra:
            // un trascinamento iniziato altrove (scrollbar, selezione testo) che
            // termina sopra la barra deve arrivare a `input.zig` per rilasciarsi.
            if (s.dragging) {
                s.dragging = false;
                s.drag_in_field = false;
                return true;
            }
            return false;
        },
        .leave => {
            s.dragging = false;
            s.drag_in_field = false;
            return false;
        },
        .scroll => return false,
    }
}

/// Rettangolo logico del match attivo sul layout corrente, se risolvibile.
/// Con `shared.mutex` acquisito.
pub fn activeMatchRectLocked(state: *const GuiAppState) ?doc_search.MatchRect {
    const s = &state.shared.search;
    if (!s.open or !s.active_valid) return null;
    const dl = &(state.shared.text_doc orelse return null);
    switch (s.results) {
        .none => return null,
        .text => |ms| {
            const txt = state.shared.decoded.textSlice() orelse return null;
            if (s.active >= ms.len) return null;
            return text_render.textMatchRect(dl, txt, ms[s.active]);
        },
        .markdown => |ms| {
            if (s.active >= ms.len) return null;
            return text_render.mdMatchRect(dl, ms[s.active]);
        },
        .table => |ms| {
            if (s.active >= ms.len) return null;
            const tl = &(dl.table orelse return null);
            return table_render.matchRect(tl, ms[s.active]);
        },
        .pdf => return null,
    }
}

/// Porta in vista il match attivo di un PDF aggiustando `pan_x`/`pan_y` SOLO se
/// il rettangolo del match è fuori dal viewport (o coperto dalla barra).
/// Chiamata dal render worker nel ramo immagine/PDF prima di `composeFrame`.
/// Con `shared.mutex` acquisito.
pub fn scrollToActivePdfLocked(state: *GuiAppState, cur_w: u32, cur_h: u32, vz: f32) void {
    const s = &state.shared.search;
    if (!s.scroll_pending or s.results != .pdf or !s.active_valid) return;
    if (s.active >= s.results.pdf.matches.len) {
        s.scroll_pending = false;
        return;
    }
    const m = s.results.pdf.matches[s.active];
    const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(state.shared.current_file_path).pageNumber());
    if (m.page != cur_page) return; // la pagina del match sta ancora caricando
    s.scroll_pending = false;

    const sw = state.shared.static_w;
    const sh = state.shared.static_h;
    if (sw == 0 or sh == 0) return;
    const sr = doc_search.pdfMatchScreenRect(m, s.results.pdf.rects, cur_w, cur_h, sw, sh, state.shared.rotation, vz, state.shared.pan_x, state.shared.pan_y) orelse return;
    const wf: f32 = @floatFromInt(cur_w);
    const hf: f32 = @floatFromInt(cur_h);
    const pad_x: f32 = @min(36.0, wf * 0.15);
    const top_pad: f32 = @min(@as(f32, @floatFromInt(bar_margin + bar_h + 14)), hf * 0.40);
    const bot_pad: f32 = @min(36.0, hf * 0.25);

    if (sr.x0 < pad_x or sr.x1 > wf - pad_x) {
        const cx = (sr.x0 + sr.x1) * 0.5;
        state.shared.pan_x += (wf * 0.5) - cx;
    }
    if (sr.y0 < top_pad or sr.y1 > hf - bot_pad) {
        const cy = (sr.y0 + sr.y1) * 0.5;
        state.shared.pan_y += (hf * 0.45) - cy;
    }
    const dims = compose.rotatedDims(sw, sh, state.shared.rotation);
    input.clampImagePan(&state.shared.pan_x, &state.shared.pan_y, vz, cur_w, cur_h, dims[0], dims[1]);
}

/// Porta in vista il match attivo (verticale + orizzontale per CSV/tabelle)
/// SOLO se non è già visibile con margine sufficiente e libero dalla barra.
/// Chiamata dal render worker prima della pittura. Con `shared.mutex` acquisito.
pub fn scrollToActiveLocked(state: *GuiAppState, cur_w: u32, cur_h: u32) bool {
    const s = &state.shared.search;
    if (!s.scroll_pending) return false;
    if (state.shared.text_doc == null) return false;
    s.scroll_pending = false;

    const r = activeMatchRectLocked(state) orelse return false;
    const wf: f32 = @floatFromInt(cur_w);
    const hf: f32 = @floatFromInt(cur_h);
    const static_wf: f32 = @floatFromInt(state.shared.static_w);
    const static_hf: f32 = @floatFromInt(state.shared.static_h);
    const tab_h: f32 = @floatFromInt(state.shared.tab_bar.h);
    const header_band: f32 = if (state.shared.is_table) blk: {
        const m = state.shared.text_metrics;
        const hb = m.pad_y + m.line_h;
        break :blk if (hb > 0) @floatFromInt(hb) else 0;
    } else 0;

    // Margine superiore: almeno sotto la barra di ricerca (e sotto l'header tabella).
    const bar_clear: f32 = @floatFromInt(bar_margin + bar_h + 14);
    const top_pad: f32 = @min(@max(bar_clear, header_band + 14.0), hf * 0.45);
    const bot_pad: f32 = @min(36.0 + tab_h, hf * 0.35);

    var moved = false;

    // 1) Scroll verticale: muovi solo se il match è fuori dalla fascia visibile.
    const is_pinned_header = state.shared.is_table and s.results == .table and s.active < s.results.table.len and s.results.table[s.active].row == 0;
    if (!is_pinned_header and static_hf > hf) {
        const sy = state.shared.sc.offset[1];
        const vis_top = sy + top_pad;
        const vis_bot = sy + hf - bot_pad;
        if (r.y0 < vis_top or r.y1 > vis_bot) {
            const ctx_top = @max(top_pad, hf * 0.25);
            const target_y = std.math.clamp(r.y0 - ctx_top, 0.0, @max(0.0, static_hf - hf));
            if (@abs(target_y - sy) > 0.5) {
                state.shared.sc.offset[1] = target_y;
                state.shared.sc.vel[1] = 0;
                moved = true;
            }
        }
    }

    // 2) Scroll orizzontale (CSV, workbook e tabelle larghe): porta la cella in vista.
    if (static_wf > wf) {
        const sx = state.shared.sc.offset[0];
        const h_pad: f32 = @min(40.0, wf * 0.15);
        const vis_left = sx + h_pad;
        const vis_right = sx + wf - h_pad;
        if (r.x0 < vis_left or r.x1 > vis_right) {
            const match_w = r.x1 - r.x0;
            const desired = if (match_w + 2 * h_pad <= wf)
                r.x0 - (wf - match_w) * 0.5
            else
                r.x0 - h_pad;
            const target_x = std.math.clamp(desired, 0.0, @max(0.0, static_wf - wf));
            if (@abs(target_x - sx) > 0.5) {
                state.shared.sc.offset[0] = target_x;
                state.shared.sc.vel[0] = 0;
                moved = true;
            }
        }
    }

    if (moved) {
        state.shared.scroll_y = state.shared.sc.scrollY();
        state.shared.scroll_x = state.shared.sc.scrollX();
    }
    return moved;
}

// ── Disegno della barra compatta in alto a destra ────────────────────────────

fn barCacheKey(s: *const State, bw: i32, fonts: ui.Fonts, mode: ui_theme.Mode) u64 {
    var h = std.hash.Wyhash.init(0x5a7e_7001);
    h.update(&.{@backingInt(mode)});
    h.update(std.mem.asBytes(&bw));
    h.update(s.query.text());
    h.update(std.mem.asBytes(&s.query.cursor));
    h.update(std.mem.asBytes(&s.query.anchor));
    const total = s.results.len();
    h.update(std.mem.asBytes(&total));
    h.update(std.mem.asBytes(&s.active));
    h.update(&.{ @intFromBool(s.active_valid), @intFromBool(s.capped), @intFromBool(s.searching), @intFromBool(s.pending_restart), @intFromBool(s.search_done), @intFromBool(s.pdf_unsupported) });
    h.update(std.mem.asBytes(&fonts.body.ascent));
    h.update(std.mem.asBytes(&fonts.small.ascent));
    return h.final();
}

/// Blitta il buffer cached `src` (`sw×sh`, RGBA straight) dentro `buf` (`W×H`)
/// a `(dst_x, dst_y)`: i pixel opachi sono copiati a word, quelli trasparenti
/// saltati e i bordi anti-aliasati fusi con `>> 8` (~15 µs a frame).
fn blitBarCached(buf: []u8, W: u32, H: u32, src: []const u8, sw: u32, sh: u32, dst_x: i32, dst_y: i32) void {
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    const x0 = @max(dst_x, 0);
    const y0 = @max(dst_y, 0);
    const x1 = @min(dst_x + @as(i32, @intCast(sw)), wi);
    const y1 = @min(dst_y + @as(i32, @intCast(sh)), hi);
    if (x0 >= x1 or y0 >= y1) return;
    const w_usize: usize = W;
    const sw_usize: usize = sw;
    const dst_words: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    const src_words: [*]const u32 = @ptrCast(@alignCast(src.ptr));
    var py = y0;
    while (py < y1) : (py += 1) {
        const sy: usize = @intCast(py - dst_y);
        const srow = sy * sw_usize;
        const drow = @as(usize, @intCast(py)) * w_usize;
        var px = x0;
        while (px < x1) : (px += 1) {
            const sx: usize = @intCast(px - dst_x);
            const spx = src_words[srow + sx];
            const a: u32 = spx >> 24;
            if (a == 0) continue;
            if (a == 255) {
                dst_words[drow + @as(usize, @intCast(px))] = spx;
                continue;
            }
            const inv: u32 = 256 - a;
            const didx = (drow + @as(usize, @intCast(px))) * 4;
            const d = buf[didx .. didx + 4];
            const sr: u32 = spx & 0xFF;
            const sg: u32 = (spx >> 8) & 0xFF;
            const sb: u32 = (spx >> 16) & 0xFF;
            d[0] = @intCast((sr * a + @as(u32, d[0]) * inv) >> 8);
            d[1] = @intCast((sg * a + @as(u32, d[1]) * inv) >> 8);
            d[2] = @intCast((sb * a + @as(u32, d[2]) * inv) >> 8);
            d[3] = @max(d[3], @as(u8, @intCast(a)));
        }
    }
}

/// Disegna la barra di ricerca compatta in alto a destra sopra il documento.
/// Quando `searching == false`, memorizza in `state.shared.search.cache` la
/// pillola rasterizzata così lo scorrimento paga solo un blit (~15 µs).
/// Se il match attivo si trova in cima a destra (non scrollabile oltre 0) e
/// verrebbe coperto dalla barra, la sposta temporaneamente sotto la riga del
/// match così il risultato resta sempre leggibile. Con `shared.mutex` acquisito.
pub fn draw(buf: []u8, W: u32, H: u32, state: *GuiAppState, fonts: ui.Fonts, spin_phase: f32, win_fullscreen: bool) void {
    const s = &state.shared.search;
    if (!s.open or W < 120 or H < 60) {
        s.last_rect = .{};
        return;
    }

    var active_screen: ?doc_search.ScreenRect = null;
    if (s.results == .pdf and s.active_valid and s.active < s.results.pdf.matches.len) {
        const m = s.results.pdf.matches[s.active];
        const cur_page: u32 = @intCast(decoder_mod.DocTarget.parse(state.shared.current_file_path).pageNumber());
        if (m.page == cur_page and state.shared.static_w > 0 and state.shared.static_h > 0) {
            const dims = compose.rotatedDims(state.shared.static_w, state.shared.static_h, state.shared.rotation);
            const pdf_fs = win_fullscreen and gui_state_mod.isPdfPath(state.shared.current_file_path);
            const vz = input.viewZoom(state.shared.zoom, pdf_fs, W, H, dims[0], dims[1]);
            active_screen = doc_search.pdfMatchScreenRect(m, s.results.pdf.rects, W, H, state.shared.static_w, state.shared.static_h, state.shared.rotation, vz, state.shared.pan_x, state.shared.pan_y);
        }
    } else if (activeMatchRectLocked(state)) |mr| {
        const geom = compose.textBlitGeom(W, H, state.shared.static_w, state.shared.static_h, state.shared.scroll_y, state.shared.scroll_x, state.shared.text_layout_w, state.shared.text_center_min_w);
        const dx: f32 = @as(f32, @floatFromInt(geom.x_dst)) - @as(f32, @floatFromInt(geom.x_src));
        const is_pinned_hdr = state.shared.is_table and s.results == .table and s.active < s.results.table.len and s.results.table[s.active].row == 0;
        const oy: f32 = if (is_pinned_hdr) 0 else @floatFromInt(geom.off_y);
        active_screen = .{
            .x0 = mr.x0 + dx,
            .y0 = mr.y0 - oy,
            .x1 = mr.x1 + dx,
            .y1 = mr.y1 - oy,
        };
    }

    const rect = doc_search.computeBarRect(W, H, active_screen);
    s.last_rect = rect;
    if (!rect.valid) return;
    const bx = rect.x;
    const by = rect.y;
    const bw = rect.w;

    // Percorso veloce con cache della pillola (tutti i frame di scroll a ricerca finita).
    const th = state.uiTheme();
    const cw: u32 = @intCast(bw + 2);
    const ch: u32 = @intCast(bar_h + 2);
    if (!s.searching and !s.pending_restart) {
        const key = barCacheKey(s, bw, fonts, th.mode);
        if (!s.cache.valid or s.cache.key != key or s.cache.w != cw or s.cache.h != ch) {
            const need = @as(usize, cw) * ch * 4;
            if (s.cache.rgba.len < need) {
                state.gpa.free(s.cache.rgba);
                s.cache.rgba = state.gpa.alignedAlloc(u8, .@"4", need) catch &.{};
            }
            if (s.cache.rgba.len >= need) {
                @memset(s.cache.rgba[0..need], 0);
                drawPillInto(s.cache.rgba[0..need], cw, ch, 1, 1, bw, s, fonts, spin_phase, th);
                s.cache.w = cw;
                s.cache.h = ch;
                s.cache.key = key;
                s.cache.valid = true;
            }
        }
        s.field_in_x0 = bx + 6 + 27;
        if (s.cache.valid and s.cache.w == cw and s.cache.h == ch) {
            blitBarCached(buf, W, H, s.cache.rgba, cw, ch, bx - 1, by - 1);
            return;
        }
    }
    drawPillInto(buf, W, H, bx, by, bw, s, fonts, spin_phase, th);
    s.field_in_x0 = bx + 6 + 27;
}

/// Riempie `s.char_xs` e `s.char_bytes` con i confini di codepoint di `query`
/// misurati col font `body` (stessa misura usata da `overlay_ui.text`).
fn updateCharOffsets(s: *State, body: *glyph.Raster) void {
    const qt = s.query.text();
    s.char_xs[0] = 0;
    s.char_bytes[0] = 0;
    var count: usize = 1;
    var i: usize = 0;
    while (i < qt.len and count < s.char_xs.len) {
        const seq = std.unicode.utf8ByteSequenceLength(qt[i]) catch 1;
        const next_i = @min(i + seq, qt.len);
        s.char_xs[count] = ui.measure(body, .regular, qt[0..next_i]);
        s.char_bytes[count] = @intCast(next_i);
        count += 1;
        i = next_i;
    }
    s.char_count = @intCast(count);
}

fn drawPillInto(buf: []u8, W: u32, H: u32, bx: i32, by: i32, bw: i32, s: *State, fonts: ui.Fonts, spin_phase: f32, th: *const ui_theme.Theme) void {
    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    const body = fonts.body;
    const small = fonts.small;
    const body_lh = ui.Fonts.lineH(body);
    const small_lh = ui.Fonts.lineH(small);

    // Cornice esterna + corpo opaco/semiopaco (leggibile anche su vetro).
    canvas.fillRoundedRect(@floatFromInt(bx - 1), @floatFromInt(by - 1), @floatFromInt(bw + 2), @floatFromInt(bar_h + 2), 11.0, th.bar_border);
    canvas.fillRoundedRect(@floatFromInt(bx), @floatFromInt(by), @floatFromInt(bw), @floatFromInt(bar_h), 10.0, th.bar_bg);

    const tr = i18n.tr();
    // Testo di stato a destra: contatore «k / N», «nessun risultato», o spinner.
    var status_buf: [48]u8 = undefined;
    var status_str: []const u8 = "";
    var status_rgb = th.dim;
    const total = s.results.len();
    const busy = s.searching or s.pending_restart;
    if (s.pdf_unsupported) {
        status_str = if (bw >= 300) tr.search_unsupported else tr.search_unsupported_short;
        status_rgb = th.warn;
    } else if (busy) {
        status_str = if (total > 0)
            (std.fmt.bufPrint(&status_buf, "{d} / {d}{s}", .{ @min(s.active + 1, total), total, if (s.capped) "+" else "" }) catch "")
        else
            "";
    } else if (s.query.len > 0 and s.search_done) {
        if (total == 0) {
            status_str = if (bw >= 280) tr.search_no_results else "0 / 0";
            status_rgb = th.warn;
        } else {
            const k = if (s.active_valid and s.active < total) s.active + 1 else 1;
            status_str = std.fmt.bufPrint(&status_buf, "{d} / {d}{s}", .{ k, total, if (s.capped) "+" else "" }) catch "";
            status_rgb = th.dim;
        }
    }

    const spin_space: i32 = if (busy) 24 else 0;
    const status_w: i32 = if (status_str.len > 0) ui.measure(small, .regular, status_str) + 12 else 0;
    const right_reserved = status_w + spin_space + 10;

    // Riquadro campo input.
    const fx = bx + 6;
    const fy = by + 5;
    const fh = bar_h - 10;
    const fw = @max(64, bw - 12 - right_reserved);
    s.field_fw = fw;
    canvas.fillRoundedRect(@floatFromInt(fx), @floatFromInt(fy), @floatFromInt(fw), @floatFromInt(fh), 7.0, th.field_bg);

    // Lente a sinistra dentro il campo.
    ui.searchIcon(&canvas, @floatFromInt(fx + 14), @floatFromInt(fy + @divTrunc(fh, 2)), 13.0, paint.Color.rgba(th.dim[0], th.dim[1], th.dim[2], 1.0));

    const in_x = fx + 27;
    const in_max = @max(24, fw - 33);
    const in_base = fy + @divTrunc(fh - body_lh, 2) + body.ascent;
    const q = &s.query;
    updateCharOffsets(s, body);

    if (q.len == 0) {
        s.text_shift = 0;
        _ = ui.text(buf, W, H, body, in_x, in_base, tr.search_placeholder, th.faint, .{ .max_w = in_max });
        canvas.fillRoundedRect(@floatFromInt(in_x - 2), @floatFromInt(fy + 5), 2.0, @floatFromInt(fh - 10), 1.0, paint.Color.rgba(th.fg[0], th.fg[1], th.fg[2], 0.9));
    } else {
        const caret_px = ui.measure(body, .regular, q.text()[0..q.cursor]);
        const shift = @max(0, caret_px - (in_max - 6));
        s.text_shift = shift;
        const tx = in_x - shift;
        if (q.selection()) |sel| {
            const sx0 = @max(in_x, tx + ui.measure(body, .regular, q.text()[0..sel.start]));
            const sx1 = @min(in_x + in_max, tx + ui.measure(body, .regular, q.text()[0..sel.end]));
            if (sx1 > sx0) {
                canvas.fillRoundedRect(@floatFromInt(sx0 - 1), @floatFromInt(fy + 4), @floatFromInt(sx1 - sx0 + 2), @floatFromInt(fh - 8), 3.0, th.input_sel);
            }
        }
        _ = ui.text(buf, W, H, body, tx, in_base, q.text(), th.fg, .{ .x_lo = in_x, .x_hi = in_x + in_max });
        if (q.selection() == null) {
            const cx = std.math.clamp(tx + caret_px, in_x, in_x + in_max);
            canvas.fillRoundedRect(@floatFromInt(cx), @floatFromInt(fy + 5), 2.0, @floatFromInt(fh - 10), 1.0, paint.Color.rgba(th.fg[0], th.fg[1], th.fg[2], 0.9));
        }
    }

    // Stato a destra (contatore / nessun risultato) e spinner se in corso.
    var right_x = bx + bw - 10;
    if (busy) {
        const scx: f32 = @floatFromInt(right_x - 9);
        const scy: f32 = @floatFromInt(by + @divTrunc(bar_h, 2));
        canvas.drawSpinner(scx, scy, 7.0, 2.0, spin_phase, th.spinner);
        right_x -= spin_space;
    }
    if (status_str.len > 0) {
        const sw = ui.measure(small, .regular, status_str);
        const sbase = by + @divTrunc(bar_h - small_lh, 2) + small.ascent;
        const sx = @max(fx + fw + 6, right_x - sw);
        _ = ui.text(buf, W, H, small, sx, sbase, status_str, status_rgb, .{ .max_w = @max(16, right_x - sx + 4) });
    }
}
