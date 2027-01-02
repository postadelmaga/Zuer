//! Plugin PDF: rasterizza la pagina richiesta con `pdftoppm` (poppler-utils).
//! Nessuna dipendenza a build-time: poppler è richiesto solo a runtime, con
//! errore chiaro se manca.
//!
//! Il costo dominante è il subprocess (~1,7 s per una pagina vettoriale A3
//! apribile a 200 DPI), e prima veniva pagato per intero a OGNI cambio pagina,
//! preceduto da un `pdfinfo` per il conteggio. Tre livelli lo tagliano:
//!   1. tier COARSE (`zuer_decode_coarse`): `-scale-to 1024`, ~6× più veloce e
//!      senza `pdfinfo`, mostrato come anteprima mentre il full arriva;
//!   2. conteggio pagine MEMOIZZATO per (realpath, mtime, size) — i cambi
//!      pagina non rilanciano `pdfinfo`, e alla prima apertura `pdftoppm` parte
//!      PRIMA (il conteggio serve solo alla navigazione);
//!   3. cache su disco delle pagine già renderizzate in `~/.cache/zuer/pdf`
//!      (chiave: file + dpi/scala + pagina) → riapertura senza subprocess.
//! I pixel, infine, si leggono direttamente nel buffer finale (header PPM in
//! una letturina a parte), senza la copia da ~34 MB che faceva il vecchio
//! `parsePpm` in place.

const std = @import("std");
const builtin = @import("builtin");
const decoder = @import("decoder");
const dc = decoder.diskcache;
const doc_cache = @import("pdf_doc_cache.zig");
const ImageData = decoder.ImageData;
const Decoded = decoder.Decoded;

/// Motore di rasterizzazione: CoreGraphics su macOS (di sistema, vedi
/// pdf_coregraphics.zig), PDFium su Windows (DLL nel pacchetto, vedi
/// pdf_pdfium.zig), poppler (`pdftoppm`/`pdfinfo`) su Linux. Il resto del plugin
/// (frammento #page=N, clamp, memo del conteggio, cache su disco) è comune.
const Engine = enum { poppler, coregraphics, pdfium };
const engine: Engine = switch (builtin.os.tag) {
    .macos => .coregraphics,
    .windows => .pdfium,
    else => .poppler,
};
const cg = if (engine == .coregraphics) @import("pdf_coregraphics.zig") else struct {};
const pf = if (engine == .pdfium) @import("pdf_pdfium.zig") else struct {};
const pop_inproc = if (engine == .poppler) @import("pdf_poppler.zig") else struct {};

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern fn rmdir(path: [*:0]const u8) c_int;
extern fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
extern fn unlink(filename: [*:0]const u8) c_int;

// I/O su file via libc (come le altre syscall del plugin): dentro un plugin
// dinamico l'`io` dell'host si blocca, quindi niente std.Io qui.
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;

const O_RDONLY: c_int = 0;

// Iterazione directory via libc: serve per ripulire i file pagina residui
// prima di rmdir.
const DIR = opaque {};
const dirent = extern struct {
    d_ino: u64,
    d_off: u64,
    d_reclen: c_ushort,
    d_type: u8,
    d_name: [256]u8,
};
extern fn opendir(name: [*:0]const u8) ?*DIR;
extern fn readdir(dirp: *DIR) ?*dirent;
extern fn closedir(dirp: *DIR) c_int;

/// Lato coarse: `-scale-to N` rasterizza la pagina dentro un box N×N. 1024 è
/// abbastanza per un'anteprima a schermo (e sovrabbondante per una card
/// dell'explorer), ma costa una frazione del rendering a 200 DPI.
const coarse_scale = "1024";

/// Tetto sui pixel RGBA32 di UNA pagina (4/3 del vecchio tetto RGB24 da 256 MiB):
/// un PDF ostile con un MediaBox assurdo non deve poter chiedere allocazioni
/// senza fondo, né via pdftoppm né via un file di cache manomesso.
const max_page_bytes: usize = 350 * 1024 * 1024;
/// Tetto di memoria dichiarato per il ri-render ad alta risoluzione allo zoom
/// profondo (#73): 128 MiB RGBA (~32 MP). Non scrive mai nella cache su disco.
const hires_max_bytes: usize = 128 * 1024 * 1024;

pub fn decode(path: []const u8, io: std.Io, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    return decodeTier(path, io, filename, allocator, false);
}

/// Tier coarse: anteprima progressiva (e miniature dell'explorer). Rende la
/// pagina richiesta a bassa risoluzione e SENZA `pdfinfo`: `total_pages = 0`
/// (sconosciuto), perché il conteggio serve solo alla navigazione, che arriva
/// col tier full subito dopo.
pub fn decodeCoarse(path: []const u8, io: std.Io, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    return decodeTier(path, io, filename, allocator, true);
}

