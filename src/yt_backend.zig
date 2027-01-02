//! Piano dati e rete della ricerca e riproduzione YouTube (#85).
//!
//! Gestisce la ricerca via `yt-dlp`, il download parallelo delle miniature
//! (`curl` → `~/.cache/zuer/ytthumb`), la coda "guarda dopo", il prefetch e
//! l'apertura degli stream DASH/muxed, i sottotitoli VTT e l'editing/appunti
//! del campo query. Nessuna dipendenza dal codice di disegno (`yt_search.zig`,
//! `overlay_ui.zig`, `zrame`).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const has_video = build_options.video;
const zicro = @import("zicro");
const decoder_mod = @import("decoder.zig");
const clipboard = @import("clipboard.zig");
const videomod = @import("video.zig");
const gui_state_mod = @import("gui_state.zig");
const nav = @import("nav.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const diskcache = @import("diskcache.zig");
const layout_mod = @import("layout.zig");
const crash_report = @import("crash_report.zig");
const hwdec_caps = @import("hwdec_caps.zig");
const ytdlp = @import("ytdlp.zig");
const yt_queue = @import("yt_queue.zig");
const yt_vtt = @import("yt_vtt.zig");
const yt_state = @import("yt_state.zig");
const i18n = @import("i18n.zig");

const Result = yt_state.Result;
const YtState = yt_state.YtState;
const IdBuf = yt_state.IdBuf;
const Resolved = yt_state.Resolved;
const SubCue = yt_state.SubCue;
const QueryOp = yt_state.QueryOp;
const quality_heights = yt_state.quality_heights;
const fail_retry_ms = yt_state.fail_retry_ms;
const freeResult = yt_state.freeResult;
const freeResults = yt_state.freeResults;
const shown = yt_state.shown;
const queueIndex = yt_state.queueIndex;
const validVideoId = yt_state.validVideoId;

/// Apre l'overlay YouTube chiudendo l'eventuale schermata iniziale, preavviando
/// lo stato di prefetch e caricando la coda. Con `shared.mutex` acquisito.
pub fn openOverlayLocked(state: *GuiAppState, swallow_text: bool) void {
    if (comptime !has_video) return;
    _ = state.shared.home.close(state.gpa);
    const yt = &state.shared.yt;
    yt.setActive(true);
    yt.prewarm_sel = -2; // overlay appena aperto: il motore si preavvia di nuovo
    populateDemoIfEnabledLocked(state);
    ensureQueueLoaded(state);
    yt.swallow_text = swallow_text;
    _ = yt.scroll.onRelease();
    state.shared.file_changed = true;
}

/// Indirizzo della pagina dello stream in riproduzione (`gpa`, il chiamante
/// libera), o null se ciò che è aperto non è uno stream. Con `shared.mutex`.
pub fn currentLink(state: *GuiAppState) ?[]u8 {
    const id = state.shared.yt.current_id orelse return null;
    if (state.shared.source != .youtube) return null;
    return std.fmt.allocPrint(state.gpa, "https://www.youtube.com/watch?v={s}", .{id}) catch null;
}

/// Svuota risultati/errore correnti (dopo una modifica alla query i vecchi
/// risultati non corrispondono più) e brucia la generazione così i worker in
/// volo (search/thumb) buttano ciò che portano. Con `shared.mutex` acquisito.
fn invalidateResults(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    yt.gen +%= 1;
    // Una ricerca in corso ora è superata: il suo worker scarterà il risultato
    // (gen diversa) senza toccare lo stato, quindi si spegne qui. Altrimenti
    // `searching` restava vero per sempre e nessuna ricerca successiva partiva.
    yt.searching = false;
    freeResults(state.gpa, yt.results);
    yt.results = &.{};
    yt.sel = -1;
    yt.scroll.reset();
    if (yt.err) |e| state.gpa.free(e);
    yt.err = null;
    yt.err_ytdlp_missing = false;
}

/// Messaggio di yt-dlp mancante per il sistema corrente.
fn missingYtDlpMsg() []const u8 {
    const tr = i18n.tr();
    return switch (builtin.os.tag) {
        .macos => tr.yt_err_missing_mac,
        .windows => tr.yt_err_missing_win,
        else => tr.yt_err_missing_linux,
    };
}

/// Installa un messaggio d'errore (copiato). Con `shared.mutex` acquisito.
fn setErr(state: *GuiAppState, msg: []const u8, ytdlp_missing: bool) void {
    const yt = &state.shared.yt;
    if (yt.err) |e| state.gpa.free(e);
    yt.err = state.gpa.dupe(u8, msg) catch null;
    yt.err_ytdlp_missing = ytdlp_missing and yt.err != null;
}

// ── Editing della textbox ────────────────────────────────────────────────────

/// Applica `op` al campo query. Se il TESTO cambia i risultati mostrati non
/// corrispondono più: vengono invalidati e si torna alla vista ricerca; i soli
/// movimenti del caret non toccano nulla. Con `shared.mutex` acquisito.
pub fn editQuery(state: *GuiAppState, op: QueryOp) void {
    const yt = &state.shared.yt;
    const q = &yt.query;
    var before: [256]u8 = undefined;
    const before_len = q.len;
    @memcpy(before[0..before_len], q.text());
    switch (op) {
        .insert => |t| q.insert(t),
        .backspace => |w| q.backspace(w),
        .delete => |w| q.delete(w),
        .left => |m| q.left(m.word, m.extend),
        .right => |m| q.right(m.word, m.extend),
        .home => |e| q.home(e),
        .end => |e| q.end(e),
        .select_all => q.selectAll(),
        .cut => {
            const sel = q.selectedText();
            if (sel.len == 0) return;
            copyText(state, sel);
            _ = q.deleteSelection();
        },
    }
    if (!std.mem.eql(u8, before[0..before_len], q.text())) {
        yt.show_queue = false;
        invalidateResults(state);
    }
    state.shared.file_changed = true;
}

/// Copia `txt` negli appunti. La copia (wl-copy + waitpid) avviene su un thread
/// così il lock non resta tenuto per un subprocess.
fn copyText(state: *GuiAppState, txt: []const u8) void {
    const dup = state.gpa.dupe(u8, txt) catch return;
    const t = std.Thread.spawn(.{}, copyWorker, .{ state, dup }) catch {
        state.gpa.free(dup);
        return;
    };
    t.detach();
}

/// Ctrl+C nell'overlay: il testo selezionato nel campo, se c'è; altrimenti con
/// una card selezionata il LINK del video (youtube.com/watch?v=…); altrimenti
/// tutta la query. Con `shared.mutex` acquisito.
pub fn copyQueryOrLink(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    const sel = yt.query.selectedText();
    if (sel.len > 0) return copyText(state, sel);
    if (yt.sel >= 0 and yt.sel < @as(i32, @intCast(shown(yt).len))) {
        const r = shown(yt)[@intCast(yt.sel)];
        var link_buf: [128]u8 = undefined;
        const link = std.fmt.bufPrint(&link_buf, "https://www.youtube.com/watch?v={s}", .{r.id}) catch return;
        return copyText(state, link);
    }
    if (yt.query.len > 0) copyText(state, yt.query.text());
}

fn copyWorker(state: *GuiAppState, txt: []u8) void {
    clipboard.copy(txt);
    state.gpa.free(txt);
}

/// Ctrl+V: incolla dagli appunti (wl-paste, pbpaste o clipboard Win32, su thread).
/// Con `shared.mutex` acquisito.
pub fn startPaste(state: *GuiAppState) void {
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
    // Una query è una riga sola: newline/tab diventano spazi, il resto dei
    // caratteri di controllo sparisce.
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(state.gpa);
    for (raw) |ch| {
        if (ch == '\n' or ch == '\r' or ch == '\t') {
            clean.append(state.gpa, ' ') catch return;
        } else if (ch >= 0x20) { // include i byte di continuazione UTF-8 (>= 0x80)
            clean.append(state.gpa, ch) catch return;
        }
    }
    const trimmed = std.mem.trim(u8, clean.items, " ");
    if (trimmed.len == 0) return;

    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    if (!state.shared.yt.isActive()) return;
    editQuery(state, .{ .insert = trimmed });
}

// ── Ricerca ──────────────────────────────────────────────────────────────────

const search_max = 12;

/// Avvia la ricerca della query corrente su un thread di background.
/// Da chiamare con `shared.mutex` acquisito (thread finestra, Invio).
pub fn startSearch(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    if (yt.query.len == 0 or yt.searching) return;
    const q = state.gpa.dupe(u8, yt.query.text()) catch return;
    invalidateResults(state);
    yt.searching = true;
    state.shared.file_changed = true;
    const t = std.Thread.spawn(.{}, searchWorker, .{ state, q, yt.gen }) catch {
        state.gpa.free(q);
        yt.searching = false;
        setErr(state, i18n.tr().yt_err_search_start, false);
        return;
    };
    t.detach();
}

/// Thread di ricerca: `yt-dlp ytsearchN:` in flat-playlist, un risultato per
/// riga con campi separati da tab (i "\t" nel template sono tab REALI, scritti
/// da Zig nella argv: yt-dlp li stampa tali e quali). Prende possesso di `query`.
fn searchWorker(state: *GuiAppState, query: []u8, gen: u32) void {
    defer state.gpa.free(query);

    const spec = std.fmt.allocPrint(state.gpa, "ytsearch{d}:{s}", .{ search_max, query }) catch return;
    defer state.gpa.free(spec);

    const exe = ytdlp.find(state.gpa, state.io) orelse {
        finishSearchErr(state, gen, missingYtDlpMsg(), true);
        return;
    };
    defer state.gpa.free(exe);
    var res = decoder_mod.runCaptureTimeout(state.gpa, &.{
        exe,
        "--no-warnings",
        "--flat-playlist",
        "--print",
        "%(id)s\t%(title).96s\t%(duration_string)s\t%(channel).40s",
        spec,
    }, 25_000) catch |e| {
        const tr = i18n.tr();
        finishSearchErr(state, gen, if (e == error.Timeout) tr.yt_err_search_timeout else tr.yt_err_not_runnable, false);
        return;
    };
    defer res.deinit(state.gpa);
    if (res.exit_code != 0) {
        finishSearchErr(state, gen, i18n.tr().yt_err_search_failed, false);
        return;
    }

    var list: std.ArrayList(Result) = .empty;
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t');
        const id = fields.next() orelse continue;
        const title = fields.next() orelse continue;
        const dur = fields.next() orelse "";
        const chan = fields.next() orelse "";
        // L'id arriva dallo stdout di yt-dlp e finisce nei percorsi della cache
        // (`<id>.jpg`, `<id>.<lingua>.vtt`) e nel file della coda: solo la forma
        // canonica, come per i link incollati. Un `../` qui scriverebbe fuori.
        if (validVideoId(id) == null or id.len != 11) continue;
        const rid = state.gpa.dupe(u8, id) catch continue;
        // Se il titolo manca, usa l'id (neutro rispetto alla lingua, così in
        // `ytqueue.tsv` non finisce mai un testo tradotto).
        const rtitle = state.gpa.dupe(u8, if (title.len > 0) title else id) catch {
            state.gpa.free(rid);
            continue;
        };
        const rdur = state.gpa.dupe(u8, if (std.mem.eql(u8, dur, "NA")) "" else dur) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            continue;
        };
        const rchan = state.gpa.dupe(u8, if (std.mem.eql(u8, chan, "NA")) "" else chan) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            state.gpa.free(rdur);
            continue;
        };
        list.append(state.gpa, .{ .id = rid, .title = rtitle, .duration = rdur, .channel = rchan }) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            state.gpa.free(rdur);
            state.gpa.free(rchan);
            continue;
        };
    }
    const owned: []Result = list.toOwnedSlice(state.gpa) catch &.{};

    var installed = false;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        const yt = &state.shared.yt;
        if (gen != yt.gen) {
            // Superata da una ricerca più recente: butta tutto.
            freeResults(state.gpa, owned);
            return;
        }
        freeResults(state.gpa, yt.results);
        yt.results = owned;
        yt.sel = if (owned.len > 0) 0 else -1;
        yt.scroll.reset();
        yt.searching = false;
        if (owned.len == 0) setErr(state, i18n.tr().search_no_results, false);
        state.shared.file_changed = true;
        installed = owned.len > 0;
    }
    // Miniature fuori dal lock, in PARALLELO: più worker si spartiscono i
    // download tramite il flag `claimed` per-risultato (curl è I/O bound: la
    // serialità era il collo di bottiglia del riempimento della griglia).
    if (installed) {
        const n_workers = @min(owned.len, 4);
        var wi: usize = 0;
        while (wi < n_workers) : (wi += 1) {
            const t = std.Thread.spawn(.{}, thumbWorker, .{ state, gen, ThumbList.results }) catch break;
            t.detach();
        }
    }
}

