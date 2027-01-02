const std = @import("std");
const builtin = @import("builtin");
const dynlib = @import("dynlib.zig");
const meshcache = @import("meshcache.zig");
const extract_cache = @import("extract_cache.zig");
const bsdtar_extract = @import("bsdtar_extract.zig");
/// Rilevamento del formato dai byte magici: pubblico, lo usano anche i plugin.
pub const detect = @import("detect.zig");
const pathfrag = @import("fragment.zig");
const rawfile = @import("rawfile.zig");
const CappedAllocator = @import("capped_allocator.zig").CappedAllocator;
const utf8_lossy = @import("utf8_lossy.zig");
const scheduler = @import("scheduler.zig");

/// Il contratto con i plugin (tipi, layout C, convertitori, colla): decoder_abi.zig.
/// Riesportato qui nome per nome, così chi importa `decoder` non cambia.
pub const abi = @import("decoder_abi.zig");
pub const i18n_core = abi.i18n_core;
pub const TextData = abi.TextData;
pub const CsvData = abi.CsvData;
pub const Sheet = abi.Sheet;
pub const WorkbookData = abi.WorkbookData;
pub const MarkdownData = abi.MarkdownData;
pub const Face = abi.Face;
pub const SubMesh = abi.SubMesh;
pub const freeSubmeshTextures = abi.freeSubmeshTextures;
pub const MeshData = abi.MeshData;
pub const ImageData = abi.ImageData;
pub const Decoded = abi.Decoded;
pub const SliceC = abi.SliceC;
pub const RowC = abi.RowC;
pub const TextDataC = abi.TextDataC;
pub const CsvDataC = abi.CsvDataC;
pub const SheetC = abi.SheetC;
pub const WorkbookDataC = abi.WorkbookDataC;
pub const MarkdownDataC = abi.MarkdownDataC;
pub const SubMeshC = abi.SubMeshC;
pub const MeshDataC = abi.MeshDataC;
pub const ImageDataC = abi.ImageDataC;
pub const DecodedTag = abi.DecodedTag;
pub const DecodedC = abi.DecodedC;
pub const pluginError = abi.pluginError;
pub const abi_contract = abi.abi_contract;
pub const abi_version = abi.abi_version;
pub const plugin_abi = abi.plugin_abi;
pub const HostServices = abi.HostServices;
pub const tr = i18n_core.tr;
pub const allocTr = i18n_core.allocTr;
pub const allocTrN = i18n_core.allocTrN;
pub const printTr = i18n_core.printTr;
pub const ParallelBody = abi.ParallelBody;
pub const SetHostFn = abi.SetHostFn;
pub const AbiVersionFn = abi.AbiVersionFn;
pub const DecodeFn = abi.DecodeFn;
pub const DecodeHiResFn = abi.DecodeHiResFn;
pub const ExtensionsFn = abi.ExtensionsFn;
pub const ContentPrefixFn = abi.ContentPrefixFn;
pub const ReleaseCacheFn = abi.ReleaseCacheFn;
pub const PdfSearchRect = abi.PdfSearchRect;
pub const PdfSearchOutcome = abi.PdfSearchOutcome;
pub const PdfSearchResultC = abi.PdfSearchResultC;
pub const PdfSearchPageFn = abi.PdfSearchPageFn;
pub const PluginRequest = abi.PluginRequest;
pub const exportPlugin = abi.exportPlugin;
pub const LinkedPlugin = abi.LinkedPlugin;
pub const linkedPlugin = abi.linkedPlugin;
pub const expectNoLeakOnAllocFailure = abi.expectNoLeakOnAllocFailure;
/// Quale plugin apre quale estensione: formats.zig.
pub const formats = @import("formats.zig");
/// Le primitive delle cache su disco: i plugin le raggiungono da qui, così il file
/// resta uno solo (vedi diskcache.zig).
pub const diskcache = @import("diskcache.zig");

fn hostParallelFor(n: usize, ctx: ?*anyopaque, body: ParallelBody) callconv(.c) void {
    scheduler.parallelForGlobal(n, ctx, body);
}

var host_services: HostServices = .{
    .size = @sizeOf(HostServices),
    .parallel_for = hostParallelFor,
    .proc_register = proc.registerGroup,
    .proc_unregister = proc.unregisterGroup,
    .lang = undefined, // prima di ogni consegna: la lingua si sa solo a programma avviato
};

const LoadedPlugin = struct {
    type_name: []const u8,
    extensions: []const []const u8,
    /// null per un decoder linkato (`useLinkedPlugins`): non c'è nulla da chiudere.
    lib: ?dynlib.Lib,
    decode_fn: DecodeFn,
    /// Opzionale: prima fase progressiva (texture al tier coarse). Solo i plugin
    /// che la esportano (es. glb) la offrono; gli altri fanno un decode solo.
    decode_coarse_fn: ?DecodeFn = null,
    /// Opzionale: ri-render ad alta risoluzione per zoom profondo / copia piena (#73).
    decode_hires_fn: ?DecodeHiResFn = null,
    /// Byte di contenuto richiesti (vedi ContentPrefixFn); maxInt = file intero.
    content_prefix: usize = std.math.maxInt(usize),
    /// Opzionale: rilascia le cache in-memory del plugin (es. handle PDF aperti).
    release_cache_fn: ?ReleaseCacheFn = null,
    /// Opzionale: ricerca testuale per pagina (plugin PDF, `zuer_pdf_search_page`).
    pdf_search_page_fn: ?PdfSearchPageFn = null,
};

var plugin_registry: std.ArrayList(LoadedPlugin) = .empty;

/// Decoder linkati nell'eseguibile (`useLinkedPlugins`). Non vuota = niente `dlopen`:
/// i plugin si cercano solo qui, e un formato il cui decoder non è in tabella non ha
/// decoder, anche se sul disco ce ne fosse uno.
var linked_plugins: []const LinkedPlugin = &.{};

/// Usa i decoder linkati in `list` al posto dei plugin su disco. È il caso di Android,
/// dove l'APK porta una libreria sola. Da chiamare una volta, prima del primo decode
/// (non prende lock: nessun altro thread decodifica ancora). `list` deve vivere quanto
/// il processo.
pub fn useLinkedPlugins(list: []const LinkedPlugin) void {
    linked_plugins = list;
}

/// Registra il decoder linkato `name`, se è in tabella. Con `plugin_cache_mutex`.
fn registerLinkedLocked(name: []const u8, allocator: std.mem.Allocator) void {
    for (linked_plugins) |*lp| {
        if (!std.mem.eql(u8, lp.name, name)) continue;
        const exts = parseExtensions(allocator, lp.extensions) catch return;
        const type_name = allocator.dupe(u8, name) catch {
            for (exts) |e| allocator.free(e);
            allocator.free(exts);
            return;
        };
        plugin_registry.append(allocator, .{
            .type_name = type_name,
            .extensions = exts,
            .lib = null,
            .decode_fn = lp.decode_fn,
            .decode_coarse_fn = lp.decode_coarse_fn,
            .decode_hires_fn = lp.decode_hires_fn,
            .content_prefix = lp.content_prefix,
            .release_cache_fn = lp.release_cache_fn,
            .pdf_search_page_fn = lp.pdf_search_page_fn,
        }) catch {
            allocator.free(type_name);
            for (exts) |e| allocator.free(e);
            allocator.free(exts);
        };
        return;
    }
}

/// `"png,JPG, jpeg"` → `{"png", "jpg", "jpeg"}`, in minuscolo; il chiamante libera
/// ogni voce e la slice.
fn parseExtensions(allocator: std.mem.Allocator, list: []const u8) ![]const []const u8 {
    var exts: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (exts.items) |e| allocator.free(e);
        exts.deinit(allocator);
    }
    var tokens = std.mem.tokenizeScalar(u8, list, ',');
    while (tokens.next()) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t\r\n");
        if (trimmed.len == 0) continue;
        const lower = try allocator.dupe(u8, trimmed);
        for (lower) |*ch| ch.* = std.ascii.toLower(ch.*);
        exts.append(allocator, lower) catch |err| {
            allocator.free(lower);
            return err;
        };
    }
    return exts.toOwnedSlice(allocator);
}
var third_party_scanned = false;
/// Plugin che in questo processo non si sono potuti caricare. Senza questa memoria
/// ogni decode rifaceva dlopen e dlclose su tre cartelle, sotto il mutex e con una
/// riga su stderr — e dopo un cambio di Zig, con i plugin rimasti quelli vecchi, sono
/// due decode per miniatura. Un plugin installato a programma aperto si vede al
/// prossimo avvio. Sotto `plugin_cache_mutex`.
var failed_plugins: std.ArrayList(FailedPlugin) = .empty;