fn decodeTier(path: []const u8, io: std.Io, filename: []const u8, allocator: std.mem.Allocator, coarse: bool) Decoded {
    _ = io; // subprocess e letture file usano libc diretto (decoder.*), non l'io host
    // DPI alto anche nel terminale: con kitty l'immagine viaggia a piena
    // risoluzione e il terminale la scala, quindi più pixel = testo nitido
    // (a 70 DPI risultava sfocato su schermi grandi). La GUI, che consente lo
    // zoom, va ancora più su. Sovrascrivibile con ZUER_PDF_DPI.
    var dpi: []const u8 = "150";
    if (getenv("ZUER_GUI")) |val| {
        if (std.mem.eql(u8, std.mem.span(val), "1")) {
            dpi = "200";
        }
    }
    if (getenv("ZUER_PDF_DPI")) |val| {
        const s = std.mem.span(val);
        // Solo cifre, per non passare argomenti arbitrari a pdftoppm.
        if (s.len > 0 and s.len <= 4 and std.mem.indexOfNone(u8, s, "0123456789") == null) {
            dpi = s;
        }
    }

    const target = decoder.DocTarget.parse(path);
    const clean_path = target.path;
    const page_num: usize = target.pageNumber();

    const clean_filename = decoder.stripFragment(filename);

    return decodeInner(clean_path, clean_filename, dpi, page_num, coarse, allocator) catch |err| {
        // anyerror: l'insieme degli errori cambia col motore (poppler/CoreGraphics).
        const e: anyerror = err;
        const hint = if (e == error.CommandNotFound)
            decoder.tr(.{
                .it = "pdftoppm/pdfinfo non trovati: installa poppler-utils",
                .en = "pdftoppm/pdfinfo not found: install poppler-utils",
            })
        else if (e == error.PdfEncrypted)
            decoder.tr(.{ .it = "documento protetto da password", .en = "password-protected document" })
        else if (e == error.CoreGraphicsUnavailable)
            decoder.tr(.{ .it = "CoreGraphics non disponibile", .en = "CoreGraphics not available" })
        else if (e == error.PdfiumUnavailable)
            decoder.tr(.{
                .it = "pdfium.dll assente o non valida: reinstalla Zuer",
                .en = "pdfium.dll missing or invalid: reinstall Zuer",
            })
        else if (e == error.PdfOpenFailed or e == error.PdfToPpmFailed)
            decoder.tr(.{ .it = "file PDF danneggiato o non valido", .en = "damaged or invalid PDF file" })
        else if (e == error.PdfPageTooLarge)
            decoder.tr(.{ .it = "pagina troppo grande", .en = "page too large" })
        else
            @errorName(err);
        const msg = decoder.allocTr(allocator, .{ .it = "Errore rendering PDF: {s}", .en = "Error rendering PDF: {s}" }, .{hint}) catch "";
        return .{ .err = msg };
    };
}

/// Canonicalizza `path` in un percorso ASSOLUTO con realpath(3) prima di
/// passarlo come argv a un tool esterno: un path relativo che inizia con `-`
/// (es. `zuer ./-r.pdf`) verrebbe altrimenti parsato come opzione da
/// pdfinfo/pdftoppm. Fallback: se realpath fallisce (file sparito nel
/// frattempo), usa il path originale ma prefissato con `./` quando è relativo
/// e inizia con `-`. Il chiamante libera con lo stesso allocator.
fn absPath(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    // PDFium è in processo: nessun argv da proteggere, e `_fullpath` lavorerebbe
    // nella code page ANSI rovinando i percorsi UTF-8 non ASCII.
    if (comptime engine == .pdfium) return gpa.dupe(u8, path);
    const pz = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(pz);
    var buf: [4096]u8 = undefined; // PATH_MAX
    if (realpath(pz.ptr, &buf)) |res|
        return gpa.dupe(u8, std.mem.span(res));
    if (std.mem.startsWith(u8, path, "-"))
        return std.fmt.allocPrint(gpa, "./{s}", .{path});
    return gpa.dupe(u8, path);
}