fn finishSearchErr(state: *GuiAppState, gen: u32, msg: []const u8, ytdlp_missing: bool) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const yt = &state.shared.yt;
    if (gen != yt.gen) return;
    yt.searching = false;
    setErr(state, msg, ytdlp_missing);
    state.shared.file_changed = true;
}

// ── Miniature ────────────────────────────────────────────────────────────────

/// Le miniature si scaricano per i risultati (validi entro una generazione) o
/// per la coda (voci ritrovate per id: possono sparire, mai cambiare id).
const ThumbList = enum { results, queue };

fn thumbList(yt: *YtState, which: ThumbList) []Result {
    return if (which == .queue) yt.queue.items else yt.results;
}

/// Avvia i worker delle miniature mancanti della coda. Con `shared.mutex` acquisito.
fn startQueueThumbs(state: *GuiAppState) void {
    var missing: usize = 0;
    for (state.shared.yt.queue.items) |r| {
        if (r.thumb_w == 0 and !r.claimed) missing += 1;
    }
    var wi: usize = 0;
    while (wi < @min(missing, 4)) : (wi += 1) {
        const t = std.Thread.spawn(.{}, thumbWorker, .{ state, @as(u32, 0), ThumbList.queue }) catch break;
        t.detach();
    }
}

/// Directory cache delle miniature (`…/zuer/ytthumb`), creata al volo.
fn thumbCacheDir(gpa: std.mem.Allocator) ?[]u8 {
    return diskcache.cacheDir(gpa, "ytthumb");
}

/// Thread miniature (più istanze in parallelo): ognuna RECLAMA sotto lock il
/// prossimo risultato senza miniatura (`claimed`, così nessun download doppio),
/// scarica la `mqdefault.jpg` di YouTube (curl, con cache su disco), la
/// decodifica col plugin immagini e la installa. Ogni installazione ricontrolla
/// la generazione sotto lock: se l'utente ha già cambiato query non tocca nulla.
fn thumbWorker(state: *GuiAppState, gen: u32, which: ThumbList) void {
    // `appCacheDir` crea già la catena di directory (niente subprocess: su
    // Windows `mkdir` non esiste come eseguibile).
    const dir = thumbCacheDir(state.gpa) orelse return;
    defer state.gpa.free(dir);

    while (true) {
        // Reclama la prossima miniatura mancante sotto lock; download/decode fuori.
        state.shared.mutex.lockUncancelable(state.io);
        const yt = &state.shared.yt;
        if (which == .results and gen != yt.gen) {
            state.shared.mutex.unlock(state.io);
            return;
        }
        var id_opt: ?[]u8 = null;
        for (thumbList(yt, which)) |*r| {
            if (r.thumb_w == 0 and !r.claimed) {
                r.claimed = true;
                id_opt = state.gpa.dupe(u8, r.id) catch null;
                break;
            }
        }
        state.shared.mutex.unlock(state.io);
        const id = id_opt orelse return; // niente più lavoro (o alloc fallita)
        defer state.gpa.free(id);

        const jpg = std.fmt.allocPrint(state.gpa, "{s}/{s}.jpg", .{ dir, id }) catch continue;
        defer state.gpa.free(jpg);

        // Cache su disco: scarica solo se assente/vuota.
        const cached = (decoder_mod.fileSizeLibc(state.gpa, jpg) orelse 0) > 0;
        if (!cached) {
            const url = std.fmt.allocPrint(state.gpa, "https://i.ytimg.com/vi/{s}/mqdefault.jpg", .{id}) catch continue;
            defer state.gpa.free(url);
            var dl = decoder_mod.runCaptureTimeout(state.gpa, &.{ "curl", "-fsSL", "-m", "10", "-o", jpg, url }, 15_000) catch continue;
            const ok = dl.exit_code == 0;
            dl.deinit(state.gpa);
            if (!ok) continue;
        }

        var d = decoder_mod.decode(jpg, state.io, state.gpa);
        defer d.deinit(state.gpa);
        if (d != .image or d.image.pixels.len == 0) continue;
        const img_w: u32 = @intCast(d.image.width);
        const img_h: u32 = @intCast(d.image.height);
        const rgba: []align(4) u8 = @constCast(d.image.pixels);
        d.image.pixels = &.{};

        state.shared.mutex.lockUncancelable(state.io);
        const yt2 = &state.shared.yt;
        if (which == .results and gen != yt2.gen) {
            state.shared.mutex.unlock(state.io);
            state.gpa.free(rgba);
            return;
        }
        // Riaggancio per id (l'array non cambia entro la stessa generazione,
        // ma il controllo tiene il worker onesto).
        var installed = false;
        for (thumbList(yt2, which)) |*r| {
            if (std.mem.eql(u8, r.id, id)) {
                if (r.thumb_w == 0) {
                    r.thumb_rgba = rgba;
                    r.thumb_w = img_w;
                    r.thumb_h = img_h;
                    installed = true;
                }
                break;
            }
        }
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
        if (!installed) state.gpa.free(rgba);
    }
}

