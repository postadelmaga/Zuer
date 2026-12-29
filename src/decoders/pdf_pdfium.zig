//! Rasterizzazione PDF su Windows con PDFium (il motore PDF di Chromium, BSD-3 /
//! Apache-2.0): Windows non ha né poppler né un motore PDF di sistema con un'API C
//! (Windows.Data.Pdf è WinRT asincrono), quindi `pdfium.dll` viaggia nel pacchetto
//! accanto a zuer-gui.exe, scaricata con hash verificato da scripts/fetch-pdfium.sh.
//!
//! Stessa interfaccia del ramo CoreGraphics (pdf_coregraphics.zig): `pageCount` e
//! `render`, pixel RGB 8 bit, `NoPagesRendered` per una pagina oltre la fine (il
//! chiamante clampa e riprova). La DLL si apre a runtime al primo PDF — un processo
//! che non apre PDF non la carica — e solo dalla cartella dell'app o da System32,
//! mai dalla cartella corrente (LOAD_LIBRARY_SEARCH_DEFAULT_DIRS).
//!
//! PDFium NON è thread-safe (fpdfview.h: "None of the PDFium APIs are thread-safe"):
//! il plugin è chiamato da più worker insieme (pagina corrente, prefetch, miniature),
//! quindi OGNI chiamata passa da un unico SRWLOCK. Ogni operazione apre e chiude il
//! proprio documento: nessun handle sopravvive al lock.

const std = @import("std");
const doc_cache_mod = @import("pdf_doc_cache.zig");
const decoder = @import("decoder");

pub const Stamp = doc_cache_mod.Stamp;
pub const SearchRect = decoder.PdfSearchRect;

/// Oltre 128 MiB non carichiamo il PDF in RAM per la cache: ripieghiamo su
/// `FPDF_LoadDocument` aperto e chiuso nella singola chiamata, così il file su
/// Windows non resta mai bloccato fra un cambio pagina e l'altro.
const max_cached_file_bytes: usize = 128 * 1024 * 1024;

pub const Scale = union(enum) {
    /// Punti per pollice (`-r` di pdftoppm).
    dpi: u32,
    /// Lato lungo della pagina in pixel (`-scale-to` di pdftoppm).
    fit: u32,
};

pub const Raster = struct { width: usize, height: usize, pixels: []align(4) u8 };

const FPDF_DOCUMENT = *opaque {};
const FPDF_PAGE = *opaque {};
const FPDF_BITMAP = *opaque {};
const FPDF_TEXTPAGE = *opaque {};
const FPDF_SCHHANDLE = *opaque {};
const FPDF_MATCHCASE: c_ulong = 0x00000001;

/// FPDF_LIBRARY_CONFIG versione 2: niente percorsi font extra (si usano i font di
/// sistema), niente V8 (la build distribuita è senza JavaScript né XFA).
const LibraryConfig = extern struct {
    version: c_int = 2,
    user_font_paths: ?[*]const ?[*:0]const u8 = null,
    isolate: ?*anyopaque = null,
    v8_embedder_slot: c_uint = 0,
};

const FPDF_ERR_PASSWORD: c_ulong = 4;
const FPDF_ERR_SECURITY: c_ulong = 5;
const FPDF_ANNOT: c_int = 0x01;
const FPDF_REVERSE_BYTE_ORDER: c_int = 0x10; // RGBA invece del BGRA nativo di Windows
const FPDFBitmap_BGRA: c_int = 4; // 4 byte per pixel: con REVERSE_BYTE_ORDER è RGBA

// FPDF_CALLCONV è __stdcall su Win32, che su x86-64 coincide con la convenzione C.
const Api = struct {
    FPDF_InitLibraryWithConfig: *const fn (*const LibraryConfig) callconv(.c) void,
    FPDF_LoadDocument: *const fn ([*:0]const u8, ?[*:0]const u8) callconv(.c) ?FPDF_DOCUMENT,
    FPDF_LoadMemDocument: *const fn (*const anyopaque, c_int, ?[*:0]const u8) callconv(.c) ?FPDF_DOCUMENT,
    FPDF_GetLastError: *const fn () callconv(.c) c_ulong,
    FPDF_CloseDocument: *const fn (FPDF_DOCUMENT) callconv(.c) void,
    FPDF_GetPageCount: *const fn (FPDF_DOCUMENT) callconv(.c) c_int,
    FPDF_LoadPage: *const fn (FPDF_DOCUMENT, c_int) callconv(.c) ?FPDF_PAGE,
    FPDF_ClosePage: *const fn (FPDF_PAGE) callconv(.c) void,
    FPDF_GetPageWidthF: *const fn (FPDF_PAGE) callconv(.c) f32,
    FPDF_GetPageHeightF: *const fn (FPDF_PAGE) callconv(.c) f32,
    FPDFBitmap_CreateEx: *const fn (c_int, c_int, c_int, ?*anyopaque, c_int) callconv(.c) ?FPDF_BITMAP,
    FPDFBitmap_FillRect: *const fn (FPDF_BITMAP, c_int, c_int, c_int, c_int, c_ulong) callconv(.c) c_int,
    FPDFBitmap_Destroy: *const fn (FPDF_BITMAP) callconv(.c) void,
    FPDF_RenderPageBitmap: *const fn (FPDF_BITMAP, FPDF_PAGE, c_int, c_int, c_int, c_int, c_int, c_int) callconv(.c) void,
};