fn decodeInner(clean_path: []const u8, filename: []const u8, dpi: []const u8, page_num: usize, coarse: bool, allocator: std.mem.Allocator) !Decoded {
    // Path assoluto per i subprocess: mai passare il path utente as-given.
    const abs_path = try absPath(allocator, clean_path);
    defer allocator.free(abs_path);
    const stamp = fileStamp(abs_path);
    const fkey = fileKey(abs_path, stamp);

    var page: usize = if (page_num < 1) 1 else page_num;

    if (coarse) {
        // Il coarse non lancia mai `pdfinfo`, ma se il conteggio è GIÀ noto
        // (memo o cache su disco di un decode full precedente) clampa gratis:
        // evita di sprecare un pdftoppm su una pagina inesistente.
        if (pageCountLookup(fkey)) |known| {
            if (page > known) page = known;
        }
        const key = pageCacheKey(fkey, "-scale-to", coarse_scale, page);
        const p = try renderPage(allocator, abs_path, stamp, key, "-scale-to", coarse_scale, page);
        errdefer allocator.free(p.pixels);
        if (!p.from_cache) cacheWrite(allocator, key, p, 0);
        const name = try decoder.allocTr(allocator, .{ .it = "{s} (pagina {d})", .en = "{s} (page {d})" }, .{ filename, page });
        return .{
            .image = .{
                .width = p.width,
                .height = p.height,
                .pixels = p.pixels,
                .name = name,
                .total_pages = 0, // sconosciuto: il coarse non paga `pdfinfo`
            },
        };
    }

    // Conteggio pagine memoizzato per (realpath, mtime, size): dalla seconda
    // pagina in poi `pdfinfo` non viene più lanciato.
    var total_pages: usize = pageCountLookup(fkey) orelse 0;
    if (total_pages != 0 and page > total_pages) page = total_pages;

    // `pdftoppm` PRIMA di `pdfinfo`: il conteggio serve solo alla navigazione,
    // i pixel sono ciò che l'utente sta aspettando.
    var key = pageCacheKey(fkey, "-r", dpi, page);
    var rendered: ?Page = renderPage(allocator, abs_path, stamp, key, "-r", dpi, page) catch |err| blk: {
        // Senza conteggio non si distingue "pagina oltre la fine" (pdftoppm esce
        // 99 su un range invalido, o non scrive nulla) da un errore vero: solo in
        // quel caso si paga `pdfinfo`, si clampa e si riprova una volta sola.
        if (total_pages != 0) return err;
        if (err != error.PdfToPpmFailed and err != error.NoPagesRendered) return err;
        total_pages = fetchPageCount(allocator, abs_path, stamp, fkey) catch return err;
        if (page <= total_pages) return err; // la pagina esisteva: errore reale
        page = total_pages;
        break :blk null;
    };
    if (rendered == null) {
        key = pageCacheKey(fkey, "-r", dpi, page);
        rendered = try renderPage(allocator, abs_path, stamp, key, "-r", dpi, page);
    }
    const p = rendered.?;
    errdefer allocator.free(p.pixels);

    // La cache su disco porta con sé anche il conteggio: un hit evita del tutto
    // il subprocess `pdfinfo` alla riapertura del documento.
    if (total_pages == 0 and p.pages != 0) {
        total_pages = p.pages;
        pageCountStore(fkey, total_pages);
    }
    if (total_pages == 0) total_pages = fetchPageCount(allocator, abs_path, stamp, fkey) catch 1;
    if (total_pages < page) total_pages = page;
    if (!p.from_cache) cacheWrite(allocator, key, p, total_pages);

    // La label testuale resta per la UI; il conteggio pagine viaggia anche nel
    // campo strutturato `total_pages`, così l'host non deve parsare la stringa.
    const name = try decoder.allocTr(allocator, .{ .it = "{s} (pagina {d} di {d})", .en = "{s} (page {d} of {d})" }, .{ filename, page, total_pages });

    return .{ .image = .{
        .width = p.width,
        .height = p.height,
        .pixels = p.pixels,
        .name = name,
        .total_pages = std.math.cast(u32, total_pages) orelse std.math.maxInt(u32),
    } };
}

/// Numero di pagine da `pdfinfo`/backend in-process, memoizzato. Il primo che
/// arriva interroga il backend (o lancia `pdfinfo`); i cambi pagina leggono dalla memo.
fn fetchPageCount(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, fkey: u64) !usize {
    if (pageCountLookup(fkey)) |n| return n;
    switch (engine) {
        .coregraphics, .pdfium => {
            const n = if (engine == .pdfium) try pf.pageCount(gpa, abs_path, stamp) else try cg.pageCount(abs_path, stamp);
            pageCountStore(fkey, n);
            return n;
        },
        .poppler => {
            if (pop_inproc.pageCount(gpa, abs_path, stamp)) |n| {
                pageCountStore(fkey, n);
                return n;
            } else |e| switch (e) {
                error.PdfEncrypted => return error.PdfEncrypted,
                error.Unavailable => {}, // fallback su pdfinfo
                else => {},
            }
        },
    }

    var info = try decoder.runCapture(gpa, &.{ "pdfinfo", abs_path });
    defer info.deinit(gpa);
    if (info.exit_code != 0) return error.PdfInfoFailed;

    var total: usize = 1;
    var lines = std.mem.splitScalar(u8, info.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Pages:")) {
            const val = std.mem.trim(u8, line["Pages:".len..], " \t\r");
            total = std.fmt.parseInt(usize, val, 10) catch 1;
            break;
        }
    }
    if (total < 1) total = 1;
    pageCountStore(fkey, total);
    return total;
}

// ── Memo del conteggio pagine ───────────────────────────────────────────────
// Il plugin può essere chiamato da più thread insieme (decode iniziale,
// prefetch della pagina successiva, miniature dell'explorer): la tabella è
// piccolissima e protetta da un mutex, niente lock-free da giustificare.

const PageCountEntry = struct { key: u64, pages: u32 };

/// Spin-lock su atomica: la sezione critica è la scansione di 16 interi
/// (nanosecondi), e `std.Io.Mutex` vorrebbe l'`io` dell'host — che dentro un
/// plugin dinamico non si può usare (si blocca, vedi `decoder.runCapture`).
var pc_lock: std.atomic.Value(bool) = .init(false);
var pc_entries: [16]PageCountEntry = @splat(.{ .key = 0, .pages = 0 });
var pc_len: usize = 0;
var pc_next: usize = 0; // rimpiazzo circolare quando la tabella è piena