// ── Apertura in streaming ────────────────────────────────────────────────────

/// Apre direttamente un video dal suo id (link da riga di comando o incollato
/// nella query): titolo e URL diretti vengono chiesti a yt-dlp sul thread di
/// apertura. Da chiamare con `shared.mutex` acquisito.
pub fn openById(state: *GuiAppState, id: []const u8) void {
    if (comptime !has_video) return;
    if (state.shared.yt.opening) return;
    const id_owned = state.gpa.dupe(u8, id) catch return;
    startOpen(state, id_owned, null, 0, streamHeight(state));
}

/// Altezza da chiedere a yt-dlp: quella del chip o, con Auto, quella adatta alla
/// vista corrente. Con `shared.mutex` acquisito.
fn streamHeight(state: *GuiAppState) u32 {
    const h = quality_heights[state.shared.yt.quality];
    if (h != 0) return h;
    const view_h: u32 = if (state.win) |w| w.contentPx().h else 0;
    return yt_queue.autoHeight(view_h);
}

/// Avvia il thread di apertura (prende possesso di `id` e `title`). Con
/// `shared.mutex` acquisito e nessuna apertura in corso.
fn startOpen(state: *GuiAppState, id: []u8, title: ?[]u8, resume_s: f64, height: u32) void {
    _ = state.shared.home.close(state.gpa);
    const yt = &state.shared.yt;
    yt.opening = true;
    cancelOtherPrefetch(yt, id, height);
    // Il motore mpv si inizializza mentre yt-dlp risolve (apertura da link,
    // cambio qualità: lì l'overlay non è aperto).
    videomod.prewarmEngine(state.gpa);
    if (yt.err) |e| {
        state.gpa.free(e);
        yt.err = null;
        yt.err_ytdlp_missing = false;
    }
    state.shared.file_changed = true;
    // Da qui lo stream è la navigazione più recente: un file ancora in
    // caricamento non deve installarsi sopra (e chiudere il video), e se intanto
    // si naviga altrove è lo stream a dover rinunciare (vedi `openWorker`).
    const gen = nav.claimGeneration(state);
    const t = std.Thread.spawn(.{}, openWorker, .{ state, id, title, resume_s, height, gen }) catch {
        state.gpa.free(id);
        if (title) |tt| state.gpa.free(tt);
        yt.opening = false;
        setErr(state, i18n.tr().yt_err_open_start, false);
        return;
    };
    t.detach();
}

/// Apre il risultato selezionato: risolve gli URL diretti con `yt-dlp -g` e
/// avvia il player nativo, tutto su un thread di background.
/// Da chiamare con `shared.mutex` acquisito (thread finestra: Invio o click).
pub fn openSelected(state: *GuiAppState) void {
    if (comptime !has_video) return;
    const yt = &state.shared.yt;
    if (yt.opening) return;
    const cards = shown(yt);
    if (yt.sel < 0 or yt.sel >= @as(i32, @intCast(cards.len))) return;
    openResult(state, cards[@intCast(yt.sel)]);
}

/// Apre una card (risultato o voce della coda). Con `shared.mutex` acquisito.
fn openResult(state: *GuiAppState, r: Result) void {
    const id = state.gpa.dupe(u8, r.id) catch return;
    const title = state.gpa.dupe(u8, r.title) catch {
        state.gpa.free(id);
        return;
    };
    startOpen(state, id, title, 0, streamHeight(state));
}

/// Imposta la qualità (indice di `quality_heights`, dai chip dell'overlay).
/// Con uno stream YouTube attivo riapre il video alla stessa posizione con la
/// nuova qualità. Con `shared.mutex` acquisito.
pub fn setQuality(state: *GuiAppState, idx: u8) void {
    const yt = &state.shared.yt;
    if (idx >= quality_heights.len or yt.quality == idx) return;
    yt.quality = idx;
    state.shared.file_changed = true;
    const h = streamHeight(state);
    if (h != yt.stream_h) reopenCurrent(state, h);
}

/// Riapre lo stream YouTube corrente alla stessa posizione con altezza `height`.
/// Con `shared.mutex` acquisito.
fn reopenCurrent(state: *GuiAppState, height: u32) void {
    reopenAt(state, height, state.video.pos_s);
}

fn reopenAt(state: *GuiAppState, height: u32, pos_s: f64) void {
    if (comptime !has_video) return;
    // Un file è in caricamento: l'utente è già altrove. Riaprire lo stream ora
    // (qualità automatica, caduta) gli annullerebbe la navigazione.
    if (state.shared.loading) return;
    const yt = &state.shared.yt;
    if (yt.opening or yt.current_id == null or !state.video.isActive()) return;
    const r_id = state.gpa.dupe(u8, yt.current_id.?) catch return;
    const r_title = state.gpa.dupe(u8, state.shared.source.streamTitle()) catch {
        state.gpa.free(r_id);
        return;
    };
    startOpen(state, r_id, r_title, pos_s, height);
}

/// Lo stream YouTube in riproduzione è caduto (rete, URL scaduto dopo una pausa
/// lunga): lo si riapre alla stessa posizione con una risoluzione nuova degli
/// indirizzi. Una seconda caduta entro `fail_retry_ms` non si ritenta: si apre
/// l'overlay con il messaggio. false se ciò che è aperto non è uno stream
/// YouTube. Con `shared.mutex` acquisito.
pub fn streamFailed(state: *GuiAppState, at_s: f64) bool {
    if (comptime !has_video) return false;
    const yt = &state.shared.yt;
    if (yt.current_id == null) return false;
    if (yt.opening) return true; // una riapertura è già in corso
    const now = zicro.widget.nowMs();
    if (yt.fail_reopen_ms != 0 and now - yt.fail_reopen_ms < fail_retry_ms) {
        yt.setActive(true);
        setErr(state, i18n.tr().yt_err_stream_dropped, false);
        state.shared.file_changed = true;
        return true;
    }
    yt.fail_reopen_ms = now;
    // Gli indirizzi in mano possono essere proprio quelli scaduti.
    if (yt.pf) |*p| if (p.id.eql(yt.current_id.?)) {
        p.deinit(state.gpa);
        yt.pf = null;
    };
    reopenAt(state, if (yt.stream_h != 0) yt.stream_h else streamHeight(state), at_s);
    return true;
}

