//! Rasterizzazione PDF in-process su Linux via `dlopen` di `libpoppler-glib` e
//! `libcairo`: elimina `fork+exec` di `pdftoppm`/`pdfinfo` e i ~34 MB di I/O su
//! `/tmp` per pagina. Se le librerie mancano (o `ZUER_PDF_POPPLER_CLI=1`) torna
//! `error.Unavailable` e `pdf.zig` ripiega trasparentemente su `pdftoppm`.

const std = @import("std");
const builtin = @import("builtin");
const doc_cache_mod = @import("pdf_doc_cache.zig");
const decoder = @import("decoder");

pub const Stamp = doc_cache_mod.Stamp;
pub const SearchRect = decoder.PdfSearchRect;
const enabled = builtin.os.tag == .linux and builtin.abi != .android;

pub const Scale = union(enum) { dpi: u32, fit: u32 };
pub const Rendered = struct { width: usize, height: usize, pixels: []align(4) u8, total_pages: usize };

const GError = extern struct {
    domain: u32,
    code: c_int,
    message: ?[*:0]const u8,
};

const GList = extern struct {
    data: ?*anyopaque,
    next: ?*GList,
    prev: ?*GList,
};

const PopplerRectangle = extern struct {
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
};

const POPPLER_FIND_DEFAULT: c_uint = 0;
const POPPLER_FIND_CASE_SENSITIVE: c_uint = 1 << 0;

const POPPLER_ERROR_ENCRYPTED: c_int = 1;
const CAIRO_FORMAT_RGB24: c_int = 1;
const RTLD_LAZY: c_int = 1;
const RTLD_LOCAL: c_int = 0;

const Api = struct {
    docNewFromFile: *const fn ([*:0]const u8, ?[*:0]const u8, *?*GError) callconv(.c) ?*anyopaque,
    docGetNPages: *const fn (*anyopaque) callconv(.c) c_int,
    docGetPage: *const fn (*anyopaque, c_int) callconv(.c) ?*anyopaque,
    pageGetSize: *const fn (*anyopaque, *f64, *f64) callconv(.c) void,
    pageRender: *const fn (*anyopaque, *anyopaque) callconv(.c) void,
    popplerErrorQuark: *const fn () callconv(.c) u32,
    gObjectUnref: *const fn (*anyopaque) callconv(.c) void,
    gErrorFree: *const fn (*GError) callconv(.c) void,
    /// Simboli opzionali per la ricerca testuale (#70): se assenti nella
    /// libreria di sistema i PDF si aprono comunque, solo la ricerca è disattivata.
    pageFindTextWithOptions: ?*const fn (*anyopaque, [*:0]const u8, c_uint) callconv(.c) ?*GList,
    rectangleFree: ?*const fn (*PopplerRectangle) callconv(.c) void,
    gListFree: ?*const fn (*GList) callconv(.c) void,

    cairoSurfaceCreate: *const fn (c_int, c_int, c_int) callconv(.c) ?*anyopaque,
    cairoSurfaceDestroy: *const fn (*anyopaque) callconv(.c) void,
    cairoSurfaceFlush: *const fn (*anyopaque) callconv(.c) void,
    cairoSurfaceGetData: *const fn (*anyopaque) callconv(.c) ?[*]const u8,
    cairoSurfaceGetStride: *const fn (*anyopaque) callconv(.c) c_int,
    cairoCreate: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
    cairoDestroy: *const fn (*anyopaque) callconv(.c) void,
    cairoSetSourceRgb: *const fn (*anyopaque, f64, f64, f64) callconv(.c) void,
    cairoPaint: *const fn (*anyopaque) callconv(.c) void,
    cairoScale: *const fn (*anyopaque, f64, f64) callconv(.c) void,
};

var state: std.atomic.Value(u8) = .init(0); // 0=uninit, 1=loading, 2=ok, 3=missing
var api_table: Api = undefined;

fn dlOpen(name: [*:0]const u8) ?*anyopaque {
    if (comptime !enabled) return null;
    const c = struct {
        extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
    };
    return c.dlopen(name, RTLD_LAZY | RTLD_LOCAL);
}

