//! Stato e tipi puri della ricerca e riproduzione YouTube (#85).
//!
//! Nessuna dipendenza da `gui_state.zig`, `nav.zig`, `yt_backend.zig` o
//! `yt_search.zig`: questo modulo è la foglia dati condivisa da `GuiAppState`
//! e dai moduli YouTube senza introdurre dipendenze circolari.

const std = @import("std");
const zicro = @import("zicro");
const card_grid = @import("card_grid.zig");
const ytdlp = @import("ytdlp.zig");
const yt_vtt = @import("yt_vtt.zig");

/// Un risultato di ricerca o voce in coda (stringhe e miniatura possedute).
pub const Result = struct {
    id: []u8,
    title: []u8,
    duration: []u8,
    channel: []u8,
    /// Miniatura RGBA (vuota finché il thumb worker non la installa).
    thumb_rgba: []align(4) u8 = &.{},
    thumb_w: u32 = 0,
    thumb_h: u32 = 0,
    /// Un thumb worker ha già preso in carico questa miniatura.
    claimed: bool = false,
};

/// Altezze video selezionabili (chips nell'overlay); indice in `YtState.quality`.
/// 0 = Auto: l'altezza la sceglie `yt_queue.autoHeight` dalla vista.
pub const quality_heights = [_]u32{ 0, 360, 480, 720, 1080 };
pub const quality_labels = [_][]const u8{ "Auto", "360p", "480p", "720p", "1080p" };

/// Un sottotitolo: intervallo in secondi e testo (posseduto).
pub const SubCue = yt_vtt.SubCue;

const QueryEdit = zicro.line_edit.LineEdit(256);

pub const Move = struct { word: bool, extend: bool };

pub const QueryOp = union(enum) {
    insert: []const u8,
    backspace: bool,
    delete: bool,
    left: Move,
    right: Move,
    home: bool,
    end: bool,
    select_all,
    cut,
};

/// Finestra di non-ritentativo dopo una caduta dello stream (ms).
pub const fail_retry_ms: i64 = 30_000;

/// Oltre questa età un prefetch non si usa: gli URL googlevideo valgono ~6 h,
/// ma un margine largo evita sorprese (cambio di rete/IP).
const prefetch_max_age_ms: i64 = 20 * 60 * 1000;

/// Id video in un buffer fisso (gli id YouTube sono di 11 caratteri).
pub const IdBuf = struct {
    buf: [16]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const IdBuf) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *IdBuf, id: []const u8) bool {
        if (id.len > self.buf.len) return false;
        @memcpy(self.buf[0..id.len], id);
        self.len = @intCast(id.len);
        return true;
    }

    pub fn eql(self: *const IdBuf, id: []const u8) bool {
        return self.len > 0 and std.mem.eql(u8, self.get(), id);
    }
};

/// Esito di una risoluzione yt-dlp: stdout posseduto e slice al suo interno.
pub const Resolved = struct {
    id: IdBuf,
    height: u32,
    /// `zicro.widget.nowMs()` alla risoluzione (gli URL scadono dopo ore).
    at_ms: i64,
    out: []u8,
    title: []const u8,
    vurl: []const u8,
    aurl: []const u8,
    /// "it=URL en=URL" (campi vuoti possibili), o "".
    subs: []const u8,

    pub fn deinit(self: *Resolved, gpa: std.mem.Allocator) void {
        gpa.free(self.out);
    }

    pub fn fresh(self: *const Resolved, id: []const u8, height: u32) bool {
        return self.height == height and self.id.eql(id) and
            zicro.widget.nowMs() - self.at_ms < prefetch_max_age_ms;
    }
};