/// Da chiamare a ogni tick del player (render worker, con `shared.mutex`):
/// con Auto alza la qualità quando la vista (alta `view_h` pixel) è cresciuta ed
/// è rimasta ferma `raise_after_s`; a fine video passa al primo della coda.
pub fn tickStream(state: *GuiAppState, view_h: u32, dt: f32) void {
    if (comptime !has_video) return;
    const yt = &state.shared.yt;
    if (yt.current_id == null or yt.opening) {
        yt.prev_pos = -1;
        yt.raise_s = 0;
        return;
    }
    const vs = &state.video;

    // Fine video: FFmpeg e mpv lo fanno ricominciare, quindi la posizione torna
    // a zero dall'ultimo secondo senza un seek. Con l'overlay aperto (anche per
    // un errore d'apertura del prossimo) si lascia ricominciare.
    const pos = vs.pos_s;
    const ended = yt.prev_pos >= 0 and vs.dur_s > 2 and yt.prev_pos > vs.dur_s - 1.0 and
        pos < 1.0 and !vs.settle_seek and vs.seek_to < 0;
    yt.prev_pos = pos;
    if (ended and !yt.isActive() and !state.shared.loading and yt.queue.items.len > 0) {
        playNext(state);
        return;
    }

    if (quality_heights[yt.quality] == 0 and view_h == yt.raise_view_h and yt_queue.shouldRaise(yt.stream_h, view_h)) {
        yt.raise_s += dt;
        if (yt.raise_s >= yt_queue.raise_after_s) {
            yt.raise_s = 0;
            reopenCurrent(state, yt_queue.autoHeight(view_h));
        }
    } else yt.raise_s = 0;
    yt.raise_view_h = view_h;
}

// ── Coda "guarda dopo" ───────────────────────────────────────────────────────

fn queuePath(state: *GuiAppState) ?[]u8 {
    const home = diskcache.getEnvAlloc(state.gpa, if (builtin.os.tag == .windows) "APPDATA" else "HOME") orelse return null;
    defer state.gpa.free(home);
    return yt_queue.filePath(state.gpa, home) catch null;
}

/// Accoda una copia dei campi (la miniatura, se c'è, si copia: niente download).
fn appendQueue(state: *GuiAppState, f: yt_queue.Fields, thumb: []const u8, tw: u32, th: u32) !void {
    const gpa = state.gpa;
    // Anche gli id letti dal file della coda finiscono nei percorsi della cache.
    if (validVideoId(f.id) == null or f.id.len != 11) return error.InvalidVideoId;
    var r: Result = .{ .id = try gpa.dupe(u8, f.id), .title = &.{}, .duration = &.{}, .channel = &.{} };
    errdefer freeResult(gpa, r);
    r.title = try gpa.dupe(u8, f.title);
    r.duration = try gpa.dupe(u8, f.duration);
    r.channel = try gpa.dupe(u8, f.channel);
    if (tw != 0) {
        const px = try gpa.alignedAlloc(u8, .@"4", thumb.len);
        @memcpy(px, thumb);
        r.thumb_rgba = px;
        r.thumb_w = tw;
        r.thumb_h = th;
    }
    try state.shared.yt.queue.append(gpa, r);
}

fn removeQueueAt(state: *GuiAppState, i: usize) void {
    const yt = &state.shared.yt;
    freeResult(state.gpa, yt.queue.orderedRemove(i));
    if (yt.show_queue) {
        const n: i32 = @intCast(yt.queue.items.len);
        if (yt.sel >= n) yt.sel = n - 1;
    }
}

/// Legge i byte grezzi del file coda dal disco (recuperando l'eventuale
/// cartella orfana). Può girare fuori da `shared.mutex`.
fn readQueueFile(state: *GuiAppState) ?[]u8 {
    const path = queuePath(state) orelse return null;
    defer state.gpa.free(path);
    recoverQueueFile(state, path);
    return std.Io.Dir.cwd().readFileAlloc(state.io, path, state.gpa, .limited(1 << 20)) catch null;
}

/// Importa in memoria le righe già lette dal file coda (nessun I/O).
/// Con `shared.mutex` acquisito.
fn importQueueBytesLocked(state: *GuiAppState, bytes: []const u8) void {
    const yt = &state.shared.yt;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        const f = yt_queue.parseLine(line) orelse continue;
        if (queueIndex(yt, f.id) != null) continue;
        appendQueue(state, f, &.{}, 0, 0) catch break;
    }
    startQueueThumbs(state);
}

/// Legge la coda dal disco la prima volta che serve. Con `shared.mutex` acquisito.
fn ensureQueueLoaded(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    if (yt.queue_loaded) return;
    yt.queue_loaded = true;
    const bytes = readQueueFile(state) orelse return;
    defer state.gpa.free(bytes);
    importQueueBytesLocked(state, bytes);
}

/// Rimedia a un difetto rimasto fino al 25 novembre 2026: `saveQueue` creava una
/// CARTELLA col nome del file della coda, quindi il rename finale falliva sempre e
/// la coda restava nel solo `.tmp`, mai riletta. Se la cartella c'è (vuota) si toglie,
/// e il `.tmp` rimasto diventa il file.
fn recoverQueueFile(state: *GuiAppState, path: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(state.io, path, .{}) catch return;
    if (st.kind != .directory) return;
    cwd.deleteDir(state.io, path) catch return;
    const tmp = std.fmt.allocPrint(state.gpa, "{s}.tmp", .{path}) catch return;
    defer state.gpa.free(tmp);
    cwd.rename(tmp, cwd, path, state.io) catch {};
}