const FailedPlugin = struct {
    name: []const u8,
    tries: u8,

    /// Un file che manca ovunque, o che si carica ma ha un'altra ABI, è un verdetto:
    /// basta una volta. Un file che c'è ma non si carica no — dlopen riduce a «non
    /// trovato» anche i descrittori finiti, la memoria esaurita, il file a metà di
    /// un aggiornamento — quindi si riprova, ma non all'infinito: una dipendenza
    /// che manca (libav non installata) fallisce uguale a ogni file multimediale.
    const max_tries: u8 = 3;
};

fn pluginGivenUpLocked(name: []const u8) bool {
    for (failed_plugins.items) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.tries >= FailedPlugin.max_tries;
    }
    return false;
}

fn notePluginFailureLocked(name: []const u8, definitive: bool, allocator: std.mem.Allocator) void {
    for (failed_plugins.items) |*f| {
        if (!std.mem.eql(u8, f.name, name)) continue;
        f.tries = if (definitive) FailedPlugin.max_tries else f.tries +| 1;
        return;
    }
    const owned = allocator.dupe(u8, name) catch return;
    failed_plugins.append(allocator, .{
        .name = owned,
        .tries = if (definitive) FailedPlugin.max_tries else 1,
    }) catch allocator.free(owned);
}
/// Mutex BLOCCANTE del registro plugin (`std.Io.Mutex`, lo stesso tipo usato
/// ovunque nella GUI): sotto questo lock si fanno dlopen e readdir, cioè
/// decine di millisecondi di I/O — lo spin-lock precedente
/// (`tryLock` + `Thread.yield`) bruciava una CPU intera per tutta la durata
/// quando due worker aprivano file diversi insieme.
var plugin_cache_mutex: std.Io.Mutex = .init;
/// `io` dell'host memorizzato al primo uso del registro: `closePluginCache` ne
/// ha bisogno per lock/unlock ma la sua firma non lo porta (i chiamanti sono
/// main/gui/decode_test). Scritto sotto `plugin_cache_mutex`, sempre con lo
/// stesso valore.
var plugin_cache_io: ?std.Io = null;

/// Rilascia le cache in-memory di lunga durata del plugin `name` (es. handle
/// di documenti PDF aperti) se il plugin è caricato ed esporta `zuer_release_cache`.
/// La callback viene invocata FUORI da `plugin_cache_mutex` per evitare inversioni.
pub fn releasePluginCache(name: []const u8, io: std.Io) void {
    plugin_cache_mutex.lockUncancelable(io);
    const fn_ptr: ?ReleaseCacheFn = if (findPluginByName(name)) |p| p.release_cache_fn else null;
    plugin_cache_mutex.unlock(io);
    if (fn_ptr) |f| f(false);
}

/// Cerca `query` (UTF-8) nella singola pagina `page_1based` (1-based) del PDF
/// `path` (eventuali frammenti `#…` vengono rimossi) tramite l'export opzionale
/// `zuer_pdf_search_page` del plugin `pdf`. Un plugin PDF privo di quell'export
/// continua a funzionare per il rendering e qui restituisce `.unsupported`.
/// Il chiamante possiede il risultato e deve chiamare `outcome.deinit(allocator)`.
pub fn searchPdfPage(
    path: []const u8,
    page_1based: u32,
    query: []const u8,
    case_sensitive: bool,
    io: std.Io,
    allocator: std.mem.Allocator,
) PdfSearchOutcome {
    const clean = stripFragment(path);
    const fn_ptr: ?PdfSearchPageFn = blk: {
        plugin_cache_mutex.lockUncancelable(io);
        defer plugin_cache_mutex.unlock(io);
        plugin_cache_io = io;
        loadPluginByNameLocked("pdf", io, allocator);
        break :blk if (findPluginByName("pdf")) |p| p.pdf_search_page_fn else null;
    };
    const search_fn = fn_ptr orelse return .unsupported;
    var alloc_copy = allocator;
    const res_c = search_fn(
        SliceC.fromSlice(clean),
        page_1based,
        SliceC.fromSlice(query),
        case_sensitive,
        &alloc_copy,
    );
    return res_c.toOutcome();
}

/// Chiude i plugin caricati e libera il registro. Da chiamare a fine processo,
/// dopo il join di tutti i thread che possono decodificare.
pub fn closePluginCache(allocator: std.mem.Allocator) void {
    if (plugin_cache_io) |io| {
        plugin_cache_mutex.lockUncancelable(io);
        defer plugin_cache_mutex.unlock(io);
        closePluginCacheLocked(allocator);
        // L'io era di chi ha decodificato: può non sopravvivere (Android rientra nello
        // stesso processo con un `Threaded` nuovo). Il prossimo uso lo riscrive.
        plugin_cache_io = null;
    } else {
        // Nessuna decodifica è mai avvenuta: il registro è vuoto e nessun altro
        // thread può contendere il lock, quindi non serve prenderlo.
        closePluginCacheLocked(allocator);
    }
}

fn closePluginCacheLocked(allocator: std.mem.Allocator) void {
    for (plugin_registry.items) |*p| {
        if (p.release_cache_fn) |f| f(true);
        allocator.free(p.type_name);
        for (p.extensions) |e| allocator.free(e);
        allocator.free(p.extensions);
        if (p.lib) |*lib| lib.close();
    }
    plugin_registry.deinit(allocator);
    plugin_registry = .empty;
    for (failed_plugins.items) |f| allocator.free(f.name);
    failed_plugins.deinit(allocator);
    failed_plugins = .empty;
    third_party_scanned = false;
    if (exe_dir_cache) |d| {
        allocator.free(d);
        exe_dir_cache = null;
    }
    exe_dir_unavailable = false;
}

/// Cache della directory dell'eseguibile: `executableDirPathAlloc` costa una
/// syscall + un'allocazione e veniva richiamata a OGNI tentativo di caricamento
/// plugin (una per estensione mai vista, più lo scan di terze parti). Letta e
/// scritta solo dalle funzioni `…Locked`, cioè sempre sotto
/// `plugin_cache_mutex`: nessuna sincronizzazione aggiuntiva serve. Liberata da
/// `closePluginCacheLocked` (i test girano con un allocator che rileva i leak).
var exe_dir_cache: ?[]const u8 = null;
var exe_dir_unavailable = false;

fn executableDirCachedLocked(io: std.Io, allocator: std.mem.Allocator) ?[]const u8 {
    if (exe_dir_cache) |d| return d;
    if (exe_dir_unavailable) return null;
    const d = std.process.executableDirPathAlloc(io, allocator) catch {
        exe_dir_unavailable = true;
        return null;
    };
    exe_dir_cache = d;
    return d;
}

// A dynamic library's on-disk name is target-specific: `libdecoder_x.so` on Linux,
// `libdecoder_x.dylib` on macOS, `decoder_x.dll` on Windows (no `lib` prefix). Match the
// naming Zig's build emits so plugin discovery works on every platform.
const plugin_prefix = if (builtin.os.tag == .windows) "decoder_" else "libdecoder_";
const plugin_suffix = switch (builtin.os.tag) {
    .windows => ".dll",
    .macos => ".dylib",
    else => ".so",
};

/// Manifest estensione→plugin per il caricamento LAZY del singolo plugin: evita il
/// dlopen di TUTTI i .so/.dll (≈140 MB) solo per leggerne `zuer_extensions` alla
/// prima decodifica. È la tabella di formats.zig, la stessa da cui ogni plugin prende
/// le estensioni che dichiara: non può più restare indietro rispetto ai decoder.
/// Al load l'host rilegge comunque `zuer_extensions` dal plugin (uno vecchio rimasto
/// su disco può dire altro): in quel caso si ricade nello scan completo, mai in un
/// decode sbagliato. Plugin di terze parti: coperti dal fallback.
const manifestPluginForExt = formats.pluginFor;
const manifestHasName = formats.hasPlugin;

/// Scansiona una directory alla ricerca di plugin `libdecoder_*.so` e li
/// registra interrogando `zuer_extensions`. Un plugin già registrato con lo
/// stesso nome (da una directory precedente nell'ordine di ricerca) vince.
/// Con `skip_manifested` apre SOLO i plugin fuori manifest (terze parti):
/// il resto è raggiungibile in modo mirato senza pagarne il dlopen.
fn scanPluginDir(dir_path: []const u8, io: std.Io, allocator: std.mem.Allocator, skip_manifested: bool) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.startsWith(u8, entry.name, plugin_prefix)) continue;
        if (!std.mem.endsWith(u8, entry.name, plugin_suffix)) continue;

        const type_name = entry.name[plugin_prefix.len .. entry.name.len - plugin_suffix.len];
        if (type_name.len == 0) continue;
        if (skip_manifested and manifestHasName(type_name)) continue;
        _ = registerPluginFile(dir_path, entry.name, type_name, io, allocator);
    }
}