/// Simboli opzionali di PDFium per la ricerca testuale (`fpdf_text.h`): se uno
/// manca nella DLL, `pdfium.dll` resta usabile per aprire e renderizzare i PDF.
const SearchApi = struct {
    FPDFText_LoadPage: *const fn (FPDF_PAGE) callconv(.c) ?FPDF_TEXTPAGE,
    FPDFText_ClosePage: *const fn (FPDF_TEXTPAGE) callconv(.c) void,
    FPDFText_FindStart: *const fn (FPDF_TEXTPAGE, [*:0]const u16, c_ulong, c_int) callconv(.c) ?FPDF_SCHHANDLE,
    FPDFText_FindNext: *const fn (FPDF_SCHHANDLE) callconv(.c) c_int,
    FPDFText_FindClose: *const fn (FPDF_SCHHANDLE) callconv(.c) void,
    FPDFText_GetSchResultIndex: *const fn (FPDF_SCHHANDLE) callconv(.c) c_int,
    FPDFText_GetSchCount: *const fn (FPDF_SCHHANDLE) callconv(.c) c_int,
    FPDFText_CountRects: *const fn (FPDF_TEXTPAGE, c_int, c_int) callconv(.c) c_int,
    FPDFText_GetRect: *const fn (FPDF_TEXTPAGE, c_int, *f64, *f64, *f64, *f64) callconv(.c) c_int,
    FPDF_PageToDevice: *const fn (FPDF_PAGE, c_int, c_int, c_int, c_int, c_int, f64, f64, *c_int, *c_int) callconv(.c) void,
};

extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    sec: ?*anyopaque,
    disp: u32,
    flags: u32,
    tmpl: ?*anyopaque,
) callconv(.winapi) isize;
extern "kernel32" fn GetFileSizeEx(h: isize, out_size: *i64) callconv(.winapi) c_int;
extern "kernel32" fn ReadFile(h: isize, buf: [*]u8, to_read: u32, read_out: *u32, ov: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(h: isize) callconv(.winapi) c_int;

const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS: u32 = 0x00001000;
const INVALID_HANDLE_VALUE: isize = -1;
const GENERIC_READ: u32 = 0x80000000;
const FILE_SHARE_ALL: u32 = 0x00000001 | 0x00000002 | 0x00000004; // READ | WRITE | DELETE
const OPEN_EXISTING: u32 = 3;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;

var api: ?Api = null;
var search_api: ?SearchApi = null;
var api_failed = false;

/// Nome della DLL: sovrascrivibile solo per le prove (`ZUER_PDFIUM=none` simula il
/// pacchetto senza PDFium e verifica il messaggio d'errore).
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// Da chiamare sotto `doc_cache.lock()`. La DLL resta caricata fino all'uscita
/// del processo (`FPDF_DestroyLibrary` non serve: le risorse globali muoiono col processo).
fn getApi() !*const Api {
    if (api) |*a| return a;
    if (api_failed) return error.PdfiumUnavailable;
    api_failed = true; // finché non riesce del tutto
    if (getenv("ZUER_PDFIUM")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "none")) return error.PdfiumUnavailable;
    }
    const name = std.unicode.utf8ToUtf16LeStringLiteral("pdfium.dll");
    const mod = LoadLibraryExW(name, null, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS) orelse return error.PdfiumUnavailable;
    var a: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |fname, T| {
        const p = GetProcAddress(mod, fname) orelse return error.PdfiumUnavailable;
        @field(a, fname) = @as(T, @ptrCast(@alignCast(p)));
    }
    const cfg: LibraryConfig = .{};
    a.FPDF_InitLibraryWithConfig(&cfg);
    // Simboli opzionali di ricerca testuale: l'assenza non fa fallire getApi.
    search_api = blk: {
        var sa: SearchApi = undefined;
        inline for (@typeInfo(SearchApi).@"struct".field_names, @typeInfo(SearchApi).@"struct".field_types) |fname, T| {
            const p = GetProcAddress(mod, fname) orelse break :blk null;
            @field(sa, fname) = @as(T, @ptrCast(@alignCast(p)));
        }
        break :blk sa;
    };
    api = a;
    api_failed = false;
    return &api.?;
}