fn pcLock() void {
    while (pc_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn pcUnlock() void {
    pc_lock.store(false, .release);
}

fn pageCountLookup(key: u64) ?usize {
    pcLock();
    defer pcUnlock();
    for (pc_entries[0..pc_len]) |e| {
        if (e.key == key and e.pages != 0) return e.pages;
    }
    return null;
}

fn pageCountStore(key: u64, pages: usize) void {
    const p = std.math.cast(u32, pages) orelse return;
    if (p == 0) return;
    pcLock();
    defer pcUnlock();
    for (pc_entries[0..pc_len]) |*e| {
        if (e.key == key) {
            e.pages = p;
            return;
        }
    }
    if (pc_len < pc_entries.len) {
        pc_entries[pc_len] = .{ .key = key, .pages = p };
        pc_len += 1;
        return;
    }
    pc_entries[pc_next] = .{ .key = key, .pages = p };
    pc_next = (pc_next + 1) % pc_entries.len;
}

// ── Identità del file (per memo e cache su disco) ───────────────────────────

const Stamp = doc_cache.Stamp;

/// mtime + dimensione via statx: se il PDF viene riscritto sotto lo stesso
/// path, chiave diversa → memo, cache su disco e cache documento si invalidano.
fn fileStamp(abs_path: []const u8) Stamp {
    if (comptime builtin.os.tag == .windows) return win_stamp.get(abs_path);
    if (comptime builtin.os.tag.isDarwin()) {
        var buf: [4096]u8 = undefined;
        if (abs_path.len == 0 or abs_path.len >= buf.len) return .{};
        @memcpy(buf[0..abs_path.len], abs_path);
        buf[abs_path.len] = 0;
        var st: std.c.Stat = undefined;
        if (std.c.stat(@ptrCast(&buf), &st) != 0) return .{};
        const mt = st.mtime();
        return .{
            .valid = true,
            .size = if (st.size > 0) @intCast(st.size) else 0,
            .mtime_ns = @as(i128, mt.sec) * std.time.ns_per_s + mt.nsec,
        };
    }
    if (comptime builtin.os.tag != .linux) return .{};
    const linux = std.os.linux;
    var buf: [4096]u8 = undefined;
    if (abs_path.len == 0 or abs_path.len >= buf.len) return .{};
    @memcpy(buf[0..abs_path.len], abs_path);
    buf[abs_path.len] = 0;
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, @ptrCast(&buf), 0, .{ .SIZE = true, .MTIME = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return .{};
    if (!stx.mask.SIZE or !stx.mask.MTIME) return .{};
    return .{
        .valid = true,
        .size = stx.size,
        .mtime_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
    };
}

/// Windows: dimensione + ultima scrittura (FILETIME, unità di 100 ns) dagli
/// attributi del file, senza aprirlo.
const win_stamp = if (builtin.os.tag == .windows) struct {
    const Data = extern struct {
        attrs: u32,
        created: u64 align(4),
        accessed: u64 align(4),
        written: u64 align(4),
        size_high: u32,
        size_low: u32,
    };
    extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, level: c_int, info: *Data) callconv(.winapi) c_int;

    fn get(path: []const u8) Stamp {
        var wbuf: [4096]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(wbuf[0 .. wbuf.len - 1], path) catch return .{};
        wbuf[n] = 0;
        var d: Data = undefined;
        if (GetFileAttributesExW(wbuf[0..n :0].ptr, 0, &d) == 0) return .{};
        return .{
            .valid = true,
            .size = (@as(u64, d.size_high) << 32) | d.size_low,
            .mtime_ns = @as(i128, d.written) * 100,
        };
    }
} else struct {};

fn fileKey(abs_path: []const u8, stamp: Stamp) u64 {
    var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
    h.update(abs_path);
    h.update(std.mem.asBytes(&stamp.size));
    h.update(std.mem.asBytes(&stamp.mtime_ns));
    return h.final();
}

/// Chiave di una singola pagina renderizzata: file + variante di rendering
/// (`-r 200` e `-scale-to 1024` danno pixel diversi) + numero di pagina.
fn pageCacheKey(fkey: u64, flag: []const u8, value: []const u8, page: usize) u64 {
    var h = std.hash.Wyhash.init(fkey);
    h.update(flag);
    h.update(value);
    h.update(std.mem.asBytes(&page));
    return h.final();
}

// ── Rasterizzazione ─────────────────────────────────────────────────────────

const Page = struct {
    width: usize,
    height: usize,
    pixels: []align(4) u8,
    /// Conteggio pagine letto dalla cache su disco (0 = ignoto).
    pages: u32 = 0,
    /// true se i pixel vengono dalla cache: non vanno riscritti.
    from_cache: bool = false,
};

/// Rende `page` senza leggere né scrivere la cache su disco, con tetto di byte
/// esplicito (`byte_cap`): usato dal ri-render ad alta risoluzione allo zoom (#73).
fn renderPageDirect(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, flag: []const u8, value: []const u8, page: usize, byte_cap: usize) !Page {
    switch (engine) {
        .coregraphics, .pdfium => {
            const m = if (engine == .pdfium) pf else cg;
            const v = std.fmt.parseInt(u32, value, 10) catch return error.BadScale;
            const sc: m.Scale = if (std.mem.eql(u8, flag, "-r")) .{ .dpi = v } else .{ .fit = v };
            const r = try m.render(gpa, abs_path, stamp, page, sc, 20000, byte_cap);
            return .{ .width = r.width, .height = r.height, .pixels = r.pixels };
        },
        .poppler => {
            const v = std.fmt.parseInt(u32, value, 10) catch return error.BadScale;
            const sc: pop_inproc.Scale = if (std.mem.eql(u8, flag, "-r")) .{ .dpi = v } else .{ .fit = v };
            if (pop_inproc.render(gpa, abs_path, stamp, page, sc, 20000, byte_cap)) |r| {
                return .{
                    .width = r.width,
                    .height = r.height,
                    .pixels = r.pixels,
                    .pages = std.math.cast(u32, r.total_pages) orelse std.math.maxInt(u32),
                };
            } else |e| switch (e) {
                error.PdfEncrypted, error.PdfPageTooLarge, error.NoPagesRendered => return e,
                else => {
                    const p = try renderPoppler(gpa, abs_path, flag, value, page);
                    if (p.pixels.len > byte_cap) {
                        gpa.free(p.pixels);
                        return error.PdfPageTooLarge;
                    }
                    return p;
                },
            }
        },
    }
}

/// Rende `page` (o la ripesca dalla cache su disco). `flag`/`value` sono
/// SEMPRE letterali del plugin o il DPI già validato a monte: nessun argomento
/// arbitrario può raggiungere pdftoppm.
fn renderPage(gpa: std.mem.Allocator, abs_path: []const u8, stamp: Stamp, key: u64, flag: []const u8, value: []const u8, page: usize) !Page {
    // Se il file non esiste più su disco (`!stamp.valid`), svuota subito un
    // eventuale documento cachato e non restituire la vecchia pagina da cache.
    if (stamp.valid) {
        if (cacheRead(gpa, key)) |cached| return cached;
    }
    return renderPageDirect(gpa, abs_path, stamp, flag, value, page, max_page_bytes);
}

/// pdftoppm in un PPM temporaneo (solo Linux: mkdtemp, opendir).
fn renderPoppler(gpa: std.mem.Allocator, abs_path: []const u8, flag: []const u8, value: []const u8, page: usize) !Page {

    // Rasterizzazione in un PPM temporaneo, dentro una directory privata creata
    // con mkdtemp: nome imprevedibile, niente symlink pre-creabili. (pdftoppm
    // non sa scrivere su stdout: il prefisso `-` genera un file chiamato
    // letteralmente `-.ppm`, verificato su poppler 26.08.)
    var dir_template: [32]u8 = undefined;
    const tmpl = try std.mem.printSentinel(&dir_template, "/tmp/zuer_pdf_XXXXXX", .{}, 0);
    if (mkdtemp(tmpl.ptr) == null) return error.TempDirFailed;
    defer cleanupTmpDir(tmpl.ptr);

    var prefix_buf: [48]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buf, "{s}/page", .{tmpl});

    var page_buf: [16]u8 = undefined;
    const page_str = try std.fmt.bufPrint(&page_buf, "{d}", .{page});

    var run_result = try decoder.runCapture(gpa, &.{ "pdftoppm", "-f", page_str, "-l", page_str, flag, value, abs_path, prefix });
    defer run_result.deinit(gpa);
    if (run_result.exit_code != 0) return error.PdfToPpmFailed;

    const p = readPageFile(prefix, page, gpa) orelse return error.NoPagesRendered;
    // Pagina oltre i limiti di allocazione di poppler: pdftoppm stampa "Bogus memory
    // allocation size", esce con 0 e scrive un PPM di 1×1 pixel. Nessuna pagina vera
    // è così piccola a ≥72 DPI: è un errore, non una pagina bianca.
    if (p.width <= 1 and p.height <= 1) {
        gpa.free(p.pixels);
        return error.PdfPageTooLarge;
    }
    return p;
}

/// pdftoppm zero-padda il numero di pagina in base al totale: si prova ogni
/// ampiezza fino a 6 cifre finché un file esiste ed è un PPM valido.
fn readPageFile(prefix: []const u8, page: usize, gpa: std.mem.Allocator) ?Page {
    var pad: usize = 1;
    while (pad <= 6) : (pad += 1) {
        var path_buf: [96]u8 = undefined;
        var digits_buf: [16]u8 = undefined;
        const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{page}) catch return null;
        if (digits.len > pad) continue;

        // Si lascia un byte per il terminatore NUL (le letture usano libc).
        var fbs: std.Io.Writer = .fixed(path_buf[0 .. path_buf.len - 1]);
        fbs.print("{s}-", .{prefix}) catch return null;
        fbs.splatByteAll('0', pad - digits.len) catch return null;
        fbs.print("{s}.ppm", .{digits}) catch return null;
        const len = fbs.buffered().len;
        path_buf[len] = 0;
        const candidate: [:0]const u8 = path_buf[0..len :0];

        if (readPpmFile(gpa, candidate)) |p| {
            _ = unlink(candidate.ptr);
            return p;
        }
    }
    return null;
}