/// Esito di `registerPluginFile`. `missing` (il file non c'è) e `rejected` (si carica,
/// ma ha un'altra ABI o gli manca `zuer_decode`) sono verdetti: riprovare darebbe lo
/// stesso risultato. `load_failed` (c'è ma non si carica) e `out_of_memory` no.
const RegisterOutcome = enum { registered, missing, rejected, load_failed, out_of_memory };

/// Apre e registra il singolo file plugin `file_name` (in `dir_path`) come
/// `type_name`, con verifica ABI e lettura di `zuer_extensions`. No-op se un
/// plugin con quel nome è già registrato.
fn registerPluginFile(dir_path: []const u8, file_name: []const u8, type_name: []const u8, io: std.Io, allocator: std.mem.Allocator) RegisterOutcome {
    if (findPluginByName(type_name) != null) return .registered;

    const full_path = std.fs.path.join(allocator, &.{ dir_path, file_name }) catch return .out_of_memory;
    defer allocator.free(full_path);

    var lib = dynlib.Lib.open(full_path) catch {
        std.Io.Dir.cwd().access(io, full_path, .{}) catch return .missing;
        return .load_failed;
    };
    // Verifica dell'ABI: un plugin senza `zuer_abi_version` o compilato
    // contro un'altra versione del contratto C va scartato subito (il
    // layout di `DecodedC` potrebbe non combaciare → corruzione di memoria).
    const abi_ok = if (lib.lookup(AbiVersionFn, "zuer_abi_version")) |abi_fn| blk: {
        const v = abi_fn();
        if (v != abi_version)
            std.debug.print("zuer: plugin {s} ignorato: ABI {x:0>8} != {x:0>8} (compilato con un altro Zig o contratto)\n", .{ file_name, v, abi_version });
        break :blk v == abi_version;
    } else blk: {
        std.debug.print("zuer: plugin {s} ignorato: manca zuer_abi_version (atteso ABI {x:0>8})\n", .{ file_name, abi_version });
        break :blk false;
    };
    if (!abi_ok) {
        lib.close();
        return .rejected;
    }
    const decode_fn = lib.lookup(DecodeFn, "zuer_decode") orelse {
        lib.close();
        return .rejected;
    };
    const decode_coarse_fn = lib.lookup(DecodeFn, "zuer_decode_coarse");
    const decode_hires_fn = lib.lookup(DecodeHiResFn, "zuer_decode_hires");
    const release_cache_fn = lib.lookup(ReleaseCacheFn, "zuer_release_cache");
    const pdf_search_page_fn = lib.lookup(PdfSearchPageFn, "zuer_pdf_search_page");
    if (lib.lookup(SetHostFn, "zuer_set_host")) |set_host| {
        host_services.lang = @backingInt(i18n_core.active);
        set_host(&host_services);
    }
    const content_prefix: usize = if (lib.lookup(ContentPrefixFn, "zuer_content_prefix")) |f| f() else std.math.maxInt(usize);

    // `zuer_extensions` è opzionale: un plugin senza estensioni dichiarate
    // resta raggiungibile solo come fallback per nome (es. "text").
    const ext_list: []const u8 = if (lib.lookup(ExtensionsFn, "zuer_extensions")) |ext_fn| ext_fn().toSlice() else "";
    const exts_owned = parseExtensions(allocator, ext_list) catch {
        lib.close();
        return .out_of_memory;
    };
    const type_name_dup = allocator.dupe(u8, type_name) catch {
        for (exts_owned) |e| allocator.free(e);
        allocator.free(exts_owned);
        lib.close();
        return .out_of_memory;
    };
    plugin_registry.append(allocator, .{
        .type_name = type_name_dup,
        .extensions = exts_owned,
        .lib = lib,
        .decode_fn = decode_fn,
        .decode_coarse_fn = decode_coarse_fn,
        .decode_hires_fn = decode_hires_fn,
        .content_prefix = content_prefix,
        .release_cache_fn = release_cache_fn,
        .pdf_search_page_fn = pdf_search_page_fn,
    }) catch {
        allocator.free(type_name_dup);
        for (exts_owned) |e| allocator.free(e);
        allocator.free(exts_owned);
        lib.close();
        return .out_of_memory;
    };
    return .registered;
}

/// Cartelle dei plugin, in ordine, tutte relative all'ESEGUIBILE: `<exe>/decoders`
/// (installazione: install.sh, installer Windows), `<exe>` (DLL accanto all'exe) e
/// `<exe>/../lib` (`zig build` e `--prefix`: bin/ + lib/). Mai relative alla
/// cartella corrente: lanciato da una cartella scaricata, zuer farebbe dlopen dei
/// `.so` che ci trova.
fn pluginDirsLocked(io: std.Io, allocator: std.mem.Allocator, out: *[3][]u8) [][]u8 {
    const exe_dir = executableDirCachedLocked(io, allocator) orelse return out[0..0];
    var n: usize = 0;
    for ([_][]const []const u8{ &.{ exe_dir, "decoders" }, &.{exe_dir}, &.{ exe_dir, "..", "lib" } }) |parts| {
        out[n] = std.fs.path.join(allocator, parts) catch continue;
        n += 1;
    }
    return out[0..n];
}

/// Registra (una sola volta) i plugin di TERZE PARTI — quelli fuori manifest —
/// scandendo le cartelle di `pluginDirsLocked`. È un readdir + dlopen dei soli
/// file sconosciuti: nel caso comune (nessun plugin extra) non apre nulla. Con
/// `plugin_cache_mutex` acquisito.
fn ensureThirdPartyLocked(io: std.Io, allocator: std.mem.Allocator) void {
    if (third_party_scanned) return;
    third_party_scanned = true;
    // Con i decoder linkati non si cerca nulla su disco.
    if (linked_plugins.len > 0 or !plugin_abi) return;
    var buf: [3][]u8 = undefined;
    const dirs = pluginDirsLocked(io, allocator, &buf);
    defer for (dirs) |d| allocator.free(d);
    for (dirs) |d| scanPluginDir(d, io, allocator, true);
}

/// Carica il SOLO plugin `name` cercandolo nelle stesse directory (e ordine)
/// dello scan completo. No-op se già registrato, introvabile o dato per perso in
/// questo processo (`failed_plugins`). Con `plugin_cache_mutex` acquisito.
fn loadPluginByNameLocked(name: []const u8, io: std.Io, allocator: std.mem.Allocator) void {
    if (findPluginByName(name) != null) return;
    if (linked_plugins.len > 0 or !plugin_abi) return registerLinkedLocked(name, allocator);
    if (pluginGivenUpLocked(name)) return;
    var fname_buf: [160]u8 = undefined;
    const fname = std.fmt.bufPrint(&fname_buf, "{s}{s}{s}", .{ plugin_prefix, name, plugin_suffix }) catch return;
    var buf: [3][]u8 = undefined;
    const dirs = pluginDirsLocked(io, allocator, &buf);
    defer for (dirs) |d| allocator.free(d);
    // Senza le tre cartelle (o senza quella dell'eseguibile) è mancata la memoria,
    // non il plugin: niente verdetto.
    var conclusive = dirs.len == buf.len;
    var definitive = true;
    for (dirs) |d| {
        switch (registerPluginFile(d, fname, name, io, allocator)) {
            .registered => return,
            .missing, .rejected => {},
            .load_failed => definitive = false,
            .out_of_memory => conclusive = false,
        }
    }
    if (conclusive) notePluginFailureLocked(name, definitive, allocator);
}

/// Risoluzione LAZY per estensione: carica solo il plugin che (da manifest)
/// dichiara `ext`; senza estensione bastano i fallback immagine/testo. Per
/// estensioni fuori manifest — o manifest stantio rispetto al plugin reale —
/// si tenta il registro dei plugin di terze parti (readdir, dlopen dei soli
/// file sconosciuti). Con `plugin_cache_mutex` acquisito.
fn ensureForExtLocked(ext: []const u8, io: std.Io, allocator: std.mem.Allocator) void {
    if (ext.len == 0) {
        loadPluginByNameLocked("image", io, allocator);
        loadPluginByNameLocked("text", io, allocator);
        return;
    }
    if (findPluginByExtension(ext) != null) return;
    if (manifestPluginForExt(ext)) |name| {
        loadPluginByNameLocked(name, io, allocator);
        if (findPluginByExtension(ext) != null) return;
    }
    ensureThirdPartyLocked(io, allocator);
}

fn findPluginByName(type_name: []const u8) ?*const LoadedPlugin {
    for (plugin_registry.items) |*p| {
        if (std.mem.eql(u8, p.type_name, type_name)) return p;
    }
    return null;
}