/// Serializza la coda in memoria (sotto `shared.mutex`): nessun I/O disco.
fn serializeQueueLocked(state: *GuiAppState) ?[]u8 {
    var aw: std.Io.Writer.Allocating = .init(state.gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll(yt_queue.header ++ "\n") catch return null;
    for (state.shared.yt.queue.items) |r| {
        yt_queue.writeLine(w, .{ .id = r.id, .title = r.title, .duration = r.duration, .channel = r.channel }) catch return null;
    }
    return aw.toOwnedSlice() catch null;
}

/// Scrive i byte serializzati della coda in modo atomico (tmp + rename).
/// Chiamata solo con `yt_queue_io_mutex` acquisito e FUORI da `shared.mutex`.
fn writeQueueBytes(state: *GuiAppState, data: []const u8) void {
    const path = queuePath(state) orelse return;
    defer state.gpa.free(path);
    // La cartella che lo contiene, non il percorso intero: `makeDirs` crea anche
    // l'ultimo componente.
    diskcache.makeDirs(std.fs.path.dirname(path) orelse return);
    const tmp = std.fmt.allocPrint(state.gpa, "{s}.tmp", .{path}) catch return;
    defer state.gpa.free(tmp);
    const cwd = std.Io.Dir.cwd();
    // Su ogni errore il temporaneo va tolto: una coda scritta a metà non serve.
    cwd.writeFile(state.io, .{ .sub_path = tmp, .data = data }) catch {
        cwd.deleteFile(state.io, tmp) catch {};
        return;
    };
    // Se `ensureQueueLoaded` non è ancora passata, la cartella lasciata dal vecchio
    // difetto è ancora lì (vedi `recoverQueueFile`); su un file non fa nulla.
    cwd.deleteDir(state.io, path) catch {};
    cwd.rename(tmp, cwd, path, state.io) catch {
        cwd.deleteFile(state.io, tmp) catch {};
    };
}

/// Riscrive il file della coda (su un temporaneo, poi rinominato: un'uscita a
/// metà non lascia un file troncato). Da chiamare FUORI da `shared.mutex`:
/// acquisisce `yt_queue_io_mutex`, poi serializza lo stato CORRENTE sotto
/// `shared.mutex` e scrive su disco fuori da `shared.mutex`, garantendo l'ordine
/// tra salvataggi concorrenti senza mai sovrascrivere con snapshot vecchi.
pub fn saveQueue(state: *GuiAppState) void {
    state.yt_queue_io_mutex.lockUncancelable(state.io);
    defer state.yt_queue_io_mutex.unlock(state.io);
    const data = blk: {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        break :blk serializeQueueLocked(state);
    } orelse return;
    defer state.gpa.free(data);
    writeQueueBytes(state, data);
}

/// Aggiunge alla coda la card `i` della griglia, o la toglie se c'è già.
/// Con `shared.mutex` acquisito: non scrive su disco; restituisce `true` se la
/// coda è cambiata e il chiamante deve invocare `saveQueue(state)` DOPO aver
/// rilasciato `shared.mutex`.
pub fn toggleQueueAtLocked(state: *GuiAppState, i: i32) bool {
    const yt = &state.shared.yt;
    ensureQueueLoaded(state);
    const cards = shown(yt);
    if (i < 0 or i >= @as(i32, @intCast(cards.len))) return false;
    const r = cards[@intCast(i)];
    if (queueIndex(yt, r.id)) |qi| {
        removeQueueAt(state, qi);
    } else {
        appendQueue(state, .{ .id = r.id, .title = r.title, .duration = r.duration, .channel = r.channel }, r.thumb_rgba, r.thumb_w, r.thumb_h) catch return false;
    }
    state.shared.file_changed = true;
    return true;
}

/// La griglia passa dai risultati alla coda e viceversa (chip "Coda").
/// Con `shared.mutex` acquisito.
pub fn toggleQueueView(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    ensureQueueLoaded(state);
    yt.show_queue = !yt.show_queue;
    yt.sel = if (shown(yt).len > 0) 0 else -1;
    yt.scroll = .{};
    state.shared.file_changed = true;
}

/// Apre il primo video della coda (che ne esce quando parte). Tasto `n` e fine
/// video. Con `shared.mutex` acquisito.
pub fn playNext(state: *GuiAppState) void {
    if (comptime !has_video) return;
    const yt = &state.shared.yt;
    ensureQueueLoaded(state);
    if (yt.opening or yt.queue.items.len == 0) return;
    openResult(state, yt.queue.items[0]);
}

/// Apre nel browser la pagina YouTube del video: la card selezionata (overlay
/// aperto, Ctrl+O) o il video in riproduzione (tasto `o`). L'handoff al browser
/// (subprocess) avviene su un thread. Con `shared.mutex` acquisito.
pub fn openPageLocked(state: *GuiAppState) void {
    const yt = &state.shared.yt;
    const id: []const u8 = blk: {
        if (yt.isActive() and yt.sel >= 0 and yt.sel < @as(i32, @intCast(shown(yt).len)))
            break :blk shown(yt)[@intCast(yt.sel)].id;
        break :blk yt.current_id orelse return;
    };
    const url = std.fmt.allocPrint(state.gpa, "https://www.youtube.com/watch?v={s}", .{id}) catch return;
    const t = std.Thread.spawn(.{}, browserWorker, .{ state, url }) catch {
        state.gpa.free(url);
        return;
    };
    t.detach();
}

/// Apre `url` nel browser su un thread (subprocess). Con `shared.mutex` acquisito o no.
pub fn openUrl(state: *GuiAppState, url: []const u8) void {
    const owned = state.gpa.dupe(u8, url) catch return;
    const t = std.Thread.spawn(.{}, browserWorker, .{ state, owned }) catch {
        state.gpa.free(owned);
        return;
    };
    t.detach();
}

/// Popola dati dimostrativi in memoria (zero rete, zero yt-dlp, zero file coda)
/// SOLO quando compilato con `-Dyt-demo=true` ed è impostata `ZUER_YT_DEMO=1`,
/// per le prove di layout offline (#87). Nel binario distribuito (default
/// `yt_demo = false`) la funzione è vuota e i dati non vengono inclusi.
/// Con `shared.mutex` acquisito.
fn populateDemoIfEnabledLocked(state: *GuiAppState) void {
    if (comptime !build_options.yt_demo) return;
    if (std.c.getenv("ZUER_YT_DEMO") == null) return;
    const yt = &state.shared.yt;
    if (yt.results.len > 0) return;
    // i18n-scan: no
    const demo_items = [_][4][]const u8{
        .{ "demo0000001", "Architettura dei compositori Wayland in Zig", "18:42", "Canale Sistemi" },
        .{ "demo0000002", "Ottimizzare il compositing CPU con vettori SIMD", "24:15", "Dev Lab" },
        .{ "demo0000003", "Rendering di font proporzionali e hint subpixel", "12:08", "Grafica 2D" },
        .{ "demo0000004", "Introduzione a Vulkan senza dipendenze pesanti", "31:50", "GPU Notes" },
        .{ "demo0000005", "Come funziona la cache LRU per le miniature", "09:33", "Storage IT" },
        .{ "demo0000006", "Decodifica PDF veloce con Poppler e PDFium", "15:20", "Doc Engine" },
        .{ "demo0000007", "Gestione del colore ICC, PQ e HLG in sRGB", "27:04", "Colore Digitale" },
        .{ "demo0000008", "Test deterministico delle race condition", "14:11", "Sistemi Concorrenti" },
        .{ "demo0000009", "Cross-compilazione Linux verso Windows e macOS", "19:45", "Build Systems" },
        .{ "demo0000010", "Progettare interfacce responsive su 4K e HiDPI", "11:29", "UI Craft" },
        .{ "demo0000011", "Parser Markdown leggero con link e ancore", "16:02", "Testo & Web" },
        .{ "demo0000012", "Streaming DASH e sincronizzazione audio/video", "22:37", "Media Stack" },
    };
    // i18n-scan: sì
    var list: std.ArrayList(Result) = .empty;
    for (demo_items, 0..) |it, idx| {
        const rid = state.gpa.dupe(u8, it[0]) catch break;
        const rtitle = state.gpa.dupe(u8, it[1]) catch {
            state.gpa.free(rid);
            break;
        };
        const rdur = state.gpa.dupe(u8, it[2]) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            break;
        };
        const rchan = state.gpa.dupe(u8, it[3]) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            state.gpa.free(rdur);
            break;
        };
        const tw: u32 = 32;
        const th: u32 = 18;
        const px: []align(4) u8 = state.gpa.alignedAlloc(u8, .@"4", tw * th * 4) catch &.{};
        if (px.len == tw * th * 4) {
            const base_r: u8 = @intCast(45 + ((idx * 37) % 140));
            const base_g: u8 = @intCast(55 + ((idx * 61) % 130));
            const base_b: u8 = @intCast(75 + ((idx * 89) % 130));
            for (0..th) |y| {
                for (0..tw) |x| {
                    const o = (y * tw + x) * 4;
                    px[o + 0] = @intCast(@min(255, @as(u32, base_r) + @as(u32, @intCast(x)) * 2));
                    px[o + 1] = @intCast(@min(255, @as(u32, base_g) + @as(u32, @intCast(y)) * 3));
                    px[o + 2] = base_b;
                    px[o + 3] = 255;
                }
            }
        }
        list.append(state.gpa, .{
            .id = rid,
            .title = rtitle,
            .duration = rdur,
            .channel = rchan,
            .thumb_rgba = px,
            .thumb_w = if (px.len > 0) tw else 0,
            .thumb_h = if (px.len > 0) th else 0,
            .claimed = true,
        }) catch {
            state.gpa.free(rid);
            state.gpa.free(rtitle);
            state.gpa.free(rdur);
            state.gpa.free(rchan);
            state.gpa.free(px);
            break;
        };
    }
    yt.results = list.toOwnedSlice(state.gpa) catch &.{};
    yt.sel = if (yt.results.len > 0) 0 else -1;
    yt.queue_loaded = true;
}

fn browserWorker(state: *GuiAppState, url: []u8) void {
    _ = crash_report.openBrowser(state.gpa, url);
    state.gpa.free(url);
}

fn finishOpenErr(state: *GuiAppState, gen: u32, msg: []const u8, ytdlp_missing: bool) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    state.shared.yt.opening = false;
    // Nel frattempo si è navigato altrove: l'errore di un'apertura abbandonata
    // non riapre l'overlay sopra il file nuovo né gli spegne lo spinner.
    if (nav.navSuperseded(state, gen)) {
        state.shared.file_changed = true;
        return;
    }
    // L'apertura può essere partita fuori dall'overlay (link da riga di comando,
    // Esc durante l'attesa): spegni lo spinner d'avvio e mostra l'overlay,
    // altrimenti l'errore resterebbe muto.
    state.shared.loading = false;
    state.shared.yt.setActive(true);
    setErr(state, msg, ytdlp_missing);
    state.shared.file_changed = true;
}