/// Legge il PPM P6 prodotto da pdftoppm direttamente nel buffer finale: una
/// prima lettura corta per l'header, poi i pixel dentro l'allocazione esatta.
/// Rispetto al "leggi tutto il file e poi compatta in place" evita una copia e
/// una realloc da ~34 MB per pagina A3 a 200 DPI.
fn readPpmFile(gpa: std.mem.Allocator, path: [:0]const u8) ?Page {
    const fd = open(path.ptr, O_RDONLY);
    if (fd < 0) return null;
    defer _ = close(fd);

    // "P6\n<w> <h>\n255\n": ampiamente sotto i 64 byte anche con commenti brevi.
    var hdr: [64]u8 = undefined;
    const got = read(fd, &hdr, hdr.len);
    if (got <= 0) return null;
    const n: usize = @intCast(got);
    const head = hdr[0..n];

    var pos: usize = 0;
    const magic = ppmToken(head, &pos) catch return null;
    if (!std.mem.eql(u8, magic, "P6")) return null;
    const width = std.fmt.parseInt(usize, ppmToken(head, &pos) catch return null, 10) catch return null;
    const height = std.fmt.parseInt(usize, ppmToken(head, &pos) catch return null, 10) catch return null;
    const maxval = std.fmt.parseInt(usize, ppmToken(head, &pos) catch return null, 10) catch return null;
    if (maxval != 255) return null;
    pos += 1; // un solo carattere di whitespace separa l'header dai dati binari
    if (pos > n) return null;

    // Un PDF ostile può dichiarare un MediaBox enorme: dimensioni fuori da
    // ogni ragionevolezza vengono rifiutate prima di allocare.
    if (width == 0 or height == 0 or width > 20000 or height > 20000) return null;
    const expected_rgb = width * height * 3;
    const expected_rgba = width * height * 4;
    if (expected_rgba > max_page_bytes) return null;

    // Leggiamo il P6 RGB in coda al buffer RGBA finale (`[n_px .. 4*n_px]`) e poi
    // espandiamo in avanti RGB→RGBA (a=255) sullo STESSO buffer: zero seconda
    // allocazione anche sul ripiego CLI `pdftoppm`.
    const pixels = gpa.alignedAlloc(u8, .@"4", expected_rgba) catch return null;
    const rgb_off = expected_rgba - expected_rgb;
    var filled = @min(expected_rgb, n - pos);
    @memcpy(pixels[rgb_off .. rgb_off + filled], head[pos .. pos + filled]);
    while (filled < expected_rgb) {
        const r = read(fd, pixels.ptr + rgb_off + filled, expected_rgb - filled);
        if (r <= 0) {
            gpa.free(pixels);
            return null;
        }
        filled += @intCast(r);
    }
    const n_px = width * height;
    for (0..n_px) |i| {
        const s = rgb_off + i * 3;
        const r_b = pixels[s + 0];
        const g_b = pixels[s + 1];
        const b_b = pixels[s + 2];
        pixels[i * 4 + 0] = r_b;
        pixels[i * 4 + 1] = g_b;
        pixels[i * 4 + 2] = b_b;
        pixels[i * 4 + 3] = 255;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// Rimuove (best-effort) la directory temporanea: prima cancella gli eventuali
/// file `page-*` residui — pdftoppm può generarne più di uno e `rmdir` fallisce
/// in silenzio su una directory non vuota, lasciando orfani in /tmp — poi rmdir.
/// Ogni errore è ignorato: la pulizia non deve mai far fallire il decode.
fn cleanupTmpDir(tmpl: [*:0]const u8) void {
    if (opendir(tmpl)) |d| {
        while (readdir(d)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.d_name)), 0);
            if (!std.mem.startsWith(u8, name, "page")) continue;
            var buf: [320]u8 = undefined;
            const full = std.mem.printSentinel(&buf, "{s}/{s}", .{ std.mem.span(tmpl), name }, 0) catch continue;
            _ = unlink(full.ptr);
        }
        _ = closedir(d);
    }
    _ = rmdir(tmpl);
}