fn findPluginByExtension(ext: []const u8) ?*const LoadedPlugin {
    if (ext.len == 0) return null;
    for (plugin_registry.items) |*p| {
        for (p.extensions) |e| {
            if (asciiEqualIgnoreCase(ext, e)) return p;
        }
    }
    return null;
}

// `getenv` is in the C runtime on every platform we target.
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// I processi esterni (cattura dello stdout, lancio staccato, scadenze): proc.zig.
/// Riesportati qui perché i plugin li raggiungono dal modulo `decoder`.
pub const proc = @import("proc.zig");
pub const text_sanitize = @import("text_sanitize.zig");
pub const RunResult = proc.RunResult;
pub const default_run_timeout_ms = proc.default_run_timeout_ms;
pub const default_capture_capacity = proc.default_capture_capacity;
pub const max_capture_bytes = proc.max_capture_bytes;
pub const runCapture = proc.runCapture;
pub const runCaptureTimeout = proc.runCaptureTimeout;
pub const runCaptureCancel = proc.runCaptureCancel;
pub const runCaptureCapacity = proc.runCaptureCapacity;
pub const runDetached = proc.runDetached;

/// Legge un intero file senza `std.Io` (open/read/close libc su Unix,
/// CreateFileW/ReadFile su Windows): come runCapture, evita che l'io dell'host
/// si blocchi dentro un plugin dinamico. Il chiamante possiede il buffer.
pub fn readFileLibc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return rawfile.readFile(allocator, path, max_bytes);
}

/// Legge gli ultimi `n` byte del file (o meno, se è più corto), senza `std.Io`.
/// Per le strutture che i formati mettono in coda (ultima pagina Ogg, `moov`
/// dei MP4 non-faststart) quando l'host ha passato solo un prefisso.
pub fn readFileTailLibc(allocator: std.mem.Allocator, path: []const u8, n: usize) ![]u8 {
    return rawfile.readFileTail(allocator, path, n);
}

/// Dimensione del file senza `std.Io` (per i plugin che ricevono solo un
/// prefisso di contenuto ma mostrano la dimensione reale).
pub fn fileSizeLibc(allocator: std.mem.Allocator, path: []const u8) ?u64 {
    return rawfile.fileSize(allocator, path) catch null;
}

/// Cache pigra di `defaultMaxSize`: 0 = non ancora calcolato. Evita di aprire
/// e analizzare /proc/meminfo a OGNI decode (×2 per navigazione + prefetch).
var default_max_size_cache: std.atomic.Value(usize) = .init(0);

/// Budget di dimensione file di default, proporzionale alla memoria disponibile:
/// metà di MemAvailable (il file viene letto in RAM e il decoder vi alloca sopra).
/// Fallback a 128 MB se /proc/meminfo non è leggibile. Calcolato una sola volta.
fn defaultMaxSize(io: std.Io, allocator: std.mem.Allocator) usize {
    const cached = default_max_size_cache.load(.monotonic);
    if (cached != 0) return cached;
    const computed = computeDefaultMaxSize(io, allocator);
    default_max_size_cache.store(computed, .monotonic);
    return computed;
}

/// Limite massimo di byte in RAM per la modalità follow (`-f`, #82): usa
/// `ZUER_MAX_MB` se impostata (almeno 1 MB), altrimenti `defaultMaxSize`.
pub fn maxFollowSize(io: std.Io, allocator: std.mem.Allocator) usize {
    var max_size: usize = defaultMaxSize(io, allocator);
    if (getenv("ZUER_MAX_MB")) |val| {
        if (std.fmt.parseInt(usize, std.mem.span(val), 10)) |mb| {
            if (mb > 0) max_size = mb * 1024 * 1024;
        } else |_| {}
    }
    return max_size;
}

fn computeDefaultMaxSize(io: std.Io, allocator: std.mem.Allocator) usize {
    // Un telefono ha poca RAM e un visualizzatore non ha motivo di tenere in heap mezzo
    // gigabyte: su Android il tetto è fisso (era quello del vecchio dispatch Android).
    if (comptime builtin.abi == .android) return 64 * 1024 * 1024;
    const fallback: usize = 128 * 1024 * 1024;
    // /proc/meminfo riporta dimensione 0 in stat, quindi un reader posizionale
    // (readFileAlloc) legge zero byte e si finisce sempre nel fallback: serve un
    // reader in streaming che legga fino all'EOF reale.
    var file = std.Io.Dir.cwd().openFile(io, "/proc/meminfo", .{}) catch return fallback;
    defer file.close(io);
    var buf: [8 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const data = reader.interface.allocRemaining(allocator, std.Io.Limit.limited(64 * 1024)) catch return fallback;
    defer allocator.free(data);
    const key = "MemAvailable:";
    const start = std.mem.indexOf(u8, data, key) orelse return fallback;
    var tokens = std.mem.tokenizeAny(u8, data[start + key.len ..], " \t\n");
    const num = tokens.next() orelse return fallback;
    const kb = std.fmt.parseInt(usize, num, 10) catch return fallback;
    return (kb * 1024) / 2;
}

/// Legge i primi `buf.len` byte del file (meno se è più corto).
fn probeFile(io: std.Io, path: []const u8, buf: []u8) ![]const u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var rbuf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io, &rbuf);
    const n = reader.interface.readSliceShort(buf) catch 0;
    return buf[0..n];
}

/// Stesso criterio di `isBinary` in decoders/text.zig, applicato dall'host al
/// PROBE invece che al file intero: byte NULL sopra l'1% (o più di 16), oppure
/// NULL + caratteri di controllo non stampabili sopra il 10% del campione.
/// Le due implementazioni vanno tenute allineate: qui serve solo a evitare di
/// caricare in RAM un file che il plugin `text` scarterebbe comunque.
fn probeLooksBinary(sample: []const u8) bool {
    if (sample.len == 0) return false;
    var null_count: usize = 0;
    var control_count: usize = 0;
    for (sample) |b| {
        if (b == 0) {
            null_count += 1;
        } else if ((b < 0x09) or (b > 0x0D and b < 0x20 and b != 0x1B)) {
            control_count += 1;
        }
    }
    if (null_count > sample.len / 100 or null_count > 16) return true;
    if ((null_count + control_count) > sample.len / 10) return true;
    return false;
}

/// Byte di campione per `probeLooksBinary`: esattamente gli 8 KB che
/// `decoders/text.zig` guarderebbe, così host e plugin danno lo stesso verdetto.
const binary_probe_bytes = 8192;

pub fn decode(path: []const u8, io: std.Io, allocator: std.mem.Allocator) Decoded {
    // Il messaggio va duplicato sull'allocator: `Decoded.deinit` libera `err`
    // incondizionatamente e un free su un letterale statico è UB.
    return decodeImpl(path, io, allocator, false) orelse .{ .err = allocator.dupe(u8, i18n_core.tr(.{ .it = "decode fallito", .en = "decoding failed" })) catch "" };
}

/// Prima fase del caricamento progressivo: texture al tier coarse (256², da cache
/// se presente → resa quasi istantanea alla riapertura). Ritorna null se il plugin
/// risolto non offre `zuer_decode_coarse` (l'host allora fa solo `decode`).
pub fn decodeCoarse(path: []const u8, io: std.Io, allocator: std.mem.Allocator) ?Decoded {
    return decodeImpl(path, io, allocator, true);
}

/// Coordinata letta da un file: NaN e infiniti diventano 0. Un vertice non finito
/// avvelena il bounding box (centro e scala NaN) e a valle arriva a conversioni a
/// intero che su NaN vanno in panic (la proiezione della TUI).
pub fn finiteOrZero(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}

/// Estensioni degli archivi "navigabili" dentro (anteprima delle voci). Deve
/// restare allineata alle estensioni dichiarate da archive.zig e tar.zig.
pub const isArchiveExt = pathfrag.isArchiveExt;

/// Il frammento `#…` in coda a un percorso (pagina, foglio, voce d'archivio): vedi
/// fragment.zig. Un `#` nel nome di un file o di una cartella non è un frammento.
pub const Selection = pathfrag.Selection;
pub const DocTarget = pathfrag.DocTarget;
pub const fragmentIndex = pathfrag.index;
pub const stripFragment = pathfrag.strip;

fn isTarExt(ext: []const u8) bool {
    return asciiEqualIgnoreCase(ext, "tar") or
        asciiEqualIgnoreCase(ext, "tgz") or
        asciiEqualIgnoreCase(ext, "tar.gz");
}

fn isZipArchiveExt(ext: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, comptime formats.extensionsOf("archive"), ',');
    while (it.next()) |e| if (asciiEqualIgnoreCase(ext, e)) return true;
    return false;
}