/// Stato dell'overlay YouTube, dentro `GuiAppState.Shared` (ogni accesso sotto
/// `shared.mutex`, tranne `isActive()` usato per saltare il lock nei callback).
pub const YtState = struct {
    active_flag: std.atomic.Value(bool) = .init(false),
    query: QueryEdit = .{},
    results: []Result = &.{},
    sel: i32 = -1,
    scroll: card_grid.GridScroll = .{},
    grid_cols: i32 = 3,
    last_grid_w: u32 = 0,
    last_grid_cols: i32 = 0,
    searching: bool = false,
    opening: bool = false,
    err: ?[]u8 = null,
    gen: u32 = 0,
    swallow_text: bool = false,
    follow_sel: bool = false,
    quality: u8 = 0,
    stream_h: u32 = 0,
    raise_s: f32 = 0,
    raise_view_h: u32 = 0,
    queue: std.ArrayList(Result) = .empty,
    queue_loaded: bool = false,
    show_queue: bool = false,
    prev_pos: f64 = -1,
    current_id: ?[]u8 = null,
    subs: []SubCue = &.{},
    subs_on: bool = false,
    subs_loading: bool = false,
    sub_idx: usize = 0,
    sub_urls: []u8 = &.{},
    pf: ?Resolved = null,
    pf_busy: bool = false,
    pf_cancel: ?*std.atomic.Value(bool) = null,
    pf_tried: IdBuf = .{},
    pf_tried_h: u32 = 0,
    prewarm_sel: i32 = -2,
    fail_reopen_ms: i64 = 0,

    pub fn isActive(yt: *const YtState) bool {
        return yt.active_flag.load(.acquire);
    }

    pub fn setActive(yt: *YtState, v: bool) void {
        yt.active_flag.store(v, .release);
    }

    /// Libera i sottotitoli caricati.
    pub fn freeSubs(yt: *YtState, gpa: std.mem.Allocator) void {
        for (yt.subs) |c| gpa.free(c.text);
        gpa.free(yt.subs);
        yt.subs = &.{};
        yt.sub_idx = 0;
    }

    /// Il player corrente non è più lo stream YouTube: invalida id e sottotitoli.
    pub fn clearCurrentStream(yt: *YtState, gpa: std.mem.Allocator) void {
        if (yt.current_id) |cid| gpa.free(cid);
        yt.current_id = null;
        yt.stream_h = 0;
        yt.prev_pos = -1;
        yt.freeSubs(gpa);
        yt.subs_on = false;
        gpa.free(yt.sub_urls);
        yt.sub_urls = &.{};
    }

    /// Libera tutto lo stato posseduto (a fine processo).
    pub fn deinit(yt: *YtState, gpa: std.mem.Allocator) void {
        freeResults(gpa, yt.results);
        yt.results = &.{};
        if (yt.err) |e| gpa.free(e);
        yt.err = null;
        for (yt.queue.items) |r| freeResult(gpa, r);
        yt.queue.deinit(gpa);
        yt.clearCurrentStream(gpa);
        if (yt.pf) |*p| p.deinit(gpa);
        yt.pf = null;
    }
};

pub fn freeResult(gpa: std.mem.Allocator, r: Result) void {
    gpa.free(r.id);
    gpa.free(r.title);
    gpa.free(r.duration);
    gpa.free(r.channel);
    gpa.free(r.thumb_rgba);
}

pub fn freeResults(gpa: std.mem.Allocator, results: []Result) void {
    for (results) |r| freeResult(gpa, r);
    gpa.free(results);
}

/// Le card della griglia: la coda o i risultati della ricerca.
pub fn shown(yt: *YtState) []Result {
    return if (yt.show_queue) yt.queue.items else yt.results;
}

/// Indice in coda (0-based) o null.
pub fn queueIndex(yt: *const YtState, id: []const u8) ?usize {
    for (yt.queue.items, 0..) |r, i| {
        if (std.mem.eql(u8, r.id, id)) return i;
    }
    return null;
}

/// Posizione in coda (1-based) per il badge sulle card, o 0 se non è in coda.
pub fn queuePos(yt: *const YtState, id: []const u8) usize {
    return if (queueIndex(yt, id)) |i| i + 1 else 0;
}

/// L'errore mostrato è "yt-dlp non trovato" (la riga di stato porta al download).
pub fn missingShown(yt: *const YtState) bool {
    const e = yt.err orelse return false;
    return !yt.opening and std.mem.eql(u8, e, ytdlp.missing_msg);
}