fn ppmToken(bytes: []const u8, pos: *usize) ![]const u8 {
    // Salta whitespace e commenti "#...\n"
    while (pos.* < bytes.len) {
        const c = bytes[pos.*];
        if (c == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') pos.* += 1;
        } else if (std.ascii.isWhitespace(c)) {
            pos.* += 1;
        } else break;
    }
    const start = pos.*;
    while (pos.* < bytes.len and !std.ascii.isWhitespace(bytes[pos.*])) pos.* += 1;
    if (pos.* == start) return error.TruncatedPpm;
    return bytes[start..pos.*];
}

// ── Cache su disco delle pagine renderizzate ────────────────────────────────
//
// Formato "ZPG1": magic[4] | w u32 | h u32 | pages u32 | RGB (w*h*3 byte),
// little-endian. `pages` è il conteggio del documento (0 = ignoto): così un hit
// evita anche `pdfinfo`. Scrittura tmp+rename atomica e cap LRU sulla directory
// come texcache — una pagina A3 a 200 DPI pesa ~34 MB, senza eviction la cache
// crescerebbe all'infinito.

/// Attiva su Linux desktop, macOS e Windows (`diskcache` applica il tetto LRU
/// su tutti e tre). Su Android resta spenta.
const cache_enabled = builtin.abi != .android;