fn dlSym(comptime T: type, handle: *anyopaque, name: [*:0]const u8) ?T {
    if (comptime !enabled) return null;
    const c = struct {
        extern "c" fn dlsym(h: *anyopaque, sym: [*:0]const u8) ?*anyopaque;
    };
    const p = c.dlsym(handle, name) orelse return null;
    return @ptrCast(@alignCast(p));
}

fn getApi() ?*const Api {
    if (comptime !enabled) return null;
    if (std.c.getenv("ZUER_PDF_POPPLER_CLI") != null) return null;
    while (true) {
        switch (state.load(.acquire)) {
            2 => return &api_table,
            3 => return null,
            0 => {
                if (state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                    const ok = blk: {
                        const pop = dlOpen("libpoppler-glib.so.8") orelse dlOpen("libpoppler-glib.so") orelse break :blk false;
                        const cai = dlOpen("libcairo.so.2") orelse dlOpen("libcairo.so") orelse break :blk false;
                        api_table = .{
                            .docNewFromFile = dlSym(@TypeOf(api_table.docNewFromFile), pop, "poppler_document_new_from_file") orelse break :blk false,
                            .docGetNPages = dlSym(@TypeOf(api_table.docGetNPages), pop, "poppler_document_get_n_pages") orelse break :blk false,
                            .docGetPage = dlSym(@TypeOf(api_table.docGetPage), pop, "poppler_document_get_page") orelse break :blk false,
                            .pageGetSize = dlSym(@TypeOf(api_table.pageGetSize), pop, "poppler_page_get_size") orelse break :blk false,
                            .pageRender = dlSym(@TypeOf(api_table.pageRender), pop, "poppler_page_render") orelse break :blk false,
                            .popplerErrorQuark = dlSym(@TypeOf(api_table.popplerErrorQuark), pop, "poppler_error_quark") orelse break :blk false,
                            .gObjectUnref = dlSym(@TypeOf(api_table.gObjectUnref), pop, "g_object_unref") orelse break :blk false,
                            .gErrorFree = dlSym(@TypeOf(api_table.gErrorFree), pop, "g_error_free") orelse break :blk false,
                            .pageFindTextWithOptions = dlSym(@TypeOf(api_table.pageFindTextWithOptions.?), pop, "poppler_page_find_text_with_options"),
                            .rectangleFree = dlSym(@TypeOf(api_table.rectangleFree.?), pop, "poppler_rectangle_free"),
                            .gListFree = dlSym(@TypeOf(api_table.gListFree.?), pop, "g_list_free"),
                            .cairoSurfaceCreate = dlSym(@TypeOf(api_table.cairoSurfaceCreate), cai, "cairo_image_surface_create") orelse break :blk false,
                            .cairoSurfaceDestroy = dlSym(@TypeOf(api_table.cairoSurfaceDestroy), cai, "cairo_surface_destroy") orelse break :blk false,
                            .cairoSurfaceFlush = dlSym(@TypeOf(api_table.cairoSurfaceFlush), cai, "cairo_surface_flush") orelse break :blk false,
                            .cairoSurfaceGetData = dlSym(@TypeOf(api_table.cairoSurfaceGetData), cai, "cairo_image_surface_get_data") orelse break :blk false,
                            .cairoSurfaceGetStride = dlSym(@TypeOf(api_table.cairoSurfaceGetStride), cai, "cairo_image_surface_get_stride") orelse break :blk false,
                            .cairoCreate = dlSym(@TypeOf(api_table.cairoCreate), cai, "cairo_create") orelse break :blk false,
                            .cairoDestroy = dlSym(@TypeOf(api_table.cairoDestroy), cai, "cairo_destroy") orelse break :blk false,
                            .cairoSetSourceRgb = dlSym(@TypeOf(api_table.cairoSetSourceRgb), cai, "cairo_set_source_rgb") orelse break :blk false,
                            .cairoPaint = dlSym(@TypeOf(api_table.cairoPaint), cai, "cairo_paint") orelse break :blk false,
                            .cairoScale = dlSym(@TypeOf(api_table.cairoScale), cai, "cairo_scale") orelse break :blk false,
                        };
                        break :blk true;
                    };
                    state.store(if (ok) 2 else 3, .release);
                    return if (ok) &api_table else null;
                }
            },
            else => std.atomic.spinLoopHint(),
        }
    }
}