/// Riga di stato sotto i chip: errore, apertura in corso o coda vuota.
pub fn hasStatus(yt: *const YtState) bool {
    return yt.err != null or yt.opening or (yt.show_queue and yt.queue.items.len == 0);
}

/// Estrae l'id video (11 caratteri) da un link YouTube: `youtube.com/watch?v=…`,
/// `youtu.be/…`, `/shorts/…`, `/live/…`, `/embed/…` (con o senza `https://`,
/// `www.`/`m.`/`music.`, parametri extra). null se non è un link video YouTube.
pub fn videoIdFromUrl(url: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, url, " \t\r\n<>");
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    }
    for ([_][]const u8{ "www.", "m.", "music." }) |p| {
        if (std.mem.startsWith(u8, s, p)) {
            s = s[p.len..];
            break;
        }
    }
    if (std.mem.startsWith(u8, s, "youtu.be/")) {
        return validVideoId(s["youtu.be/".len..]);
    }
    const yt_prefix = if (std.mem.startsWith(u8, s, "youtube.com/"))
        "youtube.com/"
    else if (std.mem.startsWith(u8, s, "youtube-nocookie.com/"))
        "youtube-nocookie.com/"
    else
        return null;
    const path = s[yt_prefix.len..];
    for ([_][]const u8{ "shorts/", "live/", "embed/", "v/" }) |p| {
        if (std.mem.startsWith(u8, path, p)) return validVideoId(path[p.len..]);
    }
    if (std.mem.startsWith(u8, path, "watch")) {
        const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
        var it = std.mem.splitScalar(u8, path[q + 1 ..], '&');
        while (it.next()) |param| {
            if (std.mem.startsWith(u8, param, "v=")) return validVideoId(param[2..]);
        }
    }
    return null;
}

/// Id video valido: esattamente 11 caratteri `[A-Za-z0-9_-]` in testa a `rest`
/// (ciò che segue — `?t=…`, `#…`, `/` — viene ignorato).
pub fn validVideoId(rest: []const u8) ?[]const u8 {
    var end: usize = 0;
    while (end < rest.len) : (end += 1) {
        const c = rest[end];
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) break;
    }
    if (end != 11) return null;
    return rest[0..11];
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "videoIdFromUrl riconosce i formati YouTube e rifiuta il resto" {
    try testing.expectEqualStrings("dQw4w9WgXcQ", videoIdFromUrl("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42").?);
    try testing.expectEqualStrings("dQw4w9WgXcQ", videoIdFromUrl("https://youtu.be/dQw4w9WgXcQ?si=abc").?);
    try testing.expectEqualStrings("dQw4w9WgXcQ", videoIdFromUrl("m.youtube.com/shorts/dQw4w9WgXcQ").?);
    try testing.expectEqualStrings("dQw4w9WgXcQ", videoIdFromUrl("https://music.youtube.com/watch?feature=share&v=dQw4w9WgXcQ").?);
    try testing.expect(videoIdFromUrl("https://example.com/watch?v=dQw4w9WgXcQ") == null);
    try testing.expect(videoIdFromUrl("https://youtu.be/troppo_corto") == null);
    try testing.expect(videoIdFromUrl("non un link") == null);
}

test "shown e queuePos lavorano su risultati e coda" {
    const gpa = testing.allocator;
    var yt: YtState = .{};
    defer yt.deinit(gpa);

    try yt.queue.append(gpa, .{
        .id = try gpa.dupe(u8, "abcdefghijk"),
        .title = try gpa.dupe(u8, "Uno"),
        .duration = try gpa.dupe(u8, "1:00"),
        .channel = try gpa.dupe(u8, "Ch"),
    });
    try testing.expectEqual(@as(usize, 1), queuePos(&yt, "abcdefghijk"));
    try testing.expectEqual(@as(usize, 0), queuePos(&yt, "xxxxxxxxxxx"));
    try testing.expectEqual(@as(usize, 0), shown(&yt).len);
    yt.show_queue = true;
    try testing.expectEqual(@as(usize, 1), shown(&yt).len);
}