/// Legge l'intero file con condivisione READ|WRITE|DELETE e chiude subito
/// l'HANDLE Windows: così il file su disco non resta mai bloccato finché il
/// documento resta nella cache in memoria (`FPDF_LoadMemDocument`).
fn readFileForCache(abs_path: []const u8) !?[]u8 {
    var wbuf: [4096]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], abs_path) catch return error.PdfOpenFailed;
    wbuf[wlen] = 0;
    const h = CreateFileW(wbuf[0..wlen :0].ptr, GENERIC_READ, FILE_SHARE_ALL, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (h == INVALID_HANDLE_VALUE) return error.PdfOpenFailed;
    defer _ = CloseHandle(h);

    var sz64: i64 = 0;
    if (GetFileSizeEx(h, &sz64) == 0 or sz64 <= 0) return error.PdfOpenFailed;
    if (sz64 > max_cached_file_bytes) return null; // troppo grande per il buffer in cache
    const sz: usize = @intCast(sz64);

    // Allocato con `c_allocator` (sopravvive alla richiesta singola).
    const buf = std.heap.c_allocator.alloc(u8, sz) catch return null;
    errdefer std.heap.c_allocator.free(buf);
    var off: usize = 0;
    while (off < sz) {
        const chunk: u32 = @intCast(@min(sz - off, 16 * 1024 * 1024));
        var got: u32 = 0;
        if (ReadFile(h, buf.ptr + off, chunk, &got, null) == 0 or got == 0) return error.PdfOpenFailed;
        off += got;
    }
    return buf;
}

const Doc = struct {
    a: *const Api,
    doc: FPDF_DOCUMENT,
    /// Buffer del file in RAM quando aperto via `FPDF_LoadMemDocument` (posseduto
    /// dallo slot e liberato dopo `FPDF_CloseDocument`). `null` solo sul ripiego
    /// non cachato `FPDF_LoadDocument` per file > 128 MiB.
    mem: ?[]u8 = null,

    fn openMem(abs_path: []const u8) !Doc {
        const a = try getApi();
        const mem = (try readFileForCache(abs_path)) orelse return error.TooLargeForMemCache;
        errdefer std.heap.c_allocator.free(mem);
        const doc = a.FPDF_LoadMemDocument(mem.ptr, @intCast(mem.len), null) orelse return switch (a.FPDF_GetLastError()) {
            FPDF_ERR_PASSWORD, FPDF_ERR_SECURITY => error.PdfEncrypted,
            else => error.PdfOpenFailed,
        };
        return .{ .a = a, .doc = doc, .mem = mem };
    }

    fn openDirect(gpa: std.mem.Allocator, abs_path: []const u8) !Doc {
        const a = try getApi();
        const pz = try gpa.dupeSentinel(u8, abs_path, 0);
        defer gpa.free(pz);
        const doc = a.FPDF_LoadDocument(pz.ptr, null) orelse return switch (a.FPDF_GetLastError()) {
            FPDF_ERR_PASSWORD, FPDF_ERR_SECURITY => error.PdfEncrypted,
            else => error.PdfOpenFailed,
        };
        return .{ .a = a, .doc = doc, .mem = null };
    }

    fn close(self: Doc) void {
        self.a.FPDF_CloseDocument(self.doc);
        if (self.mem) |m| std.heap.c_allocator.free(m);
    }
};

/// Un solo mutex (SRWLOCK dentro `doc_cache`) serializza TUTTO l'uso di PDFium
/// (non thread-safe) e la cache dei documenti: nessun rischio di deadlock.
var doc_cache: doc_cache_mod.DocCache(Doc, Doc.close, true) = .{};

/// Rilascia gli handle `FPDF_DOCUMENT` e i buffer in cache (`wait = false` non
/// blocca il thread finestra durante un rendering pesante; `wait = true` attende
/// davvero prima del `dlclose`).
pub fn releaseCache(wait: bool) void {
    if (wait) doc_cache.clear() else doc_cache.clearAsync();
}