// "ZPG2" = pixel RGBA32 (prima "ZPG1" era RGB24: le voci vecchie vengono
// ignorate e rigenerate automaticamente).
const cache_magic = "ZPG2";
const cache_header_len = 16;

/// Cap LRU di `~/.cache/zuer/pdf`: oltre questa soglia l'eviction
/// (post-scrittura) cancella le pagine con mtime più vecchio.
const cache_cap_bytes: u64 = 256 * 1024 * 1024; // 256 MiB

var tmp_sweep_done: std.atomic.Value(bool) = .init(false);

fn rd32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn wr32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}

fn cacheRead(gpa: std.mem.Allocator, key: u64) ?Page {
    if (!cache_enabled) return null;
    const dir = dc.cacheDir(gpa, "pdf") orelse return null;
    defer gpa.free(dir);
    const path = std.fmt.allocPrintSentinel(gpa, "{s}/{x}.zpg", .{ dir, key }, 0) catch return null;
    defer gpa.free(path);

    const fd = dc.openRead(path) orelse return null;
    defer dc.closeH(fd);

    var hdr: [cache_header_len]u8 = undefined;
    if (!dc.readExact(fd, &hdr, 0)) return null;
    if (!std.mem.eql(u8, hdr[0..4], cache_magic)) return null;
    const w = rd32(&hdr, 4);
    const h = rd32(&hdr, 8);
    const pages = rd32(&hdr, 12);
    // 1×1: il PPM degenere di pdftoppm su una pagina troppo grande, salvato in
    // cache dalle versioni ≤ 1.0.0 (vedi renderPoppler): si ignora e si rifà.
    if (w == 0 or h == 0 or w > 20000 or h > 20000 or (w <= 1 and h <= 1)) return null;
    const n = @as(usize, w) * h * 4;
    if (n > max_page_bytes) return null;
    const buf = gpa.alignedAlloc(u8, .@"4", n) catch return null;
    if (!dc.readExact(fd, buf, cache_header_len)) {
        gpa.free(buf);
        return null;
    }
    // Cache-hit: "touch" dell'mtime così l'eviction LRU non cancella le entry usate.
    dc.touch(fd);
    return .{ .width = w, .height = h, .pixels = buf, .pages = pages, .from_cache = true };
}

/// Scrive la pagina renderizzata in cache (scrittura atomica:
/// `diskcache.AtomicWriter`). Best-effort: ogni errore è silenzioso — la cache è
/// un'ottimizzazione, non deve mai far fallire il decode.
fn cacheWrite(gpa: std.mem.Allocator, key: u64, p: Page, total_pages: usize) void {
    if (!cache_enabled) return;
    if (p.pixels.len != p.width * p.height * 4) return;
    const dir = dc.cacheDir(gpa, "pdf") orelse return;
    defer gpa.free(dir);
    const path = std.fmt.allocPrintSentinel(gpa, "{s}/{x}.zpg", .{ dir, key }, 0) catch return;
    defer gpa.free(path);

    var hdr: [cache_header_len]u8 = undefined;
    @memcpy(hdr[0..4], cache_magic);
    wr32(&hdr, 4, @intCast(p.width));
    wr32(&hdr, 8, @intCast(p.height));
    wr32(&hdr, 12, std.math.cast(u32, total_pages) orelse 0);
    var out = dc.AtomicWriter.begin(gpa, path) orelse return;
    out.write(&hdr);
    out.write(p.pixels);
    if (!out.commit()) return;
    dc.maintain(&tmp_sweep_done, dir, cache_cap_bytes);
}

// ── ABI plugin ──────────────────────────────────────────────────────────────

pub const plugin_name = "pdf";

/// pdftoppm rilegge il PDF dal path: l'host non deve leggere alcun byte.
pub const plugin_content_prefix: usize = 0;

fn decodeRequest(req: decoder.PluginRequest, coarse: bool) decoder.Decoded {
    // Per contratto il plugin libera comunque `content` (qui vuoto).
    req.allocator.free(req.content);
    return decodeTier(req.path, req.io, std.fs.path.basename(req.path), req.allocator, coarse);
}

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    return decodeRequest(req, false);
}

/// Tier coarse: anteprima a `-scale-to 1024`, senza `pdfinfo`. L'host la mostra
/// mentre il full (a DPI pieno) è ancora in coda, e l'explorer la usa per le
/// miniature.
pub fn pluginDecodeCoarse(req: decoder.PluginRequest) decoder.Decoded {
    return decodeRequest(req, true);
}

/// Chiamata dall'host quando la GUI passa a un contenuto diverso (`wait = false`,
/// non bloccante) oppure prima del `dlclose` (`wait = true`, attende chiusura e
/// join del reaper).
pub fn pluginReleaseCache(wait: bool) void {
    switch (engine) {
        .poppler => pop_inproc.releaseCache(wait),
        .coregraphics => cg.releaseCache(wait),
        .pdfium => pf.releaseCache(wait),
    }
}