/// Apre un file DENTRO un archivio (`archivio.zip#voce`, `archivio.7z#voce`,
/// `archivio.tar.xz#voce`…): estrae la voce in `<cache>/extract/<chiave>/<voce>`
/// con tetto `max_size` sulla dimensione decompressa e la ridecodifica col
/// decoder giusto per la sua estensione, riusando l'intera pipeline. Riaperture
/// della stessa voce riusano il file già estratto (chiave = path archivio + mtime).
fn decodeArchiveEntry(base_path: []const u8, entry: []const u8, io: std.Io, allocator: std.mem.Allocator, max_size: usize) ?Decoded {
    const extracted = extractArchiveEntry(base_path, entry, io, allocator, max_size) catch |err| {
        // `anyerror`: su Android il ramo bsdtar non si compila, e i suoi errori (es.
        // `Timeout`) non starebbero nell'insieme dedotto.
        const msg = switch (@as(anyerror, err)) {
            error.BsdtarNotFound => allocator.dupe(u8, if (builtin.abi == .android)
                i18n_core.tr(.{
                    .it = "Impossibile estrarre da questo archivio: bsdtar non è disponibile su Android",
                    .en = "Cannot extract from this archive: bsdtar is not available on Android",
                })
            else if (builtin.os.tag == .linux)
                i18n_core.tr(.{
                    .it = "Impossibile estrarre da questo archivio: serve bsdtar (pacchetto libarchive-tools o libarchive)",
                    .en = "Cannot extract from this archive: bsdtar is required (package libarchive-tools or libarchive)",
                })
            else
                i18n_core.tr(.{
                    .it = "Impossibile estrarre da questo archivio: tar di sistema (bsdtar) non trovato",
                    .en = "Cannot extract from this archive: system tar (bsdtar) not found",
                })) catch "",
            error.UnsupportedEntryType => i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire '{s}': è un link o un file speciale, non un file regolare",
                .en = "Cannot open '{s}': it is a link or a special file, not a regular file",
            }, .{entry}) catch "",
            error.UnsafeEntryName => i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire '{s}': percorso non sicuro nell'archivio",
                .en = "Cannot open '{s}': unsafe path in the archive",
            }, .{entry}) catch "",
            error.EntryTooLarge, error.OutputTooLarge => i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire '{s}': voce troppo grande per il limite di memoria",
                .en = "Cannot open '{s}': entry too large for the memory limit",
            }, .{entry}) catch "",
            error.Timeout => i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire '{s}': estrazione scaduta (timeout)",
                .en = "Cannot open '{s}': extraction timed out",
            }, .{entry}) catch "",
            error.BsdtarExtractFailed => i18n_core.allocTr(allocator, .{
                .it = "Impossibile estrarre '{s}' (archivio cifrato, danneggiato o formato non supportato)",
                .en = "Cannot extract '{s}' (archive encrypted, damaged or in an unsupported format)",
            }, .{entry}) catch "",
            else => i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire '{s}' dentro l'archivio: {s}",
                .en = "Cannot open '{s}' inside the archive: {s}",
            }, .{ entry, @errorName(err) }) catch "",
        };
        return .{ .err = msg };
    };
    defer allocator.free(extracted);
    // Ridecodifica il file materializzato: senza frammento → dispatch normale per
    // estensione, nessuna ricorsione nel ramo archivio.
    return decodeImpl(extracted, io, allocator, false);
}

/// Materializza la voce dell'archivio su disco e ne ritorna il path assoluto
/// (posseduto dal chiamante). Riusa il file se già estratto per questa versione.
/// Dove sta la cache, i nomi ammessi e la pulizia: extract_cache.zig.
fn extractArchiveEntry(base_path: []const u8, entry: []const u8, io: std.Io, allocator: std.mem.Allocator, max_size: usize) ![]u8 {
    if (!extract_cache.isSafeEntryName(entry)) return error.UnsafeEntryName;

    const root_path = extract_cache.rootDir(allocator) orelse return error.NoCacheDir;
    defer allocator.free(root_path);

    // Una cartella per versione dell'archivio: modificato → chiave nuova →
    // riestrazione automatica.
    const bstat = try std.Io.Dir.cwd().statFile(io, base_path, .{});
    var key_buf: [16]u8 = undefined;
    const key_name = std.fmt.bufPrint(&key_buf, "{x}", .{extract_cache.key(base_path, bstat.mtime)}) catch unreachable;

    const rel_out = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ key_name, entry });
    defer allocator.free(rel_out);
    const out_abs = try std.fs.path.join(allocator, &.{ root_path, rel_out });
    errdefer allocator.free(out_abs);

    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);

    // Già estratta (stessa versione dell'archivio)? Riusa senza rileggere, e
    // segnala l'uso alla pulizia (sul file `.used`: la voce non si tocca).
    if (root.statFile(io, rel_out, .{})) |st| {
        if (st.kind == .file) {
            extract_cache.markUsed(io, root, key_name);
            return out_abs;
        }
    } else |_| {}

    var dest = try root.createDirPathOpen(io, key_name, .{});
    defer dest.close(io);

    // Estrazione ATOMICA: scrivi su un `.part` e rinomina solo a estrazione
    // completa. La statFile di riuso sopra cerca `entry` (mai il `.part`), quindi un
    // file parziale lasciato da un crash duro (SIGKILL, kernel panic) non viene mai
    // riusato come cache valida: alla riapertura manca `entry` → riestrazione.
    var tmp_buf: [extract_cache.part_name_max]u8 = undefined;
    const tmp_name = extract_cache.partName(&tmp_buf);

    const ext = getExtension(base_path);
    (if (isTarExt(ext))
        extractTarEntry(base_path, entry, tmp_name, io, dest, max_size)
    else if (isZipArchiveExt(ext))
        extractZipEntry(base_path, entry, tmp_name, io, dest, allocator, max_size)
    else
        bsdtar_extract.extractEntry(base_path, entry, tmp_name, io, dest, allocator, max_size)) catch |err| {
        // Estrazione fallita a metà (disco pieno, archivio corrotto…): rimuovi il
        // parziale così non resta a sporcare la cache.
        dest.deleteFile(io, tmp_name) catch {};
        return err;
    };
    // Il `.part` sta in cima alla cartella dell'archivio: la sottocartella della
    // voce (`dir/b.txt`) va creata prima di rinominarlo lì.
    if (std.fs.path.dirname(entry)) |dn| dest.createDirPath(io, dn) catch {};
    dest.rename(tmp_name, dest, entry, io) catch |err| {
        dest.deleteFile(io, tmp_name) catch {};
        // Un'altra estrazione della stessa voce è arrivata prima e qualcuno la sta
        // già leggendo: su Windows un file aperto non si sostituisce. La voce c'è,
        // ed è quella buona.
        if (dest.statFile(io, entry, .{})) |st| {
            if (st.kind == .file) return out_abs;
        } else |_| {}
        return err;
    };

    const written: u64 = if (dest.statFile(io, entry, .{})) |st| st.size else |_| 0;
    extract_cache.noteExtracted(io, allocator, root_path, written);
    return out_abs;
}