fn acquireDocLocked(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp) !doc_cache_mod.DocCache(Doc, Doc.close, true).Lease {
    return doc_cache.acquireLocked(abs_path, stamp, Doc.openMem, .{abs_path}) catch |err| switch (err) {
        error.TooLargeForMemCache => .{ .handle = try Doc.openDirect(gpa, abs_path), .slot = null },
        else => return err,
    };
}

pub fn pageCount(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp) !usize {
    defer doc_cache.ensureReaper();
    doc_cache.lock();
    defer doc_cache.unlock();
    const lease = try acquireDocLocked(gpa, abs_path, stamp);
    const n = lease.handle.a.FPDF_GetPageCount(lease.handle.doc);
    if (n <= 0) {
        doc_cache.invalidateLeaseLocked(lease);
        return error.PdfNoPages;
    }
    doc_cache.releaseLeaseLocked(lease);
    return @intCast(n);
}

/// Rende la pagina `page` (1-based). `max_bytes` e `max_side` sono i tetti di
/// pdf.zig contro un MediaBox ostile: verificati PRIMA di allocare.
pub fn render(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, page: usize, scale: Scale, max_side: usize, max_bytes: usize) !Raster {
    defer doc_cache.ensureReaper();
    doc_cache.lock();
    defer doc_cache.unlock();
    const lease = try acquireDocLocked(gpa, abs_path, stamp);
    var doc_invalid = false;
    defer if (doc_invalid) doc_cache.invalidateLeaseLocked(lease) else doc_cache.releaseLeaseLocked(lease);

    const a = lease.handle.a;
    const total_c = a.FPDF_GetPageCount(lease.handle.doc);
    if (total_c <= 0) {
        doc_invalid = true;
        return error.PdfNoPages;
    }
    const total: usize = @intCast(total_c);
    if (page < 1 or page > total) return error.NoPagesRendered;
    const pg = a.FPDF_LoadPage(lease.handle.doc, @intCast(page - 1)) orelse return error.NoPagesRendered;
    defer a.FPDF_ClosePage(pg);

    // Larghezza/altezza in punti GIÀ ruotate secondo /Rotate (CropBox ∩ MediaBox),
    // e FPDF_RenderPageBitmap con rotate=0 applica la /Rotate della pagina: stesso
    // orientamento di pdftoppm e CoreGraphics.
    const ow: f64 = a.FPDF_GetPageWidthF(pg);
    const oh: f64 = a.FPDF_GetPageHeightF(pg);
    if (!(ow > 0 and oh > 0)) {
        doc_invalid = true;
        return error.PdfBadPage;
    }

    const s: f64 = switch (scale) {
        .dpi => |dpi| @as(f64, @floatFromInt(dpi)) / 72.0,
        .fit => |side| @as(f64, @floatFromInt(side)) / @max(ow, oh),
    };
    // Come pdftoppm (e il ramo CoreGraphics): per eccesso, senza la riga in più
    // dovuta all'errore di arrotondamento (792 × 150/72 = 1650,000…01).
    const wf = @ceil(ow * s - 1e-6);
    const hf = @ceil(oh * s - 1e-6);
    if (!(wf >= 1 and hf >= 1) or wf > @as(f64, @floatFromInt(max_side)) or hf > @as(f64, @floatFromInt(max_side)))
        return error.PdfPageTooLarge;
    const w: usize = @intFromFloat(wf);
    const h: usize = @intFromFloat(hf);
    const rgba_len = std.math.mul(usize, w * h, 4) catch return error.PdfPageTooLarge;
    if (rgba_len > max_bytes) return error.PdfPageTooLarge;

    // PDFium disegna DIRETTAMENTE nel buffer finale RGBA32 allineato a 4
    // (stride w*4): nessuna bitmap intermedia né conversione RGB→RGBA.
    const rgba = try gpa.alignedAlloc(u8, .@"4", rgba_len);
    errdefer gpa.free(rgba);
    const bmp = a.FPDFBitmap_CreateEx(@intCast(w), @intCast(h), FPDFBitmap_BGRA, rgba.ptr, @intCast(w * 4)) orelse
        return error.PdfRenderFailed;
    defer a.FPDFBitmap_Destroy(bmp);
    // Fondo bianco opaco: la pagina PDF è trasparente dove non disegna nulla.
    _ = a.FPDFBitmap_FillRect(bmp, 0, 0, @intCast(w), @intCast(h), 0xFFFFFFFF);
    a.FPDF_RenderPageBitmap(bmp, pg, 0, 0, @intCast(w), @intCast(h), 0, FPDF_ANNOT | FPDF_REVERSE_BYTE_ORDER);
    // Garantisce A = 255 anche su pagine con blend mode insoliti.
    for (0..w * h) |i| rgba[i * 4 + 3] = 255;
    return .{ .width = w, .height = h, .pixels = rgba };
}