const ResolveError = error{ YtDlpMissing, Timeout, Canceled, NotRunnable, NotPlayable, NoUrl, OutOfMemory };

fn resolveErrMsg(e: ResolveError) []const u8 {
    const tr = i18n.tr();
    return switch (e) {
        error.YtDlpMissing => missingYtDlpMsg(),
        error.Timeout => tr.yt_err_resolve_timeout,
        error.Canceled => tr.yt_err_resolve_canceled,
        error.NotRunnable => tr.yt_err_not_runnable,
        error.NotPlayable => tr.yt_err_not_playable,
        error.NoUrl => tr.yt_err_no_url,
        error.OutOfMemory => tr.fx_err_oom,
    };
}

/// Una chiamata yt-dlp → titolo, URL video (DASH, altezza ≤ `height`) + URL
/// audio (o uno solo muxed) e URL dei sottotitoli it/en. I sottotitoli in
/// modalità simulata non costano richieste: escono dalla stessa estrazione.
/// Il grosso del tempo (secondi) è la JS challenge di YouTube risolta da yt-dlp
/// con deno: per questo la card selezionata si risolve in anticipo (prefetch).
fn resolve(gpa: std.mem.Allocator, io: std.Io, id: []const u8, height: u32, cancel: ?*const std.atomic.Value(bool)) ResolveError!Resolved {
    var r: Resolved = .{ .id = .{}, .height = height, .at_ms = 0, .out = &.{}, .title = "", .vurl = "", .aurl = "", .subs = "" };
    if (!r.id.set(id)) return error.NoUrl;

    const exe = ytdlp.find(gpa, io) orelse return error.YtDlpMissing;
    defer gpa.free(exe);
    const url = try std.fmt.allocPrint(gpa, "https://www.youtube.com/watch?v={s}", .{id});
    defer gpa.free(url);

    // Selettore formato dalla qualità scelta nei chip dell'overlay.
    var fmt_buf: [48]u8 = undefined;
    const fmt_sel = std.fmt.bufPrint(&fmt_buf, "bv*[height<={d}]+ba/b", .{height}) catch "bv*[height<=720]+ba/b";
    // A parità di risoluzione e fps, il codec che la GPU decodifica in hardware
    // (altrimenti yt-dlp sceglie AV1/VP9 anche dove finirebbero in software).
    var sort_buf: [48]u8 = undefined;
    const sort: ?[]const u8 = if (hwdec_caps.get()) |caps| hwdec_caps.ytdlpSort(&sort_buf, caps, height) else null;

    // Righe in uscita: titolo, 1-2 URL (`--print urls` = `-g`), "subs:it=… en=…".
    // (Le chiavi col trattino, tipo en-orig, il template di yt-dlp non le legge.)
    var argv_buf: [20][]const u8 = undefined;
    var argc: usize = 0;
    const head = [_][]const u8{
        exe,            "--no-warnings",     "--no-playlist",
        "--print",      "%(title).96s",      "--print",
        "urls",         "--print",           "subs:it=%(requested_subtitles.it.url|)s en=%(requested_subtitles.en.url|)s",
        "--write-subs", "--write-auto-subs", "--sub-langs",
        "it,en",        "--sub-format",      "vtt",
    };
    for (head) |a| {
        argv_buf[argc] = a;
        argc += 1;
    }
    if (sort) |srt| {
        argv_buf[argc] = "-S";
        argv_buf[argc + 1] = srt;
        argc += 2;
    }
    argv_buf[argc] = "-f";
    argv_buf[argc + 1] = fmt_sel;
    argv_buf[argc + 2] = url;
    argc += 3;
    const argv = argv_buf[0..argc];
    // Sempre la variante interrompibile, anche senza annullamento: il gruppo di
    // processi proprio fa sì che un timeout termini anche deno, non solo yt-dlp.
    const never: std.atomic.Value(bool) = .init(false);
    var res = decoder_mod.runCaptureCancel(gpa, argv, 60_000, cancel orelse &never) catch |e| return switch (e) {
        error.Timeout => error.Timeout,
        error.Canceled => error.Canceled,
        else => error.NotRunnable,
    };
    errdefer res.deinit(gpa);
    if (res.exit_code != 0) return error.NotPlayable;

    const o = try ytdlp.parseOutput(res.stdout);
    r.title = o.title;
    r.vurl = o.vurl;
    r.aurl = o.aurl;
    r.subs = o.subs;
    r.out = res.stdout;
    r.at_ms = zicro.widget.nowMs();
    return r;
}

/// Il prefetch di (`id`, `height`) se è pronto e fresco; se è ancora in volo lo
/// aspetta (meglio che lanciare un secondo yt-dlp identico). null = da risolvere.
fn takeResolved(state: *GuiAppState, id: []const u8, height: u32) ?Resolved {
    // Il prefetch ha il suo timeout (60 s, vedi `resolve`): oltre, qualcosa non va.
    var waited_ms: u32 = 0;
    while (waited_ms < 65_000) : (waited_ms += 50) {
        {
            state.shared.mutex.lockUncancelable(state.io);
            defer state.shared.mutex.unlock(state.io);
            const yt = &state.shared.yt;
            if (yt.pf) |*p| if (p.fresh(id, height)) {
                const r = p.*;
                yt.pf = null;
                return r;
            };
            const in_flight = yt.pf_busy and yt.pf_tried.eql(id) and yt.pf_tried_h == height;
            if (!in_flight) return null;
        }
        state.io.sleep(.fromMilliseconds(50), .awake) catch return null;
    }
    return null;
}

/// Da chiamare a ogni draw dell'overlay (con `shared.mutex`): se la card
/// selezionata non è ancora risolta e nessun prefetch è in volo, ne avvia uno.
/// Uno alla volta: scorrendo la griglia, alla fine del prefetch corrente si
/// riparte dalla card selezionata in quel momento (il worker chiede un redraw).
pub fn tickPrefetch(state: *GuiAppState) void {
    if (comptime !has_video) return;
    const yt = &state.shared.yt;
    // Durante un'apertura il motore l'ha già preparato `startOpen`.
    if (!yt.isActive() or yt.opening) return;
    // Overlay aperto = probabile apertura in arrivo: un motore mpv già pronto
    // (il video in corso tiene occupato il suo) risparmia ~0,5 s al primo frame.
    // Una volta per selezione (vedi `prewarm_sel`).
    if (yt.prewarm_sel != yt.sel) {
        yt.prewarm_sel = yt.sel;
        videomod.prewarmEngine(state.gpa);
    }
    if (yt.pf_busy) return;
    const cards = shown(yt);
    if (yt.sel < 0 or yt.sel >= @as(i32, @intCast(cards.len))) return;
    const id = cards[@intCast(yt.sel)].id;
    const height = streamHeight(state);
    if (yt.pf_tried.eql(id) and yt.pf_tried_h == height) return;
    if (yt.pf) |*p| if (p.fresh(id, height)) return;
    var idb: IdBuf = .{};
    if (!idb.set(id)) return;
    const cancel = state.gpa.create(std.atomic.Value(bool)) catch return;
    cancel.* = .init(false);
    yt.pf_busy = true;
    yt.pf_cancel = cancel;
    yt.pf_tried = idb;
    yt.pf_tried_h = height;
    const t = std.Thread.spawn(.{}, prefetchWorker, .{ state, idb, height, cancel }) catch {
        yt.pf_busy = false;
        yt.pf_cancel = null;
        state.gpa.destroy(cancel);
        return;
    };
    t.detach();
}

/// Interrompe il prefetch in volo se non è (`id`, `height`): chi apre un altro
/// video non deve contendersi rete e CPU con una risoluzione ormai inutile.
/// Con `shared.mutex` acquisito.
fn cancelOtherPrefetch(yt: *YtState, id: []const u8, height: u32) void {
    if (!yt.pf_busy) return;
    if (yt.pf_tried.eql(id) and yt.pf_tried_h == height) return;
    if (yt.pf_cancel) |c| c.store(true, .release);
}