/// Export opzionale `zuer_pdf_search_page` (#70): cerca `query` nella singola
/// pagina `page_1based` usando il lease `DocCache` del backend nativo.
/// Ownership: i rettangoli (`.ok`) o il messaggio (`.err`, prodotto sempre con
/// `decoder.pluginError`) sono allocati con `allocator` e liberati dall'host.
pub fn pluginPdfSearchPage(
    path: []const u8,
    page_1based: u32,
    query: []const u8,
    case_sensitive: bool,
    allocator: std.mem.Allocator,
) decoder.PdfSearchOutcome {
    if (query.len == 0 or page_1based == 0) return .{ .ok = &.{} };
    const clean_path = decoder.stripFragment(path);
    const abs_path = absPath(allocator, clean_path) catch |err| {
        return .{ .err = decoder.pluginError(allocator, .{ .it = "Errore ricerca PDF: {s}", .en = "PDF search error: {s}" }, .{@errorName(err)}).err };
    };
    defer allocator.free(abs_path);
    const stamp = fileStamp(abs_path);
    if (!stamp.valid) {
        return .{ .err = decoder.pluginError(allocator, .{
            .it = "Errore ricerca PDF: file non accessibile",
            .en = "PDF search error: file not accessible",
        }, .{}).err };
    }
    const res = switch (engine) {
        .poppler => pop_inproc.searchPage(allocator, abs_path, stamp, page_1based, query, case_sensitive),
        .pdfium => pf.searchPage(allocator, abs_path, stamp, page_1based, query, case_sensitive),
        .coregraphics => cg.searchPage(allocator, abs_path, stamp, page_1based, query, case_sensitive),
    };
    return if (res) |rects|
        .{ .ok = rects }
    else |err| blk: {
        const e: anyerror = err;
        if (e == error.Unsupported) break :blk .unsupported;
        const hint = if (e == error.PdfEncrypted)
            decoder.tr(.{ .it = "documento protetto da password", .en = "password-protected document" })
        else if (e == error.PdfiumUnavailable)
            decoder.tr(.{ .it = "pdfium.dll assente o non valida", .en = "pdfium.dll missing or invalid" })
        else if (e == error.PdfOpenFailed)
            decoder.tr(.{ .it = "file PDF danneggiato o non valido", .en = "damaged or invalid PDF file" })
        else
            @errorName(err);
        break :blk .{ .err = decoder.pluginError(allocator, .{ .it = "Errore ricerca PDF: {s}", .en = "PDF search error: {s}" }, .{hint}).err };
    };
}

/// Ri-render ad alta risoluzione allo zoom profondo (#73): `target_dpi`
/// clampato in `[200, 600]`, tetto RAM 128 MiB, senza toccare la cache su disco.
pub fn pluginDecodeHiRes(req: decoder.PluginRequest, target_dpi: u32) decoder.Decoded {
    defer req.allocator.free(req.content);
    const target = decoder.DocTarget.parse(req.path);
    const clean_path = target.path;
    const page_num: usize = target.pageNumber();
    const clean_filename = std.fs.path.basename(clean_path);

    const abs_path = absPath(req.allocator, clean_path) catch |err|
        return decoder.pluginError(req.allocator, .{ .it = "Errore PDF hi-res: {s}", .en = "High-resolution PDF error: {s}" }, .{@errorName(err)});
    defer req.allocator.free(abs_path);
    const stamp = fileStamp(abs_path);
    const fkey = fileKey(abs_path, stamp);
    var page: usize = if (page_num < 1) 1 else page_num;
    const known_pages = pageCountLookup(fkey) orelse 0;
    if (known_pages != 0 and page > known_pages) page = known_pages;

    var dpi: u32 = std.math.clamp(target_dpi, 200, 600);
    while (dpi >= 200) {
        var dpi_buf: [16]u8 = undefined;
        const dpi_str = std.fmt.bufPrint(&dpi_buf, "{d}", .{dpi}) catch return decoder.pluginError(req.allocator, .{ .it = "DPI non valido", .en = "Invalid DPI" }, .{});
        if (renderPageDirect(req.allocator, abs_path, stamp, "-r", dpi_str, page, hires_max_bytes)) |p| {
            errdefer req.allocator.free(p.pixels);
            const total = if (known_pages > 0) known_pages else p.pages;
            const name = decoder.allocTr(req.allocator, .{ .it = "{s} (pagina {d} di {d})", .en = "{s} (page {d} of {d})" }, .{ clean_filename, page, total }) catch {
                req.allocator.free(p.pixels);
                return .{ .err = "" };
            };
            return .{ .image = .{
                .width = p.width,
                .height = p.height,
                .pixels = p.pixels,
                .name = name,
                .total_pages = std.math.cast(u32, total) orelse std.math.maxInt(u32),
            } };
        } else |err| {
            if (err == error.PdfPageTooLarge and dpi > 250) {
                dpi = @max(200, dpi - 100);
                continue;
            }
            return decoder.pluginError(req.allocator, .{ .it = "Errore PDF hi-res: {s}", .en = "High-resolution PDF error: {s}" }, .{@errorName(err)});
        }
    }
    return decoder.pluginError(req.allocator, .{
        .it = "Pagina PDF troppo grande per il limite hi-res (128 MiB)",
        .en = "PDF page too large for the high-resolution limit (128 MiB)",
    }, .{});
}

comptime {
    decoder.exportPlugin(@This());
}