/// Cerca `query` (UTF-8) nella singola pagina `page` (1-based) acquisendo e
/// rilasciando il lock PDFium per questa sola pagina, così il rendering di una
/// pagina richiesta dall'utente può inserirsi fra una pagina cercata e l'altra.
/// Le coordinate di `FPDFText_GetRect` (spazio pagina PDF) sono trasformate via
/// `FPDF_PageToDevice(..., rotate=0)` nello stesso spazio della pagina
/// renderizzata (con `/Rotate` e `CropBox` già applicati), normalizzate in `[0, 1]`.
pub fn searchPage(
    gpa: std.mem.Allocator,
    abs_path: []const u8,
    stamp: Stamp,
    page: usize,
    query: []const u8,
    case_sensitive: bool,
) ![]SearchRect {
    if (query.len == 0) return &.{};
    const q16 = try std.unicode.utf8ToUtf16LeAllocZ(gpa, query);
    defer gpa.free(q16);

    defer doc_cache.ensureReaper();
    doc_cache.lock();
    defer doc_cache.unlock();

    _ = try getApi();
    const sa = search_api orelse return error.Unsupported;

    const lease = try acquireDocLocked(gpa, abs_path, stamp);
    var doc_invalid = false;
    defer if (doc_invalid) doc_cache.invalidateLeaseLocked(lease) else doc_cache.releaseLeaseLocked(lease);

    const a = lease.handle.a;
    const total_c = a.FPDF_GetPageCount(lease.handle.doc);
    if (total_c <= 0) {
        doc_invalid = true;
        return error.PdfNoPages;
    }
    const total: usize = @intCast(total_c);
    if (page < 1 or page > total) return &.{};
    const pg = a.FPDF_LoadPage(lease.handle.doc, @intCast(page - 1)) orelse return &.{};
    defer a.FPDF_ClosePage(pg);

    const tp = sa.FPDFText_LoadPage(pg) orelse return &.{};
    defer sa.FPDFText_ClosePage(tp);

    const flags: c_ulong = if (case_sensitive) FPDF_MATCHCASE else 0;
    const sch = sa.FPDFText_FindStart(tp, q16.ptr, flags, 0) orelse return &.{};
    defer sa.FPDFText_FindClose(sch);

    var out: std.ArrayList(SearchRect) = .empty;
    errdefer out.deinit(gpa);
    const dev_scale: c_int = 10_000;
    const inv_scale: f32 = 1.0 / @as(f32, @floatFromInt(dev_scale));
    var match_id: u32 = 0;
    while (sa.FPDFText_FindNext(sch) != 0) {
        const idx = sa.FPDFText_GetSchResultIndex(sch);
        const cnt = sa.FPDFText_GetSchCount(sch);
        if (cnt <= 0) continue;
        const n_rects = sa.FPDFText_CountRects(tp, idx, cnt);
        if (n_rects <= 0) continue;
        var added_any = false;
        var ri: c_int = 0;
        while (ri < n_rects) : (ri += 1) {
            var left: f64 = 0;
            var top: f64 = 0;
            var right: f64 = 0;
            var bottom: f64 = 0;
            if (sa.FPDFText_GetRect(tp, ri, &left, &top, &right, &bottom) == 0) continue;
            var dx0: c_int = 0;
            var dy0: c_int = 0;
            var dx1: c_int = 0;
            var dy1: c_int = 0;
            sa.FPDF_PageToDevice(pg, 0, 0, dev_scale, dev_scale, 0, left, top, &dx0, &dy0);
            sa.FPDF_PageToDevice(pg, 0, 0, dev_scale, dev_scale, 0, right, bottom, &dx1, &dy1);
            const x0 = std.math.clamp(@as(f32, @floatFromInt(@min(dx0, dx1))) * inv_scale, 0.0, 1.0);
            const x1 = std.math.clamp(@as(f32, @floatFromInt(@max(dx0, dx1))) * inv_scale, 0.0, 1.0);
            const y0 = std.math.clamp(@as(f32, @floatFromInt(@min(dy0, dy1))) * inv_scale, 0.0, 1.0);
            const y1 = std.math.clamp(@as(f32, @floatFromInt(@max(dy0, dy1))) * inv_scale, 0.0, 1.0);
            if (x1 <= x0 or y1 <= y0) continue;
            try out.append(gpa, .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1, .match_id = match_id });
            added_any = true;
        }
        if (added_any) match_id += 1;
    }
    return out.toOwnedSlice(gpa);
}