/// Prende possesso di `cancel` (lo libera dopo averlo staccato da `YtState`).
fn prefetchWorker(state: *GuiAppState, id: IdBuf, height: u32, cancel: *std.atomic.Value(bool)) void {
    var r_opt: ?Resolved = resolve(state.gpa, state.io, id.get(), height, cancel) catch null;
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const yt = &state.shared.yt;
    yt.pf_busy = false;
    yt.pf_cancel = null;
    // Annullato: si potrà ritentare se la card torna selezionata.
    if (cancel.load(.acquire)) yt.pf_tried = .{};
    state.gpa.destroy(cancel);
    if (r_opt) |*r| {
        if (yt.pf) |*old| old.deinit(state.gpa);
        yt.pf = r.*;
        r_opt = null;
    }
    // Un redraw: se intanto la selezione è cambiata, `tickPrefetch` riparte.
    state.shared.file_changed = true;
}

/// Thread di apertura: risolve lo stream (dal prefetch se pronto, altrimenti
/// con yt-dlp, vedi `resolve`). Con `title_opt == null` (apertura da link) il
/// titolo è quello di yt-dlp. Con `resume_s > 0` (cambio qualità) la
/// riproduzione riparte da lì. Il container libav viene aperto QUI, fuori dal
/// lock (rete: secondi); solo lo swap dello stato avviene sotto `mutex`.
/// Prende possesso di `id` e `title_opt`.
fn openWorker(state: *GuiAppState, id: []u8, title_opt: ?[]u8, resume_s: f64, height: u32, gen: u32) void {
    defer state.gpa.free(id);
    if (comptime !has_video) {
        if (title_opt) |t| state.gpa.free(t);
        return;
    }

    var from_pf = true;
    var res: Resolved = takeResolved(state, id, height) orelse blk: {
        from_pf = false;
        break :blk resolve(state.gpa, state.io, id, height, null) catch |e| {
            if (title_opt) |t| state.gpa.free(t);
            finishOpenErr(state, gen, resolveErrMsg(e), e == error.YtDlpMissing);
            return;
        };
    };
    defer res.deinit(state.gpa);

    // Mai vuoto: `source` = `.youtube` con titolo è ciò che dice «c'è uno stream aperto».
    const title: []u8 = title: {
        if (title_opt) |t| {
            if (t.len > 0) break :title t;
            state.gpa.free(t);
        }
        break :title state.gpa.dupe(u8, if (res.title.len > 0) res.title else "YouTube") catch {
            finishOpenErr(state, gen, i18n.tr().fx_err_oom, false);
            return;
        };
    };

    // Apre il container in uno stato LOCALE: niente lock durante l'handshake di
    // rete. Lo swap col player corrente avviene dopo, sotto `mutex`.
    var local: videomod.VideoState = .{};
    const first = videomod.setupStream(&local, res.vurl, res.aurl, resume_s, state.gpa) catch |e| retry: {
        // URL dal prefetch rifiutati (scaduti, rete cambiata): si risolve da capo.
        if (from_pf) {
            res.deinit(state.gpa);
            res.out = &.{};
            if (resolve(state.gpa, state.io, id, height, null)) |fresh_res| {
                res = fresh_res;
                local = .{};
                if (videomod.setupStream(&local, res.vurl, res.aurl, resume_s, state.gpa)) |f| break :retry f else |_| {}
            } else |_| {}
        }
        state.gpa.free(title);
        finishOpenErr(state, gen, @errorName(e), false);
        return;
    };
    const vurl = res.vurl;
    const sub_urls: []u8 = state.gpa.dupe(u8, res.subs) catch &[_]u8{};

    // Prepara tutte le allocazioni FUORI dal lock (`PreparedInstall` + `id_copy`):
    // il commit sotto `shared.mutex` è infallibile.
    var inst = nav.prepareStreamInstall(state, local, first, vurl, res.aurl, title) catch {
        state.gpa.free(sub_urls);
        state.shared.mutex.lockUncancelable(state.io);
        state.shared.yt.opening = false;
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
        return;
    };
    const id_copy: ?[]u8 = state.gpa.dupe(u8, id) catch null;
    var id_owned = id_copy;
    defer if (id_owned) |x| state.gpa.free(x);

    // Se la coda non è ancora stata caricata (es. avvio diretto con
    // `zuer-gui <link>`), la leggiamo dal disco FUORI da `shared.mutex` così al
    // commit possiamo comunque togliere dalla coda il video appena aperto.
    const pre_queue_bytes: ?[]u8 = blk: {
        const already_loaded = lblk: {
            state.shared.mutex.lockUncancelable(state.io);
            defer state.shared.mutex.unlock(state.io);
            break :lblk state.shared.yt.queue_loaded;
        };
        if (already_loaded) break :blk null;
        state.yt_queue_io_mutex.lockUncancelable(state.io);
        defer state.yt_queue_io_mutex.unlock(state.io);
        break :blk readQueueFile(state);
    };
    defer if (pre_queue_bytes) |b| state.gpa.free(b);

    var same_vid = false;
    var release_pdf = false;
    var queue_dirty = false;
    // Proporzioni della sorgente, lette sotto il lock all'install (vedi in fondo).
    var src_aspect: [2]u32 = .{ first.w, first.h };
    var committed = false;
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);

        // Commit unico dello stream tramite `nav.commitInstallLocked` (Fase A3):
        // infallibile per gli stream, verifica generazione, rilascia risorse
        // uscenti e resetta tutti i campi di `Shared` in modo uniforme.
        switch (nav.commitInstallLocked(state, &inst, gen, &release_pdf)) {
            .committed => {
                committed = true;
                const yt = &state.shared.yt;
                same_vid = if (yt.current_id) |cid| std.mem.eql(u8, cid, id) else false;
                if (!same_vid) {
                    if (yt.current_id) |cid| state.gpa.free(cid);
                    yt.current_id = id_owned;
                    id_owned = null;
                    state.shared.yt.freeSubs(state.gpa);
                    yt.subs_on = false;
                }
                state.gpa.free(yt.sub_urls);
                yt.sub_urls = sub_urls; // possesso trasferito
                yt.stream_h = height;
                yt.raise_s = 0;
                yt.prev_pos = -1;
                // Carica in memoria i byte già letti fuori lock se la coda non
                // era ancora stata aperta, poi toglie l'entry appena avviata;
                // il salvataggio atomico gira fuori lock via `saveQueue`.
                if (!yt.queue_loaded) {
                    yt.queue_loaded = true;
                    if (pre_queue_bytes) |bytes| importQueueBytesLocked(state, bytes);
                }
                if (queueIndex(yt, id)) |qi| {
                    removeQueueAt(state, qi);
                    queue_dirty = true;
                }
                yt.opening = false;
                yt.setActive(false); // overlay chiuso: si riapre con `y` (query/risultati restano)
                if (state.video.decoder) |dec| {
                    if (dec.src_w > 0 and dec.src_h > 0) src_aspect = .{ dec.src_w, dec.src_h };
                }
            },
            .superseded, .skipped, .failed => {
                state.shared.yt.opening = false;
                state.shared.file_changed = true;
            },
        }
    }
    inst.deinit(state);
    if (!committed) {
        state.gpa.free(sub_urls);
        return;
    }
    if (release_pdf) decoder_mod.releasePluginCache("pdf", state.io);
    if (queue_dirty) saveQueue(state);

    // La finestra si adatta alle proporzioni reali del video appena aperto
    // (stessa euristica di `nav.resizeToContent`). Fuori dal lock: `requestResize`
    // è thread-safe (differisce al thread finestra) e no-op in fullscreen.
    if (state.win) |w| if (!same_vid) {
        // Proporzioni del video PRIMA del resize, come `nav.resizeToContent`: la
        // finestra applica il blocco anche alla taglia chiesta. Con quelle del
        // contenuto di prima (un'immagine 4:3) la portava a 960×720, e subito
        // dopo il worker, impostando le 16:9, la rimappava una seconda volta a
        // 1109×624: due rimappature di fila, e su sway la finestra a volte non
        // tornava più a schermo. Gli stessi numeri che userà il worker
        // (`src_w`×`src_h`): per lui sarà un no-op.
        w.setContentAspect(src_aspect[0], src_aspect[1]);
        const az = layout_mod.autoZoomForContent(.video, first.w, first.h);
        const size = layout_mod.initialWindowSize(.video, layout_mod.scaleDim(first.w, az), layout_mod.scaleDim(first.h, az));
        w.requestResize(size.w, size.h);
    };
}