fn extractZipEntry(base_path: []const u8, entry: []const u8, out_name: []const u8, io: std.Io, dest: std.Io.Dir, allocator: std.mem.Allocator, max_size: usize) !void {
    var file = try std.Io.Dir.cwd().openFile(io, base_path, .{});
    defer file.close(io);
    var rbuf: [8192]u8 = undefined;
    var reader = file.reader(io, &rbuf);

    // Localizza la central directory col seeking (EOCD/ZIP64) SENZA iterare le
    // voci: `Iterator.next()` abortirebbe su una entry cifrata/multi-disk anche se
    // non è quella cercata. Poi scan lenient della CD, coerente col listato — usa
    // il nome della CENTRAL directory, così il file estratto combacia con `out_abs`.
    const iter = try std.zip.Iterator.init(&reader);
    const cd_read: usize = @intCast(@min(iter.cd_size, @as(u64, 256 * 1024 * 1024)));
    const cd = try allocator.alloc(u8, cd_read);
    defer allocator.free(cd);
    try reader.seekTo(iter.cd_zip_offset);
    reader.interface.readSliceAll(cd) catch |err| switch (err) {
        error.EndOfStream => {},
        else => return error.ZipReadFailed,
    };

    const max32 = std.math.maxInt(u32);
    var pos: usize = 0;
    while (pos + 46 <= cd.len) {
        if (!std.mem.eql(u8, cd[pos..][0..4], &std.zip.central_file_header_sig)) break;
        const method = std.mem.readInt(u16, cd[pos + 10 ..][0..2], .little);
        var comp_size: u64 = std.mem.readInt(u32, cd[pos + 20 ..][0..4], .little);
        var unc_size: u64 = std.mem.readInt(u32, cd[pos + 24 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, cd[pos + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, cd[pos + 30 ..][0..2], .little);
        const comment_len = std.mem.readInt(u16, cd[pos + 32 ..][0..2], .little);
        var local_off: u64 = std.mem.readInt(u32, cd[pos + 42 ..][0..4], .little);

        const entry_end = pos + 46 + @as(usize, name_len) + extra_len + comment_len;
        if (entry_end > cd.len) break;
        const name = cd[pos + 46 ..][0..name_len];

        // ZIP64: campi saturati → valori reali nell'extra 0x0001, nell'ordine
        // uncompressed, compressed, local_header_offset (solo quelli saturati).
        if (unc_size == max32 or comp_size == max32 or local_off == max32) {
            var extra = cd[pos + 46 + name_len ..][0..extra_len];
            while (extra.len >= 4) {
                const id = std.mem.readInt(u16, extra[0..2], .little);
                const sz = std.mem.readInt(u16, extra[2..4], .little);
                if (4 + @as(usize, sz) > extra.len) break;
                if (id == 0x0001) {
                    var f = extra[4 .. 4 + sz];
                    if (unc_size == max32 and f.len >= 8) {
                        unc_size = std.mem.readInt(u64, f[0..8], .little);
                        f = f[8..];
                    }
                    if (comp_size == max32 and f.len >= 8) {
                        comp_size = std.mem.readInt(u64, f[0..8], .little);
                        f = f[8..];
                    }
                    if (local_off == max32 and f.len >= 8) {
                        local_off = std.mem.readInt(u64, f[0..8], .little);
                    }
                    break;
                }
                extra = extra[4 + sz ..];
            }
        }

        if (std.mem.eql(u8, name, entry)) {
            if (unc_size > max_size) return error.EntryTooLarge;
            return extractZipData(&reader, dest, io, out_name, method, unc_size, local_off);
        }
        pos = entry_end;
    }
    return error.EntryNotFound;
}

/// Decomprime una singola entry ZIP (store/deflate) dallo stream posizionato,
/// leggendo il local header per l'offset dei dati e scrivendo `entry` sotto `dest`.
fn extractZipData(reader: *std.Io.File.Reader, dest: std.Io.Dir, io: std.Io, out_name: []const u8, method: u16, unc_size: u64, local_off: u64) !void {
    try reader.seekTo(local_off);
    var lfh: [30]u8 = undefined;
    try reader.interface.readSliceAll(&lfh);
    if (!std.mem.eql(u8, lfh[0..4], &std.zip.local_file_header_sig)) return error.ZipBadFileOffset;
    const l_name = std.mem.readInt(u16, lfh[26..][0..2], .little);
    const l_extra = std.mem.readInt(u16, lfh[28..][0..2], .little);
    const data_off = local_off + 30 + @as(u64, l_name) + @as(u64, l_extra);

    var out = try createDestFile(dest, io, out_name);
    defer out.close(io);
    var obuf: [8192]u8 = undefined;
    var fw = out.writer(io, &obuf);

    try reader.seekTo(data_off);
    switch (method) {
        0 => try reader.interface.streamExact64(&fw.interface, unc_size),
        8 => {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var dc = std.compress.flate.Decompress.init(&reader.interface, .raw, &window);
            try dc.reader.streamExact64(&fw.interface, unc_size);
        },
        else => return error.UnsupportedCompressionMethod,
    }
    try fw.end();
}

fn extractTarEntry(base_path: []const u8, entry: []const u8, out_name: []const u8, io: std.Io, dest: std.Io.Dir, max_size: usize) !void {
    var file = try std.Io.Dir.cwd().openFile(io, base_path, .{});
    defer file.close(io);
    var rbuf: [8192]u8 = undefined;
    var reader = file.reader(io, &rbuf);

    var magic: [2]u8 = .{ 0, 0 };
    _ = try file.readPositionalAll(io, &magic, 0);
    const is_gzip = magic[0] == 0x1f and magic[1] == 0x8b;

    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var dec: std.compress.flate.Decompress = undefined;
    var src: *std.Io.Reader = &reader.interface;
    if (is_gzip) {
        dec = std.compress.flate.Decompress.init(&reader.interface, .gzip, &window);
        src = &dec.reader;
    }

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(src, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });
    while (try it.next()) |f| {
        if (f.kind != .file) continue;
        if (!std.mem.eql(u8, f.name, entry)) continue;
        if (f.size > max_size) return error.EntryTooLarge;

        var out_file = try createDestFile(dest, io, out_name);
        defer out_file.close(io);
        var obuf: [8192]u8 = undefined;
        var fw = out_file.writer(io, &obuf);
        try it.streamRemaining(f, &fw.interface);
        try fw.end();
        return;
    }
    return error.EntryNotFound;
}

/// Crea (con eventuali sottocartelle) e apre in scrittura il file di output per
/// una voce, sotto `dest`.
fn createDestFile(dest: std.Io.Dir, io: std.Io, name: []const u8) !std.Io.File {
    if (std.fs.path.dirname(name)) |dn| {
        var parent = try dest.createDirPathOpen(io, dn, .{});
        defer parent.close(io);
        return parent.createFile(io, std.fs.path.basename(name), .{});
    }
    return dest.createFile(io, name, .{});
}

/// Sostituisce il testo di `d` con una copia sanificata se non è UTF-8 valido
/// (byte non validi → U+FFFD). Senza memoria resta com'è: i consumatori che
/// iterano per codepoint usano comunque `utf8_lossy`.
fn ensureValidText(d: *Decoded, allocator: std.mem.Allocator) void {
    const text: *[]const u8 = switch (d.*) {
        .text => |*t| t,
        .text_partial => |*t| &t.content,
        .markdown => |*m| &m.content,
        else => return,
    };
    const clean = (utf8_lossy.sanitized(allocator, text.*) catch return) orelse return;
    allocator.free(text.*);
    text.* = clean;
}

/// Budget complessivo di heap per un singolo decode (Fase A1): protegge
/// contro file ostili o formati nuovi senza tetti ad-hoc, convertendo picchi
/// da decine di GB in `OutOfMemory` gestiti invece dell'OOM killer.
/// Su desktop scala con la dimensione effettiva del contenuto (`content_len * 12`,
/// con minimo 1 GiB e senza tetto fisso), così file grandi ma validi (es. PNG
/// 11900×11900 RGBA o CSV da 62 MB a celle corte sotto `ZUER_MAX_MB=100`) non
/// vengono rifiutati. Su Android resta il budget più stretto basato su `max_size`.
fn decodeHeapBudget(content_len: usize, max_size: usize) usize {
    if (comptime builtin.abi == .android) return @max(max_size *| 2, 128 * 1024 * 1024);
    const floor: usize = 1024 * 1024 * 1024;
    return @max(content_len *| 12, floor);
}

/// Decodifica ad alta risoluzione tramite l'export opzionale `zuer_decode_hires`
/// (#73): per i PDF `target_param` è il DPI (es. 400..600), per le immagini è
/// il lato massimo `max_dim`. Ritorna `null` se il plugin non espone l'export.
pub fn decodeHiRes(path: []const u8, io: std.Io, allocator: std.mem.Allocator, target_param: u32) ?Decoded {
    const target = DocTarget.parse(path);
    const clean_path = target.path;
    const ext = getExtension(clean_path);

    var max_size: usize = defaultMaxSize(io, allocator);
    if (getenv("ZUER_MAX_MB")) |val| {
        if (std.fmt.parseInt(usize, std.mem.span(val), 10)) |mb| {
            max_size = mb * 1024 * 1024;
        } else |_| {}
    }

    if (target.archiveEntry()) |entry| {
        if (isArchiveExt(ext)) {
            const extracted = extractArchiveEntry(clean_path, entry, io, allocator, max_size) catch return null;
            defer allocator.free(extracted);
            return decodeHiRes(extracted, io, allocator, target_param);
        }
    }

    const stat = std.Io.Dir.cwd().statFile(io, clean_path, .{}) catch return null;
    if (stat.kind != .file) return null;

    var hires_fn: ?DecodeHiResFn = null;
    var content_prefix: usize = std.math.maxInt(usize);
    {
        plugin_cache_mutex.lockUncancelable(io);
        defer plugin_cache_mutex.unlock(io);
        plugin_cache_io = io;
        ensureForExtLocked(ext, io, allocator);
        if (findPluginByExtension(ext)) |p| {
            hires_fn = p.decode_hires_fn;
            content_prefix = p.content_prefix;
        }
    }
    if (hires_fn == null) {
        var probe_buf: [binary_probe_bytes]u8 = undefined;
        const probe = probeFile(io, clean_path, &probe_buf) catch return null;
        const det = detect.detect(probe, stat.size);
        if (det.plugin) |name| {
            if (!det.truncated) {
                plugin_cache_mutex.lockUncancelable(io);
                defer plugin_cache_mutex.unlock(io);
                loadPluginByNameLocked(name, io, allocator);
                if (findPluginByName(name)) |p| {
                    hires_fn = p.decode_hires_fn;
                    content_prefix = p.content_prefix;
                }
            }
        }
    }
    const fn_val = hires_fn orelse return null;

    const file_size: usize = @intCast(stat.size);
    const to_read = @min(content_prefix, file_size);
    if (to_read > max_size) return null;

    const content: []u8 = if (to_read == 0)
        allocator.alloc(u8, 0) catch return null
    else blk: {
        var f = std.Io.Dir.cwd().openFile(io, clean_path, .{}) catch return null;
        defer f.close(io);
        const buf = allocator.alloc(u8, to_read) catch return null;
        const got = f.readPositionalAll(io, buf, 0) catch {
            allocator.free(buf);
            return null;
        };
        if (got == to_read) break :blk buf;
        const shrunk = allocator.realloc(buf, got) catch buf[0..got];
        break :blk shrunk;
    };

    var capped = CappedAllocator.init(allocator, decodeHeapBudget(content.len, max_size), content.len);
    var cap_alloc = capped.allocator();
    const res_c = fn_val(
        SliceC.fromSlice(path),
        SliceC.fromSlice(content),
        target_param,
        @ptrCast(&io),
        @ptrCast(&cap_alloc),
    );
    return res_c.toDecoded(allocator) catch null;
}

fn decodeImpl(path: []const u8, io: std.Io, allocator: std.mem.Allocator, coarse: bool) ?Decoded {
    const target = DocTarget.parse(path);
    const clean_path = target.path;

    // Limite di dimensione proporzionale alla memoria disponibile; ZUER_MAX_MB lo
    // forza a un valore assoluto. Pre-check via stat per rifiutare i file troppo
    // grandi prima di allocarli.
    var max_size: usize = defaultMaxSize(io, allocator);
    if (getenv("ZUER_MAX_MB")) |val| {
        if (std.fmt.parseInt(usize, std.mem.span(val), 10)) |mb| {
            max_size = mb * 1024 * 1024;
        } else |_| {}
    }

    // Anteprima di un file DENTRO un archivio: `archivio.zip#voce`.
    if (!coarse) {
        if (target.archiveEntry()) |entry| {
            if (entry.len > 0)
                return decodeArchiveEntry(clean_path, entry, io, allocator, max_size);
        }
    }

    const stat = std.Io.Dir.cwd().statFile(io, clean_path, .{}) catch |err| {
        const msg = i18n_core.allocTr(allocator, .{
            .it = "Impossibile ottenere informazioni sul file: {s} ({s})",
            .en = "Cannot get information about the file: {s} ({s})",
        }, .{ clean_path, @errorName(err) }) catch "";
        return .{ .err = msg };
    };
    // Solo file regolari: aprire una FIFO blocca finché qualcuno non ci scrive (il
    // thread che decodifica resterebbe appeso per sempre, e con lui la chiusura);
    // un device a caratteri non ha una dimensione da leggere.
    if (stat.kind != .file) {
        const msg = i18n_core.allocTr(allocator, .{ .it = "Non è un file regolare ({s}): {s}", .en = "Not a regular file ({s}): {s}" }, .{ @tagName(stat.kind), clean_path }) catch "";
        return .{ .err = msg };
    }
    // Il limite di dimensione NON viene applicato qui su `stat.size`: un plugin
    // path-based (`zuer_content_prefix = 0`, es. archivi grandi) non carica il
    // file in RAM e deve poter aprire anche archivi da molti GB. Il tetto viene
    // verificato più sotto su `to_read` — i byte che si allocheranno davvero —
    // così i plugin whole-file restano protetti mentre quelli streaming no.

    const mtime_ns: i128 = stat.mtime.nanoseconds;

    // Fase coarse: se esiste una mesh coarse cachata (geometria + texture 256²)
    // valida per questo file (mtime combaciante), ricostruiscila senza leggere né
    // ridecodificare i decine di MB del sorgente → ritorno quasi istantaneo. Miss
    // → si prosegue col decode coarse normale (che popolerà anche questa cache).
    if (coarse) {
        if (meshcache.readCoarse(allocator, clean_path, mtime_ns)) |m|
            return .{ .mesh = m };
    }

    // Risolve il decoder dal registro PRIMA di leggere il contenuto: prima per
    // estensione dichiarata dai plugin stessi, poi immagine per byte magici
    // (basta un piccolo prefisso), infine "text" come fallback. Così la fase
    // coarse di un plugin senza `zuer_decode_coarse` ritorna subito null senza
    // pagare la lettura dell'intero file, e la lettura completa avviene solo
    // quando un decode verrà davvero eseguito.
    const ext = getExtension(clean_path);

    var ext_fn: ?DecodeFn = null;
    var ext_found = false;
    var ext_is_text = false;
    var ext_prefix: usize = std.math.maxInt(usize);
    var text_fn: ?DecodeFn = null;
    {
        plugin_cache_mutex.lockUncancelable(io);
        defer plugin_cache_mutex.unlock(io);
        // `closePluginCache` non riceve un `io`: se lo prende da qui.
        plugin_cache_io = io;
        ensureForExtLocked(ext, io, allocator);
        if (findPluginByExtension(ext)) |p| {
            ext_found = true;
            ext_is_text = std.mem.eql(u8, p.type_name, "text");
            ext_fn = if (coarse) p.decode_coarse_fn else p.decode_fn;
            ext_prefix = p.content_prefix;
        } else {
            // Estensione sconosciuta anche dopo la risoluzione: il plugin
            // giusto lo dirà il rilevamento per byte magici qui sotto; il
            // testo serve come ultimo fallback. Il plugin immagine NON si
            // carica più a scatola chiusa: solo se il probe lo indica.
            loadPluginByNameLocked("text", io, allocator);
            if (findPluginByName("text")) |p| {
                text_fn = if (coarse) p.decode_coarse_fn else p.decode_fn;
            }
        }
    }

    // Fase coarse senza estensione nota → null subito, senza toccare il file:
    // l'unico plugin con `zuer_decode_coarse` (glb) ha un'estensione, e l'host
    // farà comunque il decode full.
    if (coarse and !ext_found) return null;

    var decode_fn: ?DecodeFn = ext_fn;
    var content_prefix: usize = ext_prefix;
    // Rilevamento per contenuto (detect.zig), indipendente dall'estensione:
    // per le estensioni ignote, e per quelle che il manifest manda al plugin
    // `text` (un PNG salvato come `.txt`, un tar.gz chiamato `.log`). Gli altri
    // plugin per estensione sniffano già da soli (stb, libav, gzip in tar.zig).
    // Costo: un solo read di 8 KB, che serve anche al verdetto "binario".
    if (!ext_found or (ext_is_text and !coarse)) {
        var probe_buf: [binary_probe_bytes]u8 = undefined;
        const probe = probeFile(io, clean_path, &probe_buf) catch |err| {
            const msg = i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire o leggere il file: {s} ({s})",
                .en = "Cannot open or read the file: {s} ({s})",
            }, .{ clean_path, @errorName(err) }) catch "";
            return .{ .err = msg };
        };
        const det = detect.detect(probe, stat.size);
        // Troncato: errore chiaro solo senza estensione. Con un'estensione di
        // testo vince il testo (un `.txt` che contiene solo "GIF89a" è testo).
        if (det.truncated and !ext_found) {
            const msg = i18n_core.allocTr(allocator, .{
                .it = "File {s} incompleto o corrotto: header troncato ({d} byte).",
                .en = "{s} file incomplete or corrupt: truncated header ({d} bytes).",
            }, .{ det.label, stat.size }) catch "";
            return .{ .err = msg };
        }
        var routed = false;
        if (det.plugin) |name| {
            if (!det.truncated and !std.mem.eql(u8, name, "text")) {
                plugin_cache_mutex.lockUncancelable(io);
                defer plugin_cache_mutex.unlock(io);
                loadPluginByNameLocked(name, io, allocator);
                if (findPluginByName(name)) |p| {
                    decode_fn = if (coarse) p.decode_coarse_fn else p.decode_fn;
                    content_prefix = p.content_prefix;
                    routed = true;
                }
            }
        }
        if (!routed and !ext_found) {
            if (det.plugin) |name| {
                const msg = i18n_core.allocTr(allocator, .{
                    .it = "Formato {s} riconosciuto, ma il plugin '{s}' non è disponibile.",
                    .en = "{s} format recognized, but the '{s}' plugin is not available.",
                }, .{ det.label, name }) catch "";
                return .{ .err = msg };
            }
            if (det.known()) {
                const msg = i18n_core.allocTr(allocator, .{
                    .it = "Formato riconosciuto ma non supportato: {s} ({s}).",
                    .en = "Format recognized but not supported: {s} ({s}).",
                }, .{ det.label, det.mime }) catch "";
                return .{ .err = msg };
            }
            // Il fallback è il plugin `text`, che leggerebbe TUTTO il file solo
            // per scoprire dai primi 8 KB che è binario: il verdetto si dà QUI,
            // sul probe già letto e con lo stesso criterio del plugin.
            if (probeLooksBinary(probe)) {
                const msg = allocator.dupe(u8, i18n_core.tr(.{
                    .it = "Formato non riconosciuto o file binario non UTF-8.",
                    .en = "Unrecognized format, or binary file that is not UTF-8.",
                })) catch "";
                return .{ .err = msg };
            }
            decode_fn = text_fn;
            content_prefix = std.math.maxInt(usize);
        }
    }

    // In fase coarse un plugin senza `zuer_decode_coarse` → null: l'host farà il full.
    if (coarse and decode_fn == null) return null;
    const decode_fn_val = decode_fn orelse {
        const why = if (linked_plugins.len > 0 or !plugin_abi) i18n_core.tr(.{ .it = "non incluso in questa build", .en = "not included in this build" }) else i18n_core.tr(.{
            .it = "cartella decoders/ vuota o mancante",
            .en = "decoders/ folder empty or missing",
        });
        const msg = i18n_core.allocTr(allocator, .{
            .it = "Nessun plugin decoder disponibile per '.{s}' ({s})",
            .en = "No decoder plugin available for '.{s}' ({s})",
        }, .{ ext, why }) catch "";
        return .{ .err = msg };
    };

    // Legge solo quanto dichiarato dal plugin (`zuer_content_prefix`): 0 = il
    // plugin lavora dal path (pdf), N = bastano i primi N byte (media: header
    // sniffing — un video multi-GB non va caricato in RAM per il poster).
    // Default (nessun export): file intero, comportamento storico.
    const file_size: usize = @intCast(stat.size);
    const to_read = @min(content_prefix, file_size);
    // Il limite si applica QUI, su ciò che verrà davvero allocato (`to_read`), non
    // sulla dimensione del file su disco: un plugin path-based (`content_prefix=0`,
    // `to_read=0`, es. archivi) apre qualsiasi dimensione senza rischio di OOM,
    // mentre i plugin whole-file (`content_prefix=maxInt`, `to_read=file_size`)
    // restano protetti esattamente come prima.
    if (to_read > max_size) {
        const msg = i18n_core.allocTr(allocator, .{
            .it = "File troppo grande: {d} MB (limite {d} MB{s}).\nIl caricamento rischierebbe di esaurire la memoria.",
            .en = "File too large: {d} MB (limit {d} MB{s}).\nLoading it could exhaust the memory.",
        }, .{ to_read / (1024 * 1024), max_size / (1024 * 1024), if (plugin_abi) i18n_core.tr(.{ .it = ", ~metà della memoria disponibile", .en = ", ~half of the available memory" }) else "" }) catch "";
        return .{ .err = msg };
    }
    const content: []u8 = if (to_read == 0) &.{} else if (to_read < file_size) blk: {
        // Prefisso parziale: si legge esattamente to_read byte dall'inizio.
        // Mai un letterale in `.err`: `Decoded.deinit` lo libera. Vuoto, come altrove.
        const buf = allocator.alloc(u8, to_read) catch return .{ .err = "" };
        var file = std.Io.Dir.cwd().openFile(io, clean_path, .{}) catch |err| {
            allocator.free(buf);
            const msg = i18n_core.allocTr(allocator, .{
                .it = "Impossibile aprire o leggere il file: {s} ({s})",
                .en = "Cannot open or read the file: {s} ({s})",
            }, .{ clean_path, @errorName(err) }) catch "";
            return .{ .err = msg };
        };
        defer file.close(io);
        var rbuf: [4096]u8 = undefined;
        var reader = file.readerStreaming(io, &rbuf);
        reader.interface.readSliceAll(buf) catch |err| {
            // File cambiato/troncato tra stat e read: errore pulito, niente prefisso a metà.
            allocator.free(buf);
            const msg = i18n_core.allocTr(allocator, .{
                .it = "Impossibile leggere il file: {s} ({s})",
                .en = "Cannot read the file: {s} ({s})",
            }, .{ clean_path, @errorName(err) }) catch "";
            return .{ .err = msg };
        };
        break :blk buf;
    } else std.Io.Dir.cwd().readFileAlloc(io, clean_path, allocator, std.Io.Limit.limited(max_size)) catch |err| {
        const msg = i18n_core.allocTr(allocator, .{
            .it = "Impossibile aprire o leggere il file: {s} ({s})",
            .en = "Cannot open or read the file: {s} ({s})",
        }, .{ clean_path, @errorName(err) }) catch "";
        return .{ .err = msg };
    };
    // Da qui in poi `content` appartiene al plugin (vedi contratto in DecodeFn):
    // lo libera lui, anche in caso di errore. Avvolgiamo `allocator` in un
    // `CappedAllocator` (Fase A1): ogni allocazione dentro il plugin è contata
    // contro il tetto di memoria del decode, ma i buffer restituiti appartengono
    // direttamente a `allocator` e vengono liberati normalmente dall'host.
    var capped = CappedAllocator.init(allocator, decodeHeapBudget(content.len, max_size), content.len);
    const plugin_alloc = capped.allocator();
    const decoded_c = decode_fn_val(
        SliceC.fromSlice(path),
        SliceC.fromSlice(content),
        &io,
        &plugin_alloc,
    );

    // Convert the C-compatible decoded structure back to Zig union
    var decoded_data = decoded_c.toDecoded(allocator) catch |err| {
        // La conversione non ha toccato nulla: il risultato è ancora tutto del plugin
        // e va liberato qui.
        decoded_c.deinit(allocator);
        const msg = i18n_core.allocTr(allocator, .{
            .it = "Errore conversione struttura C in plugin: {s}",
            .en = "Error converting the C structure from the plugin: {s}",
        }, .{@errorName(err)}) catch "";
        return .{ .err = msg };
    };

    // Il testo dei plugin deve essere UTF-8 valido: chi lo consuma (la stampa in
    // PDF, per dire) lo itera per codepoint, e office copia i byte dell'XML così
    // come sono. Si controlla qui, una volta sola e per tutti: su un testo già
    // valido (il plugin `text` sanifica da sé) è una sola passata senza copie.
    ensureValidText(&decoded_data, allocator);

    // Foglio attivo di un workbook: dal target canonico `DocTarget` (Fase A2).
    if (decoded_data == .workbook) {
        if (target.sheetNumber()) |n| {
            const wb = &decoded_data.workbook;
            if (n - 1 < wb.sheets.len) wb.active = n - 1;
        }
    }

    // Popola/aggiorna la cache mesh coarse dal decode full (texture downscalate a
    // 256²) → la prossima apertura/ritorno usa il fast-path sopra, senza toccare
    // il file né il decoder. Best-effort, non blocca il ritorno.
    if (!coarse and decoded_data == .mesh)
        meshcache.writeCoarse(allocator, clean_path, mtime_ns, &decoded_data.mesh);

    return decoded_data;
}