/// Converte un percorso assoluto POSIX in URI `file://…` con percent-encoding RFC 3986.
fn pathToFileUri(gpa: std.mem.Allocator, abs_path: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    const hex = "0123456789ABCDEF";
    for (abs_path) |b| {
        const unreserved = (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or
            (b >= '0' and b <= '9') or b == '-' or b == '.' or b == '_' or b == '~' or b == '/';
        if (unreserved) {
            try out.append(gpa, b);
        } else {
            try out.appendSlice(gpa, &.{ '%', hex[b >> 4], hex[b & 0x0F] });
        }
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

const CachedDoc = struct {
    api: *const Api,
    doc: *anyopaque,
};

fn closeCachedDoc(d: CachedDoc) void {
    d.api.gObjectUnref(d.doc);
}

var doc_cache: doc_cache_mod.DocCache(CachedDoc, closeCachedDoc, false) = .{};

/// Rilascia gli handle `PopplerDocument*` in cache (`wait = false` su
/// navigazione, `wait = true` prima del `dlclose`).
pub fn releaseCache(wait: bool) void {
    if (wait) doc_cache.clear() else doc_cache.clearAsync();
}

fn openDoc(api: *const Api, gpa: std.mem.Allocator, abs_path: []const u8) !CachedDoc {
    if (abs_path.len == 0 or abs_path[0] != '/') return error.Unavailable;
    const uri = try pathToFileUri(gpa, abs_path);
    defer gpa.free(uri);
    var gerr: ?*GError = null;
    const doc = api.docNewFromFile(uri.ptr, null, &gerr) orelse {
        if (gerr) |e| {
            const encrypted = e.domain == api.popplerErrorQuark() and e.code == POPPLER_ERROR_ENCRYPTED;
            api.gErrorFree(e);
            if (encrypted) return error.PdfEncrypted;
        }
        return error.PdfOpenFailed;
    };
    return .{ .api = api, .doc = doc };
}

pub fn pageCount(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp) !usize {
    const api = getApi() orelse return error.Unavailable;
    const lease = try doc_cache.acquire(abs_path, stamp, openDoc, .{ api, gpa, abs_path });
    const n = api.docGetNPages(lease.handle.doc);
    if (n <= 0) {
        doc_cache.invalidateLease(lease);
        return error.PdfOpenFailed;
    }
    doc_cache.releaseLease(lease);
    return @intCast(n);
}

pub fn render(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, page_1based: usize, scale: Scale, max_dim: usize, max_bytes: usize) !Rendered {
    const api = getApi() orelse return error.Unavailable;

    // Il mutex della cache protegge solo la tabella degli slot: apertura,
    // rendering della pagina e chiusura di eventuali handle privati/evictati
    // girano fuori lock (se il documento è già in uso da un altro thread,
    // `acquire` apre un handle privato distinto così due thread non toccano mai
    // lo stesso `PopplerDocument*`).
    const lease = try doc_cache.acquire(abs_path, stamp, openDoc, .{ api, gpa, abs_path });
    var doc_invalid = false;
    defer if (doc_invalid) doc_cache.invalidateLease(lease) else doc_cache.releaseLease(lease);

    const n_pages_c = api.docGetNPages(lease.handle.doc);
    if (n_pages_c <= 0) {
        doc_invalid = true;
        return error.PdfOpenFailed;
    }
    const total: usize = @intCast(n_pages_c);
    if (page_1based == 0 or page_1based > total) return error.NoPagesRendered;
    const page = api.docGetPage(lease.handle.doc, @intCast(page_1based - 1)) orelse return error.NoPagesRendered;
    defer api.gObjectUnref(page);

    var pw: f64 = 0;
    var ph: f64 = 0;
    api.pageGetSize(page, &pw, &ph);
    if (pw <= 0 or ph <= 0 or !std.math.isFinite(pw) or !std.math.isFinite(ph)) {
        doc_invalid = true;
        return error.PdfOpenFailed;
    }

    const factor: f64 = switch (scale) {
        .dpi => |d| @as(f64, @floatFromInt(d)) / 72.0,
        .fit => |f| @as(f64, @floatFromInt(f)) / @max(pw, ph),
    };
    const w_f = @round(pw * factor);
    const h_f = @round(ph * factor);
    if (w_f < 2 or h_f < 2 or w_f > @as(f64, @floatFromInt(max_dim)) or h_f > @as(f64, @floatFromInt(max_dim)))
        return error.PdfPageTooLarge;
    const w: usize = @intFromFloat(w_f);
    const h: usize = @intFromFloat(h_f);
    const rgba_len = std.math.mul(usize, w * h, 4) catch return error.PdfPageTooLarge;
    if (rgba_len > max_bytes) return error.PdfPageTooLarge;

    const surf = api.cairoSurfaceCreate(CAIRO_FORMAT_RGB24, @intCast(w), @intCast(h)) orelse return error.OutOfMemory;
    defer api.cairoSurfaceDestroy(surf);
    const cr = api.cairoCreate(surf) orelse return error.OutOfMemory;
    defer api.cairoDestroy(cr);

    // Sfondo bianco come pdftoppm/CoreGraphics/PDFium.
    api.cairoSetSourceRgb(cr, 1.0, 1.0, 1.0);
    api.cairoPaint(cr);
    api.cairoScale(cr, w_f / pw, h_f / ph);
    api.pageRender(page, cr);
    api.cairoSurfaceFlush(surf);

    const data = api.cairoSurfaceGetData(surf) orelse return error.PdfToPpmFailed;
    const stride_c = api.cairoSurfaceGetStride(surf);
    if (stride_c < @as(c_int, @intCast(w * 4))) return error.PdfToPpmFailed;
    const stride: usize = @intCast(stride_c);

    const rgba = try gpa.alignedAlloc(u8, .@"4", rgba_len);
    errdefer gpa.free(rgba);
    // CAIRO_FORMAT_RGB24 su little-endian: word u32 = 0x00RRGGBB → byte [B, G, R, X].
    // Convertiamo direttamente in RGBA32 [R, G, B, 255] allineato a 4.
    for (0..h) |y| {
        const srow = data + y * stride;
        const drow = rgba[y * w * 4 ..][0 .. w * 4];
        for (0..w) |x| {
            drow[x * 4 + 0] = srow[x * 4 + 2];
            drow[x * 4 + 1] = srow[x * 4 + 1];
            drow[x * 4 + 2] = srow[x * 4 + 0];
            drow[x * 4 + 3] = 255;
        }
    }
    return .{ .width = w, .height = h, .pixels = rgba, .total_pages = total };
}

/// Normalizza un rettangolo in coordinate pagina Poppler (punti PDF, origine
/// in basso a sinistra, nello spazio `pw × ph` già ruotato e croppato da
/// `poppler_page_get_size`) in `[0, 1]` con origine in alto a sinistra.
pub fn normalizePopplerRect(x1: f64, y1: f64, x2: f64, y2: f64, pw: f64, ph: f64) ?SearchRect {
    if (!(pw > 0 and ph > 0) or !std.math.isFinite(pw) or !std.math.isFinite(ph)) return null;
    if (!std.math.isFinite(x1) or !std.math.isFinite(y1) or !std.math.isFinite(x2) or !std.math.isFinite(y2)) return null;
    const lx0 = std.math.clamp(@min(x1, x2) / pw, 0.0, 1.0);
    const lx1 = std.math.clamp(@max(x1, x2) / pw, 0.0, 1.0);
    const ly0 = std.math.clamp((ph - @max(y1, y2)) / ph, 0.0, 1.0);
    const ly1 = std.math.clamp((ph - @min(y1, y2)) / ph, 0.0, 1.0);
    if (lx1 <= lx0 or ly1 <= ly0) return null;
    return .{
        .x0 = @floatCast(lx0),
        .y0 = @floatCast(ly0),
        .x1 = @floatCast(lx1),
        .y1 = @floatCast(ly1),
    };
}

/// Cerca `query` (UTF-8) nella singola pagina `page_1based` usando il lease
/// `DocCache` (rilasciato prima del ritorno, così non blocca il rendering di
/// altre pagine). Ritorna i rettangoli normalizzati `0..1` (origine in alto a
/// sinistra, già nell'orientamento renderizzato); il chiamante li libera con
/// `gpa.free`. Se i simboli di ricerca mancano nella libreria ritorna
/// `error.Unsupported` senza compromettere il rendering.
pub fn searchPage(
    gpa: std.mem.Allocator,
    abs_path: []const u8,
    stamp: Stamp,
    page_1based: usize,
    query: []const u8,
    case_sensitive: bool,
) ![]SearchRect {
    if (query.len == 0) return &.{};
    const api = getApi() orelse return error.Unsupported;
    const find_fn = api.pageFindTextWithOptions orelse return error.Unsupported;
    const rect_free = api.rectangleFree orelse return error.Unsupported;
    const list_free = api.gListFree orelse return error.Unsupported;

    const query_z = try gpa.dupeSentinel(u8, query, 0);
    defer gpa.free(query_z);

    const lease = try doc_cache.acquire(abs_path, stamp, openDoc, .{ api, gpa, abs_path });
    var doc_invalid = false;
    defer if (doc_invalid) doc_cache.invalidateLease(lease) else doc_cache.releaseLease(lease);

    const n_pages_c = api.docGetNPages(lease.handle.doc);
    if (n_pages_c <= 0) {
        doc_invalid = true;
        return error.PdfOpenFailed;
    }
    const total: usize = @intCast(n_pages_c);
    if (page_1based == 0 or page_1based > total) return &.{};
    const page = api.docGetPage(lease.handle.doc, @intCast(page_1based - 1)) orelse return &.{};
    defer api.gObjectUnref(page);

    var pw: f64 = 0;
    var ph: f64 = 0;
    api.pageGetSize(page, &pw, &ph);
    if (pw <= 0 or ph <= 0 or !std.math.isFinite(pw) or !std.math.isFinite(ph)) {
        doc_invalid = true;
        return error.PdfOpenFailed;
    }

    const flags: c_uint = if (case_sensitive) POPPLER_FIND_CASE_SENSITIVE else POPPLER_FIND_DEFAULT;
    const head = find_fn(page, query_z.ptr, flags) orelse return &.{};
    defer {
        var cur: ?*GList = head;
        while (cur) |node| : (cur = node.next) {
            if (node.data) |raw| rect_free(@ptrCast(@alignCast(raw)));
        }
        list_free(head);
    }

    var out: std.ArrayList(SearchRect) = .empty;
    errdefer out.deinit(gpa);
    var cur: ?*GList = head;
    var match_id: u32 = 0;
    while (cur) |node| : (cur = node.next) {
        const raw = node.data orelse continue;
        const r: *const PopplerRectangle = @ptrCast(@alignCast(raw));
        if (normalizePopplerRect(r.x1, r.y1, r.x2, r.y2, pw, ph)) |nr| {
            var item = nr;
            item.match_id = match_id;
            match_id += 1;
            try out.append(gpa, item);
        }
    }
    return out.toOwnedSlice(gpa);
}

test "normalizePopplerRect: converte coordinate PDF basso-sinistra in 0..1 alto-sinistra" {
    // Pagina 600x800: box in alto a sinistra in punti PDF = y in [700, 740], x in [60, 180].
    const r = normalizePopplerRect(60, 700, 180, 740, 600, 800).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), r.x0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.30), r.x1, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.075), r.y0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), r.y1, 1e-5);

    // Coordinate invertite o leggermente fuori pagina vengono clampate senza NaN.
    const c = normalizePopplerRect(620, 10, 540, -5, 600, 800).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.90), c.x0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.00), c.x1, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9875), c.y0, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.00), c.y1, 1e-5);

    // Rettangoli degeneri o dimensioni non valide ritornano null.
    try std.testing.expect(normalizePopplerRect(10, 10, 10, 20, 600, 800) == null);
    try std.testing.expect(normalizePopplerRect(10, 10, 20, 20, 0, 800) == null);
}