// ── Sottotitoli ──────────────────────────────────────────────────────────────

/// Toggle sottotitoli (tasto `c` durante uno stream YouTube): la prima volta li
/// scarica con yt-dlp su un thread (lingua it, poi en, inclusi gli
/// auto-generati); le volte successive accende/spegne quelli già caricati.
/// Con `shared.mutex` acquisito.
pub fn toggleSubs(state: *GuiAppState) void {
    if (comptime !has_video) return;
    const yt = &state.shared.yt;
    if (yt.subs.len > 0) {
        yt.subs_on = !yt.subs_on;
        state.shared.file_changed = true;
        return;
    }
    if (yt.subs_loading) return;
    const cid = yt.current_id orelse return; // il player corrente non è YouTube
    const id = state.gpa.dupe(u8, cid) catch return;
    const urls = state.gpa.dupe(u8, yt.sub_urls) catch {
        state.gpa.free(id);
        return;
    };
    yt.subs_loading = true;
    const t = std.Thread.spawn(.{}, subsWorker, .{ state, id, urls }) catch {
        state.gpa.free(id);
        state.gpa.free(urls);
        yt.subs_loading = false;
        return;
    };
    t.detach();
}

/// Thread sottotitoli: il VTT finisce nella cache
/// (`~/.cache/zuer/ytsubs/<id>.<lingua>.vtt`), lo si parsa in cue e si installa
/// solo se il video corrente è ancora `id`. Prende possesso di `id` e `urls`.
fn subsWorker(state: *GuiAppState, id: []u8, urls: []u8) void {
    defer state.gpa.free(id);
    defer state.gpa.free(urls);
    const cues = fetchSubs(state, id, urls) catch |e| {
        std.debug.print("[yt] sottotitoli non disponibili: {s}\n", .{@errorName(e)});
        finishSubs(state, id, null);
        return;
    };
    finishSubs(state, id, cues);
}

fn finishSubs(state: *GuiAppState, id: []const u8, cues_opt: ?[]SubCue) void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const yt = &state.shared.yt;
    yt.subs_loading = false;
    const still = if (yt.current_id) |cid| std.mem.eql(u8, cid, id) else false;
    const cues = cues_opt orelse return;
    if (!still or cues.len == 0) {
        for (cues) |c| state.gpa.free(c.text);
        state.gpa.free(cues);
        return;
    }
    state.shared.yt.freeSubs(state.gpa);
    yt.subs = cues;
    yt.subs_on = true;
    state.shared.file_changed = true;
}

/// Scarica (o riusa dalla cache) il VTT del video e lo parsa in cue. Prima gli
/// URL già noti dall'apertura (`urls`, "it=URL en=URL": una GET con curl, meno
/// di un secondo), poi, se mancano o falliscono, una estrazione yt-dlp intera.
fn fetchSubs(state: *GuiAppState, id: []const u8, urls: []const u8) ![]SubCue {
    const gpa = state.gpa;
    const dir = diskcache.cacheDir(gpa, "ytsubs") orelse return error.NoCacheDir;
    defer gpa.free(dir);

    // Cache su disco: un VTT già scaricato per questo id evita la rete.
    var vtt_path = findSubFile(gpa, state.io, dir, id);
    if (vtt_path == null) vtt_path = curlSubs(gpa, state.io, dir, id, urls);
    if (vtt_path == null) {
        const exe = ytdlp.find(gpa, state.io) orelse return error.YtDlpMissing;
        defer gpa.free(exe);
        const url = try std.fmt.allocPrint(gpa, "https://www.youtube.com/watch?v={s}", .{id});
        defer gpa.free(url);
        const out_tpl = try std.fmt.allocPrint(gpa, "{s}/%(id)s.%(ext)s", .{dir});
        defer gpa.free(out_tpl);
        var res = try decoder_mod.runCaptureTimeout(gpa, &.{
            exe,            "--no-warnings",     "--no-playlist", "--skip-download",
            "--write-subs", "--write-auto-subs", "--sub-langs",   "it,en,en-orig",
            "--sub-format", "vtt/best",          "-o",            out_tpl,
            url,
        }, 40_000);
        res.deinit(gpa);
        vtt_path = findSubFile(gpa, state.io, dir, id);
    }
    const path = vtt_path orelse return error.NoSubtitles;
    defer gpa.free(path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(state.io, path, gpa, .limited(8 << 20));
    defer gpa.free(raw);
    return yt_vtt.parse(gpa, raw);
}

/// Scarica il primo VTT disponibile fra gli URL "lingua=URL" (in ordine di
/// preferenza) in `<dir>/<id>.<lingua>.vtt`. Ritorna il percorso (posseduto).
fn curlSubs(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, id: []const u8, urls: []const u8) ?[]u8 {
    if (!std.fs.path.isAbsolute(dir)) return null; // rename/delete *Absolute
    var it = std.mem.tokenizeScalar(u8, urls, ' ');
    while (it.next()) |field| {
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        const lang = field[0..eq];
        const url = field[eq + 1 ..];
        if (lang.len == 0 or !std.mem.startsWith(u8, url, "https://")) continue;
        // Scarica su un .part e rinomina: un file troncato non entra in cache.
        const path = std.fmt.allocPrint(gpa, "{s}/{s}.{s}.vtt", .{ dir, id, lang }) catch return null;
        const part = std.fmt.allocPrint(gpa, "{s}.part", .{path}) catch {
            gpa.free(path);
            return null;
        };
        defer gpa.free(part);
        const ok = blk: {
            var dl = decoder_mod.runCaptureTimeout(gpa, &.{ "curl", "-fsSL", "-m", "15", "-o", part, url }, 20_000) catch break :blk false;
            defer dl.deinit(gpa);
            break :blk dl.exit_code == 0;
        };
        if (ok) {
            if (std.Io.Dir.renameAbsolute(part, path, io)) |_| return path else |_| {}
        }
        std.Io.Dir.deleteFileAbsolute(io, part) catch {};
        gpa.free(path);
    }
    return null;
}

/// Cerca nella cache un `<id>.<lingua>.vtt`, preferendo it → en → altro.
/// Ritorna il percorso completo (posseduto) o null.
fn findSubFile(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, id: []const u8) ?[]u8 {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?[]u8 = null;
    var best_rank: u8 = 255;
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        if (!std.mem.startsWith(u8, name, id) or name.len <= id.len + 4) continue;
        if (name[id.len] != '.' or !std.mem.endsWith(u8, name, ".vtt")) continue;
        const lang = name[id.len + 1 .. name.len - 4];
        const rank: u8 = if (std.mem.startsWith(u8, lang, "it")) 0 else if (std.mem.startsWith(u8, lang, "en")) 1 else 2;
        if (rank < best_rank) {
            const full = std.fs.path.join(gpa, &.{ dir, name }) catch continue;
            if (best) |b| gpa.free(b);
            best = full;
            best_rank = rank;
        }
    }
    return best;
}

/// Testo del sottotitolo attivo a `pos_s`, o null. L'indice dell'ultimo cue è
/// cacheato: il lookup del frame successivo riparte da lì (i cue sono ordinati).
/// Con `shared.mutex` acquisito; la slice è valida finché i sub non cambiano.
pub fn currentSubText(state: *GuiAppState, pos_s: f64) ?[]const u8 {
    const yt = &state.shared.yt;
    if (!yt.subs_on) return null;
    return yt_vtt.findCue(yt.subs, &yt.sub_idx, pos_s);
}