fn asciiEqualIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

pub const getExtension = pathfrag.extension;

test "decodeHeapBudget: calcolo da content_len su desktop (min 1 GiB, *12, senza tetto 3 GB)" {
    const gib: usize = 1024 * 1024 * 1024;
    const mib: usize = 1024 * 1024;
    if (comptime builtin.abi == .android) {
        try std.testing.expectEqual(@as(usize, 128 * mib), decodeHeapBudget(0, 32 * mib));
        try std.testing.expectEqual(@as(usize, 200 * mib), decodeHeapBudget(0, 100 * mib));
        return;
    }
    // Anche con ZUER_MAX_MB=100 il minimo su desktop resta 1 GiB (PNG 11900×11900 e CSV 62 MB).
    try std.testing.expectEqual(gib, decodeHeapBudget(0, 100 * mib));
    try std.testing.expectEqual(gib, decodeHeapBudget(62 * mib, 100 * mib));
    // Oltre ~85.3 MiB prevale content_len * 12, senza il vecchio tetto fisso di 3 GB.
    try std.testing.expectEqual(@as(usize, 100 * mib * 12), decodeHeapBudget(100 * mib, 100 * mib));
    if (@sizeOf(usize) >= 8) {
        try std.testing.expectEqual(@as(usize, 512 * mib * 12), decodeHeapBudget(512 * mib, 100 * mib));
    }
    // Nessun overflow su valori estremi.
    try std.testing.expectEqual(std.math.maxInt(usize), decodeHeapBudget(std.math.maxInt(usize), 100 * mib));
}
