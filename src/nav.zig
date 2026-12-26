//! Navigazione e caricamento file di zuer-gui — la logica "latest-wins".
//!
//! Contiene la navigazione tra i file della cartella (frecce), l'installazione
//! del contenuto decodificato (`applyDecoded`, unico a toccare il renderer), il
//! loader asincrono della navigazione a cache-miss (`postLoad`/`loadWorker`),
//! il decode iniziale in background (`decodeInitial`) e il prefetch dei vicini
//! (`prefetchWorker`). Estratto da gui.zig: stesse funzioni, stesso comportamento.

const std = @import("std");
const zicro = @import("zicro");
const decoder_mod = @import("decoder.zig");
const scheduler = @import("scheduler.zig");
const compose = @import("compose.zig");
const loader_mod = @import("loader.zig");
const text_render = @import("text_render.zig");
// Player video nativo (libav): la navigazione verso/da un video lo avvia/ferma.
const videomod = @import("video.zig");
const yt_search = @import("yt_search.zig");
// Content-kind classification (path/decode → WinKind) + geometria iniziale finestra.
const layout = @import("layout.zig");
const gui_state_mod = @import("gui_state.zig");
const vtcache = @import("vtcache.zig");
const unicode_path = @import("unicode_path.zig");
const GuiAppState = gui_state_mod.GuiAppState;
const Prefetched = gui_state_mod.Prefetched;
const resetScroll = gui_state_mod.resetScroll;
const freeTextLines = gui_state_mod.freeTextLines;
const rgbToRgba = gui_state_mod.rgbToRgba;
const isPdfPath = gui_state_mod.isPdfPath;
const build_options = @import("build_options");
/// Vulkan mesh/text renderer available (Linux + Windows). Comptime so the GPU code links
/// only when enabled. Distinct from `has_video`: on Windows Vulkan is on but video is off.
const native = build_options.gpu;
/// libav-backed native video player available. Gates every call into `videomod`'s
/// real player API.
const has_video = build_options.video;

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// Estrae dalla cache il file già decodificato per `path` (e lo rimuove),
/// oppure `null` se non pronto. Chiamato dal thread main alla navigazione.
pub fn cacheTake(state: *GuiAppState, path: []const u8) ?Prefetched {
    state.pf.mutex.lockUncancelable(state.io);
    defer state.pf.mutex.unlock(state.io);
    if (state.pf.cache.fetchRemove(path)) |kv| {
        state.gpa.free(kv.key);
        return kv.value;
    }
    return null;
}

/// Imposta i due vicini da tenere in cache (duplica i percorsi) e sveglia il
/// thread di prefetch. `null` = nessun vicino su quel lato.
pub fn requestPrefetch(state: *GuiAppState, a: ?[]const u8, b: ?[]const u8) void {
    state.pf.mutex.lockUncancelable(state.io);
    for (&state.pf.want, [2]?[]const u8{ a, b }) |*slot, want| {
        if (slot.*) |old| state.gpa.free(old);
        slot.* = if (want) |w| (state.gpa.dupe(u8, w) catch null) else null;
    }
    state.pf.dirty = true;
    state.pf.mutex.unlock(state.io);
    state.pf.cond.signal(state.io);
}

/// Programma il prefetch dei file immediatamente prima/dopo quello corrente
/// nella lista della cartella. No-op per liste ≤1 o indice ignoto.
/// Lo snapshot dei percorsi avviene sotto `shared.mutex`: l'esploratore file
/// (tasto `f`) può ricostruire `file_list` dal thread finestra mentre un thread
/// loader arriva qui dopo l'apply. Nessun chiamante detiene già quel lock.
pub fn schedulePrefetchAround(state: *GuiAppState) void {
    var buf: [2]?[]u8 = .{ null, null };
    {
        state.shared.mutex.lockUncancelable(state.io);
        defer state.shared.mutex.unlock(state.io);
        // PDF multipagina: i "vicini" sono le pagine ±1 (cambio pagina istantaneo).
        if (!pdfPageNeighborsLocked(state, &buf)) {
            folderNeighborsLocked(state, &buf) catch return;
        }
    }
    defer for (buf) |p| if (p) |x| state.gpa.free(x);
    requestPrefetch(state, buf[0], buf[1]);
}

/// Riempie `buf` con le pagine ±1 se il contenuto corrente è un PDF multipagina.
/// Sotto `shared.mutex`. false = non è un PDF paginato.
fn pdfPageNeighborsLocked(state: *GuiAppState, buf: *[2]?[]u8) bool {
    const cur = state.shared.current_file_path;
    if (!isPdfPath(cur) or state.shared.decoded != .image) return false;
    const total = state.shared.decoded.image.total_pages;
    if (total <= 1) return false;
    const target = decoder_mod.DocTarget.parse(cur);
    const page = target.pageNumber();
    if (page > 1) buf[0] = gui_state_mod.pdfPagePath(state.gpa, target.path, page - 1) catch null;
    if (page < total) buf[1] = gui_state_mod.pdfPagePath(state.gpa, target.path, page + 1) catch null;
    return true;
}

/// Vicini nella lista della cartella (prev/next), sotto `shared.mutex`.
fn folderNeighborsLocked(state: *GuiAppState, buf: *[2]?[]u8) !void {
    {
        const idx = state.current_file_index orelse return error.NoIndex;
        const n = state.file_list.items.len;
        if (n <= 1) return error.NoNeighbors;
        const prev_i = if (idx == 0) n - 1 else idx - 1;
        const next_i = (idx + 1) % n;
        for (buf, [2]usize{ prev_i, next_i }) |*out, i| {
            if (i == idx) continue; // liste di 2: prev==next==state va evitato
            // Il player di un file multimediale non si prepara in anticipo, e
            // senza quello il resto (poster, scheda) non serve: vedi `needsPlayer`.
            if (needsPlayer(state.file_list.items[i])) continue;
            out.* = listedPath(state, i) catch null;
        }
    }
}

/// Percorso del file `i` della lista: `list_dir` + nome. Con `shared.mutex`
/// acquisito (lista e cartella cambiano insieme). Il chiamante libera.
fn listedPath(state: *GuiAppState, i: usize) ![]u8 {
    const filename = state.file_list.items[i];
    if (state.list_dir.len == 0) return state.gpa.dupe(u8, filename);
    return std.fs.path.join(state.gpa, &.{ state.list_dir, filename });
}

/// Percorso del file a cui sono agganciate le frecce, o null se non c'è una
/// lista. Con `shared.mutex` acquisito. Serve quando `current_file_path` è vuoto
/// (stream in riproduzione) e occorre comunque sapere «dove si era».
pub fn anchorPathLocked(state: *GuiAppState) ?[]u8 {
    const i = state.current_file_index orelse return null;
    if (i >= state.file_list.items.len) return null;
    return listedPath(state, i) catch null;
}

/// Il file si apre con un player (video, audio, MIDI)? Per questi la cache dei
/// vicini non si usa: il prefetch non può preparare il player (suonerebbe), e un
/// cache-hit lo farebbe aprire ad `applyDecoded` sul thread finestra, dentro
/// `shared.mutex` — finestra e render fermi per tutta l'apertura, timeout
/// compresi. Passano sempre dal loader, che lo apre fuori dal lock (e se lì
/// fallisce non si riprova sotto: vedi `Prepared.video_failed`).
pub fn needsPlayer(path: []const u8) bool {
    return layout.winKindFromExt(path) == .video or layout.isMidiPath(path);
}

/// Butta l'eventuale voce di cache di `path` (non verrà usata).
fn cacheDrop(state: *GuiAppState, path: []const u8) void {
    var pf = cacheTake(state, path) orelse return;
    pf.deinit(state.gpa);
}

/// Invalida ogni caricamento in volo e restituisce la generazione nuova: chi sta
/// per installare un contenuto che non passa dal loader (uno stream) la prende
/// alla richiesta e la riverifica con `navSuperseded` prima di installare. Con
/// `shared.mutex` acquisito (ordine dei lock `shared` → `nav`).
pub fn claimGeneration(state: *GuiAppState) u32 {
    state.nav.mutex.lockUncancelable(state.io);
    defer state.nav.mutex.unlock(state.io);
    if (state.nav.req) |old| {
        state.gpa.free(old);
        state.nav.req = null;
    }
    state.nav.gen +%= 1;
    return state.nav.gen;
}

/// Posta una richiesta di caricamento asincrono al `loadWorker` e accende lo
/// spinner. Usata dalla navigazione a cache-miss: il decode avviene fuori dal
/// thread finestra, che resta libero di committare i frame dello spinner.
pub fn postLoad(state: *GuiAppState, new_path: []const u8) void {
    // Cache-hit (pagina PDF ±1 prefetchata, file appena lasciato, vicino già
    // pronto): swap sincrono senza spinner. Tutti i chiamanti sono sul thread
    // finestra, quello designato per `applyDecoded`.
    if (needsPlayer(new_path)) {
        cacheDrop(state, new_path);
    } else if (cacheTake(state, new_path)) |pf| {
        installFromCache(state, pf, new_path);
        return;
    }
    enqueueLoad(state, new_path);
}

/// Accoda il decode di `new_path` al loader thread, SENZA passare dalla cache
/// di prefetch: nessun `applyDecoded` sul thread chiamante, quindi va bene
/// anche dal render worker (ricarica dopo un device Vulkan perso).
pub fn enqueueLoad(state: *GuiAppState, new_path: []const u8) void {
    // Duplica prima di toccare lo stato: se l'alloc fallisce nessuna
    // richiesta viene accodata, quindi `loading` non va acceso (spinner
    // infinito senza nessuno che lo spenga).
    const req = state.gpa.dupe(u8, new_path) catch return;
    // Richiesta e spinner si pubblicano INSIEME, sotto `shared.mutex` (ordine dei
    // lock `shared` → `nav`, lo stesso di `applyDecoded`). Prima la richiesta
    // usciva per prima e `loading` veniva acceso dopo: se nel mezzo il loader
    // prendeva e installava un file veloce, il suo `loading = false` arrivava
    // PRIMA di questo `true` e lo spinner restava acceso per sempre (con le
    // frecce ignorate). Così un `applyDecoded` o è già finito, o trova la
    // generazione nuova: se è di una richiesta superata esce senza toccare
    // `loading`, se è di questa lo spegne dopo che è stato acceso.
    state.shared.mutex.lockUncancelable(state.io);
    state.nav.mutex.lockUncancelable(state.io);
    if (state.nav.req) |old| state.gpa.free(old);
    state.nav.req = req;
    state.nav.gen +%= 1;
    state.nav.mutex.unlock(state.io);
    state.shared.loading = true;
    state.shared.file_changed = true;
    state.shared.mutex.unlock(state.io);
    state.nav.cond.signal(state.io);
}

/// Installa `msg` (allocato con `gpa`, ne prende possesso) come messaggio d'errore
/// al posto del contenuto di `path`: si vede come testo ma non entra mai nella
/// cache di prefetch (vedi `parkOutgoingLocked`).
fn applyMessage(state: *GuiAppState, msg: []const u8, path: []const u8, gen: ?u32) !void {
    return applyDecoded(state, .{ .text = msg }, .{ .message = true }, path, gen);
}

/// Un messaggio al posto del contenuto (un file chiesto dal sistema che non si può
/// aprire): supera ogni caricamento in corso, come una navigazione più recente. Sul
/// thread finestra, come `postLoad`.
pub fn showMessage(state: *GuiAppState, path: []const u8, msg: []const u8) void {
    const text = state.gpa.dupe(u8, msg) catch return;
    state.nav.mutex.lockUncancelable(state.io);
    if (state.nav.req) |old| state.gpa.free(old);
    state.nav.req = null;
    state.nav.gen +%= 1;
    const gen = state.nav.gen;
    state.nav.mutex.unlock(state.io);
    // La lista delle frecce è ancora quella della cartella di prima: unita al percorso
    // del messaggio aprirebbe un file con lo stesso nome ma nell'altra cartella.
    state.shared.mutex.lockUncancelable(state.io);
    state.current_file_index = null;
    state.shared.mutex.unlock(state.io);
    applyMessage(state, text, path, gen) catch return;
    resizeToContent(state);
}

/// Un contenuto che non si è potuto installare non resta su uno spinner, su una
/// finestra vuota o sul file di prima col nome nuovo: al suo posto si mostra il
/// motivo, come per un file illeggibile. In pratica sono i modelli 3D: renderer
/// GPU assente, modello senza facce, errore del driver durante l'upload.
fn showApplyFailure(state: *GuiAppState, err: anyerror, path: []const u8, gen: ?u32) void {
    // Device perso durante l'upload: come nel render worker, si butta il renderer
    // e si ricarica il file su un device nuovo. Oltre i tentativi ammessi
    // `rendererLostLocked` dà false e si mostra il messaggio.
    if (err == error.VulkanDeviceLost) {
        state.renderer_mutex.lockUncancelable(state.io);
        const retry = gui_state_mod.rendererLostLocked(state);
        state.renderer_mutex.unlock(state.io);
        if (retry) {
            if (gen) |g| if (navSuperseded(state, g)) return;
            // L'install fallito ha già scritto il percorso nuovo: al secondo giro
            // `applyDecoded` lo prende per lo STESSO file e terrebbe la camera
            // (rotazione, pan) del modello di prima.
            state.shared.mutex.lockUncancelable(state.io);
            state.shared.zoom = 1.0;
            state.shared.yaw = 0.0;
            state.shared.pitch = 0.0;
            state.shared.pan_x = 0.0;
            state.shared.pan_y = 0.0;
            state.shared.mutex.unlock(state.io);
            enqueueLoad(state, path);
            return;
        }
    }
    const msg = switch (err) {
        error.RendererInit, error.VulkanDeviceLost => std.fmt.allocPrint(
            state.gpa,
            "Modello 3D non visualizzabile: renderer GPU (Vulkan) non disponibile.\nMotivo: {s}",
            .{if (state.renderer_error) |e| @errorName(e) else "sconosciuto"},
        ),
        error.EmptyMesh => state.gpa.dupe(u8, "Modello 3D senza geometria da mostrare: il file non contiene facce."),
        error.StageFailed => state.gpa.dupe(u8, "Modello 3D non visualizzabile: il file non contiene vertici, oppure è troppo grande per la memoria disponibile."),
        else => std.fmt.allocPrint(state.gpa, "Impossibile mostrare il file.\nMotivo: {s}", .{@errorName(err)}),
    } catch return;
    applyMessage(state, msg, path, gen) catch {};
}

/// True se una navigazione più recente è arrivata dopo che il worker ha preso
/// `gen` (spam di frecce): il lavoro in corso è ormai superato e va scartato,
/// così il worker non spreca coarse+full+upload su modelli già oltrepassati.
pub fn navSuperseded(state: *GuiAppState, gen: u32) bool {
    state.nav.mutex.lockUncancelable(state.io);
    defer state.nav.mutex.unlock(state.io);
    return gen != state.nav.gen;
}

/// Libera i dati CPU della mesh dopo l'upload su GPU: sono tutti duplicati
/// altrove e non più necessari alla visualizzazione, ma su modelli grossi
/// valgono centinaia di MB. Azzera gli slice così `deinit` non rilibera.
///  - Geometria (vertici/facce/normali/uv/tangenti): interamente interleaved
///    nel buffer staging (il vertex buffer GPU, che resta vivo). Il voxel la
///    ricostruisce da lì on-demand (`voxelizeFromStage`).
///  - Texture (tex_pixels/nrm): baked su disco (cache VT) + pool GPU.
/// Conserva i metadati dei submesh (range indici + base_color): minuscoli e
/// usati dalla voxelizzazione per il colore di fallback.
pub fn freeMeshCpuData(state: *GuiAppState) void {
    if (state.shared.decoded != .mesh) return;
    const mesh = &state.shared.decoded.mesh;
    const free = struct {
        fn s(gpa: std.mem.Allocator, slice: anytype) @TypeOf(slice) {
            if (slice.len > 0) gpa.free(slice);
            return slice[0..0];
        }
    }.s;
    mesh.vertices = free(state.gpa, mesh.vertices);
    mesh.faces = free(state.gpa, mesh.faces);
    mesh.normals = free(state.gpa, mesh.normals);
    mesh.uvs = free(state.gpa, mesh.uvs);
    mesh.tangents = free(state.gpa, mesh.tangents);
    mesh.tex_pixels = free(state.gpa, mesh.tex_pixels);
    // Le texture dei submesh possono essere condivise (dedup atlas glTF):
    // il free dedup-aware libera ogni buffer una volta sola, poi si azzerano
    // gli slice così `deinit` non rilibera.
    decoder_mod.freeSubmeshTextures(mesh.submeshes, state.gpa);
    for (mesh.submeshes) |*sm| {
        sm.tex_pixels = sm.tex_pixels[0..0];
        sm.nrm_tex_pixels = sm.nrm_tex_pixels[0..0];
    }
}

/// Player A/V già aperto FUORI da `shared.mutex` (thread loader): `applyDecoded`
/// lo installa con uno swap invece di aprire il container (dlopen libav, probe,
/// primo frame: centinaia di ms) in sezione critica. `VideoState` è spostabile:
/// decoder e audio sono puntatori heap, nessun thread punta alla struct.
pub const PreparedVideo = struct { vs: videomod.VideoState, first: videomod.VideoFirst, has_video: bool };

/// Tutto ciò che `applyDecoded` userebbe altrimenti calcolare/aprire sotto lock:
/// staging GPU della mesh, RGBA dell'immagine, player A/V, synth MIDI. Viene
/// preparato dal chiamante sul thread di decode (`prepareFor`); `applyDecoded`
/// prende possesso di ciò che usa e libera il resto (anche se abortisce).
pub const Prepared = struct {
    stage: ?loader_mod.GpuStage = null,
    rgba: ?[]align(4) u8 = null,
    /// Catena mip costruita fuori lock su `rgba`: evita il downsample sul
    /// renderWorker (sotto `shared.mutex`) al primo frame di un'immagine.
    mips: compose.MipChain = .{},
    video: ?PreparedVideo = null,
    /// Il player è già stato provato fuori dal lock ed è fallito: `installVideo`
    /// non riprova (sarebbe un secondo giro di timeout con la finestra ferma).
    video_failed: bool = false,
    /// Il contenuto è un messaggio d'errore, non il file (vedi `applyMessage`).
    message: bool = false,
    /// Il contenuto è l'anteprima a bassa risoluzione che precede il decode pieno.
    coarse: bool = false,

    pub fn deinit(self: *Prepared, state: *GuiAppState) void {
        self.mips.deinit(state.gpa);
        if (self.stage) |*s| s.buffer.deinit(state.gpa);
        self.stage = null;
        if (self.rgba) |r| state.gpa.free(r);
        self.rgba = null;
        if (self.video) |*pv| {
            if (has_video) pv.vs.deinit();
            state.gpa.free(pv.first.rgba);
        }
        self.video = null;
    }
};

/// Prepara fuori lock ciò che serve a installare `d` (vedi `Prepared`). `av`:
/// apri anche player video/MIDI — SOLO quando l'install è imminente (loader,
/// decode iniziale): il prefetch NON deve far partire l'audio di un vicino.
pub fn prepareFor(state: *GuiAppState, d: *decoder_mod.Decoded, path: []const u8, av: bool) Prepared {
    var pre: Prepared = .{};
    switch (d.*) {
        .mesh => |*m| {
            pre.stage = loader_mod.stageToGpu(state.gpa, d);
            // Bake della cache VT (piramide mip + scrittura .vtc su disco, secondi
            // sui modelli texturizzati) qui, così `setMeshMaterials` sotto lock
            // trova i file già pronti e li apre soltanto.
            if (native) prewarmVt(state.gpa, m);
        },
        .image => |img| {
            if (rgbToRgba(state.gpa, img.pixels, @intCast(img.width), @intCast(img.height)) catch null) |r| {
                pre.rgba = r;
                // Costruisci la piramide mip QUI fuori lock: il renderWorker la
                // riceve pronta allo swap senza bloccare `shared.mutex` al primo frame.
                pre.mips.ensure(state.gpa, r, @intCast(img.width), @intCast(img.height), 0);
            }
        },
        else => {},
    }
    const playable = av and openableMedia(state.io, path);
    if (has_video and playable and (layout.winKindFromExt(path) == .video or layout.isMidiPath(path))) {
        pre.video = openVideo(state.gpa, path);
        pre.video_failed = pre.video == null;
    }
    return pre;
}

/// Apre (senza toccare lo stato condiviso) il player video, o quello solo-audio
/// come fallback — stessa logica di `startVideo`, ma su una `VideoState` locale.
fn openVideo(gpa: std.mem.Allocator, path: []const u8) ?PreparedVideo {
    var vs: videomod.VideoState = .{};
    if (layout.isMidiPath(path)) {
        const mf = videomod.setupMidi(&vs, path, gpa) catch |e| {
            midiHint(e);
            return null;
        };
        return .{ .vs = vs, .first = mf, .has_video = false };
    }
    const first = videomod.setupVideo(&vs, path, gpa) catch |e| {
        const af = videomod.setupAudio(&vs, path, gpa) catch |e2| {
            std.debug.print("Media non apribile (video: {s}, audio: {s})\n", .{ @errorName(e), @errorName(e2) });
            return null;
        };
        return .{ .vs = vs, .first = af, .has_video = false };
    };
    return .{ .vs = vs, .first = first, .has_video = true };
}

/// Crea (se mancano) i file .vtc delle texture base-color dei submesh: stessa
/// chiave di `setupVtBaseColor` in gpu_renderer, che poi li aprirà soltanto.
/// Atlanti condivisi tra submesh (dedup glTF) vengono processati una volta sola.
fn prewarmVt(gpa: std.mem.Allocator, m: *const decoder_mod.MeshData) void {
    var seen: [32][*]const u8 = undefined;
    var n_seen: usize = 0;
    for (m.submeshes) |sm| {
        if (sm.tex_pixels.len == 0 or sm.tex_width == 0 or sm.tex_height == 0) continue;
        var dup = false;
        for (seen[0..n_seen]) |p| if (p == sm.tex_pixels.ptr) {
            dup = true;
        };
        if (dup) continue;
        if (n_seen < seen.len) {
            seen[n_seen] = sm.tex_pixels.ptr;
            n_seen += 1;
        }
        var map = vtcache.openOrBake(gpa, sm.tex_pixels, @intCast(sm.tex_width), @intCast(sm.tex_height)) catch continue;
        map.deinit();
    }
}

/// Installa il player preparato (se c'è, per questo percorso) o apre il
/// container qui (fallback sincrono, come `startVideo`). Sotto `shared.mutex`.
fn installVideo(state: *GuiAppState, path: []const u8, pre: *Prepared) bool {
    if (pre.video) |pv| {
        pre.video = null;
        state.video = pv.vs;
        gui_state_mod.setAvSrc(state, path, pv.has_video);
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = pv.first.rgba;
        state.shared.static_w = pv.first.w;
        state.shared.static_h = pv.first.h;
        return true;
    }
    if (pre.video_failed) return false;
    return startVideo(state, path);
}

/// Byte effettivi occupati da un contenuto decodificato (cap RAM della cache).
pub fn decodedBytes(d: *const decoder_mod.Decoded) usize {
    return switch (d.*) {
        .image => |img| img.pixels.len,
        .text => |s| s.len,
        .markdown => |m| m.content.len,
        .csv => |c| csvBytes(c),
        .workbook => |w| blk: {
            var n: usize = 0;
            for (w.sheets) |s| n += csvBytes(s.data);
            break :blk n;
        },
        .mesh => |m| blk: {
            var n: usize = std.mem.sliceAsBytes(m.vertices).len + std.mem.sliceAsBytes(m.faces).len +
                std.mem.sliceAsBytes(m.normals).len + std.mem.sliceAsBytes(m.uvs).len +
                std.mem.sliceAsBytes(m.tangents).len + m.tex_pixels.len;
            for (m.submeshes) |sm| n += sm.tex_pixels.len + sm.nrm_tex_pixels.len;
            break :blk n;
        },
        .err => 0,
    };
}

fn csvBytes(c: decoder_mod.CsvData) usize {
    if (c.backing.len > 0) {
        // Arena contigua (CSV zero-copy, XLSX, ODS): peso esatto in O(1) senza
        // sovrastimare le stringhe condivise deduplicate o le celle ripetute.
        const cols = if (c.rows.len > 0) @max(c.headers.len, c.rows[0].len) else c.headers.len;
        return c.backing.len +
            c.headers.len * @sizeOf([]const u8) +
            c.rows.len * (@sizeOf([][]const u8) + cols * @sizeOf([]const u8));
    }
    // Stima: somma delle prime 1000 righe estrapolata (evita O(celle) esatto).
    var n: usize = 0;
    for (c.headers) |h| n += h.len + 16;
    const sample = @min(c.rows.len, 1000);
    var s: usize = 0;
    for (c.rows[0..sample]) |row| {
        for (row) |cell| s += cell.len + 16;
    }
    if (sample > 0) n += s * c.rows.len / sample;
    return n;
}

/// Cap di RAM della cache di prefetch (`ZUER_PREFETCH_MAX_MB`, default 48 MB),
/// applicato ai byte DECODIFICATI (non alla taglia su disco). Letto una volta.
var prefetch_max_cached: ?u64 = null;
pub fn prefetchMaxBytes() u64 {
    if (prefetch_max_cached) |v| return v;
    var mb: u64 = 48;
    if (getenv("ZUER_PREFETCH_MAX_MB")) |v| {
        if (std.fmt.parseInt(u64, std.mem.span(v), 10) catch null) |n| mb = n;
    }
    prefetch_max_cached = mb * 1024 * 1024;
    return prefetch_max_cached.?;
}

/// Vale la pena chiamare `decodeCoarse`? Solo dove il tier coarse è davvero più
/// economico del full: mesh (cache disco calda) e PDF (pdftoppm a bassa
/// risoluzione). Per le immagini il plugin decodifica comunque a piena
/// risoluzione e poi riduce: costerebbe quanto il full e verrebbe buttato
/// (era il caso: ogni immagine su cache-miss veniva decodificata DUE volte).
fn coarseWorthwhile(path: []const u8) bool {
    return layout.winKindFromExt(path) == .mesh or isPdfPath(path);
}

/// Il risultato coarse va mostrato come anteprima progressiva? Mesh sempre;
/// pagina PDF a bassa risoluzione sì (il full la rimpiazza subito dopo).
fn coarseAcceptable(coarse: *const decoder_mod.Decoded, path: []const u8) bool {
    return coarse.* == .mesh or (coarse.* == .image and isPdfPath(path));
}

/// Rilascia (o parcheggia in cache se `allow_park`) le risorse del contenuto
/// uscente: player video, `decoded` (rispettando `decoded_pinned`), `stage_opt`
/// + mesh GPU, mip, layout testo e tab bar. Con `shared.mutex` acquisito.
/// Usato sia da `applyDecoded` sia da `commitStreamLocked` (Fase A3).
fn clearOutgoingContentLocked(state: *GuiAppState, new_path: []const u8, allow_park: bool) void {
    if (has_video and state.video.isActive()) state.video.deinit();

    // Libera le vecchie risorse decodificate. Se il render worker sta
    // rasterizzando fuori lock su questo valore (pin), parcheggialo in
    // `decoded_retired` — lo libererà il worker al de-pin.
    if (state.shared.decoded_pinned and state.shared.decoded_retired == null) {
        state.shared.decoded_retired = state.shared.decoded;
    } else if (!allow_park or !parkOutgoingLocked(state, new_path)) {
        state.shared.decoded.deinit(state.gpa);
    }
    state.shared.decoded = .{ .text = "" };
    state.shared.decoded_is_message = false;
    state.shared.decoded_is_coarse = false;

    if (state.shared.stage_opt) |*s| {
        if (native) {
            state.renderer_mutex.lockUncancelable(state.io);
            if (state.renderer_ready) state.renderer.releaseMesh();
            state.renderer_mutex.unlock(state.io);
        }
        s.buffer.deinit(state.gpa);
        state.shared.stage_opt = null;
    }
    state.shared.mips.release(state.gpa);
    freeTextLines(state);
    gui_state_mod.freeTextDoc(state);
    state.gpa.free(state.shared.tab_bar.rgba);
    state.shared.tab_bar = .{};
}

/// Punto unico di commit per l'installazione di uno stream YouTube (Fase A3):
/// verifica la generazione sotto `shared.mutex`, rilascia tutto il contenuto
/// uscente (`decoded`, `stage_opt`, mesh GPU, mip, `text_doc`) e installa
/// player, poster e `display_name`. Ritorna false se la generazione è stata
/// superata (in quel caso libera `local`, `first.rgba` e `title`).
/// Da chiamare con `shared.mutex` acquisito.
pub fn commitStreamLocked(
    state: *GuiAppState,
    local: videomod.VideoState,
    first: videomod.VideoFirst,
    vurl: []const u8,
    title: []u8,
    gen: u32,
) bool {
    if (navSuperseded(state, gen)) {
        var loc = local;
        if (has_video) loc.deinit();
        state.gpa.free(first.rgba);
        state.gpa.free(title);
        return false;
    }

    clearOutgoingContentLocked(state, "", false);
    state.video = local;
    gui_state_mod.setAvSrc(state, vurl, true);

    state.gpa.free(state.shared.static_rgba);
    state.shared.static_serial +%= 1;
    state.shared.static_rgba = first.rgba;
    state.shared.static_w = first.w;
    state.shared.static_h = first.h;

    state.gpa.free(state.shared.current_file_path);
    state.shared.current_file_path = &.{};
    state.gpa.free(state.shared.display_name);
    state.shared.display_name = title;
    state.shared.is_mesh = false;
    state.shared.is_text = false;
    state.shared.is_table = false;
    state.shared.table_sel_row = -1;
    state.shared.sel_active = false;
    state.shared.sel_selecting = false;
    state.shared.follow_off = 0;
    state.shared.voxel_mode = false;
    state.shared.voxel_dim = 0;
    state.shared.rotation = 0;
    state.shared.scroll_y = 0;
    state.shared.scroll_x = 0;
    resetScroll(&state.shared.sc);
    state.shared.load_seq +%= 1;
    state.shared.ui_idle_s = 0;
    state.shared.loading = false;
    state.shared.file_changed = true;
    return true;
}

/// Installa un contenuto già decodificato nello stato condiviso (swap sotto
/// lock). Prende possesso di `new_decoded` e di `pre_in` (staging GPU, RGBA,
/// player: già calcolati fuori lock dal prefetch/loader, vedi `Prepared`).
/// Condiviso dal thread di decodifica iniziale (spinner) e dal
/// percorso di navigazione con cache-hit. DEVE girare sul thread main:
/// `setMesh` tocca il renderer Vulkan (serializzato con il render worker).
/// `gen` (se non null) è la generazione di navigazione del chiamante:
/// viene RIVERIFICATA qui sotto `mutex` (latest-wins senza TOCTOU — vedi sotto).
pub fn applyDecoded(state: *GuiAppState, new_decoded: decoder_mod.Decoded, pre_in: Prepared, new_path: []const u8, gen: ?u32) !void {
    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    // Ciò che non viene consumato (abort, errori, campi non usati) si libera qui.
    var pre = pre_in;
    defer pre.deinit(state);

    // Latest-wins senza TOCTOU: il check `navSuperseded` fatto dal chiamante
    // PRIMA di questo lock può essere già stantio (un cache-hit di `navigate`
    // può aver installato un file più recente nel frattempo). Riverifica la
    // generazione DENTRO la sezione critica e abortisci l'install se superata,
    // liberando le risorse di cui avremmo preso possesso. L'ordine di lock
    // `mutex` → `ld_mutex` è sicuro: nessun percorso tiene `ld_mutex` mentre
    // acquisisce `mutex` (postLoad/navigate/loadWorker li prendono in sequenza).
    if (gen) |g| {
        if (navSuperseded(state, g)) {
            var nd = new_decoded;
            nd.deinit(state.gpa);
            return;
        }
    }

    // Ferma lo spinner in OGNI uscita da qui in poi, errori compresi (dupe
    // del percorso o staging falliti): altrimenti `loading` resterebbe true
    // per sempre e `navigate` ignorerebbe ogni freccia successiva.
    defer state.shared.loading = false;

    // Duplica SUBITO il percorso: se l'alloc fallisce non abbiamo ancora
    // toccato lo stato (niente `current_file_path` dangling da double-free
    // nel defer del main) e le risorse di cui prendiamo possesso — decoded
    // e stage prefetchato — vengono liberate qui invece di trapelare.
    const path_copy = state.gpa.dupe(u8, new_path) catch |e| {
        var nd = new_decoded;
        nd.deinit(state.gpa);
        return e;
    };

    // 1. Ferma stream YouTube e rilascia/parcheggia il contenuto uscente (Fase A3).
    yt_search.clearCurrentStream(state);

    // Refine progressivo: se il file è lo STESSO (fase full che rimpiazza la
    // coarse), preserva la camera così una rotazione fatta durante la coarse
    // non viene azzerata quando arriva il dettaglio pieno.
    const same_file = std.mem.eql(u8, new_path, state.shared.current_file_path);
    // Stesso documento a meno del frammento `#page=N`: la rotazione (tasto R)
    // sopravvive al cambio pagina di un PDF, ma non a un file diverso.
    const same_doc = std.mem.eql(u8, stripFragment(new_path), stripFragment(state.shared.current_file_path));
    if (!same_doc) state.shared.rotation = 0;

    clearOutgoingContentLocked(state, new_path, true);

    // 3. Aggiorna decoded
    state.shared.decoded = new_decoded;
    state.shared.decoded_is_message = pre.message;
    state.shared.decoded_is_coarse = pre.coarse;

    // 4. Aggiorna percorso file corrente
    state.gpa.free(state.shared.current_file_path);
    state.shared.current_file_path = path_copy;

    // 5. Aggiorna flag tipo
    state.shared.is_mesh = state.shared.decoded == .mesh;
    state.shared.is_text = (state.shared.decoded != .mesh and state.shared.decoded != .image);
    state.shared.is_table = state.shared.decoded == .csv or state.shared.decoded == .workbook;

    // Listato di un archivio (tabella + path base senza `#voce`): parte con la
    // prima riga selezionata, così ↑/↓/Invio navigano subito. Altrimenti niente
    // selezione riga (-1).
    state.shared.table_sel_row = if (state.shared.is_table and gui_state_mod.isArchiveListing(path_copy)) 0 else -1;

    // Il prefetch prepara lo staging solo per le mesh: se per qualsiasi motivo
    // arriva uno stage per un non-mesh, liberalo qui (solo il ramo mesh lo usa).
    if (!state.shared.is_mesh) {
        if (pre.stage) |*s| s.buffer.deinit(state.gpa);
        pre.stage = null;
    }

    // 6. Aggiorna i dati per GPU/CPU. I contenuti testuali non vengono
    // rasterizzati qui: lo fa il thread di rendering alla larghezza
    // corrente della finestra, per una resa 1:1 nitida.
    if (state.shared.is_mesh) {
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = &.{};
        state.shared.static_w = 0;
        state.shared.static_h = 0;
        const m = state.shared.decoded.mesh;
        // Se staging o upload falliscono il render loop NON deve campionare
        // una mesh stantia/unmappata (quella vecchia è già stata rilasciata):
        // torna a "nessuna mesh" prima di propagare l'errore.
        errdefer state.shared.is_mesh = false;
        // Se il prefetch ha già preparato il buffer, riusalo (niente ricalcolo
        // di normali/tangenti qui, sul thread main): swap istantaneo.
        // stageToGpu is Linux/memfd-only → a mesh cleanly fails to load on a CPU-only
        // build; the GPU upload below is also comptime-excluded when !native.
        state.shared.stage_opt = if (pre.stage) |s| blk: {
            pre.stage = null;
            break :blk s;
        } else (loader_mod.stageToGpu(state.gpa, &state.shared.decoded) orelse return error.StageFailed);
        const stage = &state.shared.stage_opt.?;
        if (native) {
            state.renderer_mutex.lockUncancelable(state.io);
            defer state.renderer_mutex.unlock(state.io);
            if (!gui_state_mod.ensureRendererLocked(state)) return error.RendererInit;
            try state.renderer.setMesh(stage.buffer.ptr, stage.vertex_bytes, @intCast(stage.index_bytes / @sizeOf(u32)));
            try state.renderer.setMeshMaterials(&m);
            // Geometria e texture sono ora su GPU (vertex buffer + pool VT) e
            // su disco: libera i duplicati CPU (centinaia di MB su modelli
            // grossi). Il voxel li rigenera on-demand da `voxelizeFromStage`.
            freeMeshCpuData(state);
        }
        state.shared.mesh_center = m.center;
        state.shared.mesh_max_size = @max(m.bbox_max[0] - m.bbox_min[0], @max(m.bbox_max[1] - m.bbox_min[1], m.bbox_max[2] - m.bbox_min[2]));
        state.shared.mesh_material = .{ .base_color = m.base_color, .metallic = m.metallic, .roughness = m.roughness };
        // Nuova mesh: invalida la griglia voxel (verrà rigenerata al tasto V).
        state.shared.voxel_mode = false;
        state.shared.voxel_dim = 0;
    } else if (state.shared.decoded == .image) {
        const img = state.shared.decoded.image;
        state.shared.mips.release(state.gpa);
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = &.{};
        // Dimensioni azzerate finché l'alloc non riesce: mai dims ≠ 0 con
        // pixel vuoti (il compose andrebbe out-of-bounds).
        state.shared.static_w = 0;
        state.shared.static_h = 0;
        // RGBA già pronta dal thread di decode/prefetch (fuori lock): swap.
        state.shared.static_serial +%= 1;
        const from_pre = pre.rgba != null;
        state.shared.static_rgba = if (pre.rgba) |r| blk: {
            pre.rgba = null;
            break :blk r;
        } else try rgbToRgba(state.gpa, img.pixels, @intCast(img.width), @intCast(img.height));
        state.shared.static_w = @intCast(img.width);
        state.shared.static_h = @intCast(img.height);
        // Il buffer RGB sorgente non serve più: tutti i consumatori della GUI
        // (compose, mip, stampa) lavorano su `static_rgba` — libera subito i ~48 MB
        // di una foto 4K (come `freeMeshCpuData` fa per la geometria).
        if (state.shared.decoded.image.pixels.len > 0) {
            state.gpa.free(state.shared.decoded.image.pixels);
            state.shared.decoded.image.pixels = &.{};
        }
        // Riapplica la rotazione corrente (nuova pagina PDF, refine progressivo).
        if (state.shared.rotation != 0) {
            const rot = try compose.rotateRgba(state.gpa, state.shared.static_rgba, state.shared.static_w, state.shared.static_h, state.shared.rotation);
            state.gpa.free(state.shared.static_rgba);
            state.shared.static_serial +%= 1;
            state.shared.static_rgba = rot;
            if (state.shared.rotation != 2) std.mem.swap(u32, &state.shared.static_w, &state.shared.static_h);
        } else if (from_pre and pre.mips.n > 0 and pre.mips.src_ptr == state.shared.static_rgba.ptr) {
            // Adotta la catena mip già calcolata fuori lock e allinea il seriale.
            state.shared.mips = pre.mips;
            state.shared.mips.src_serial = state.shared.static_serial;
            pre.mips = .{};
        }
    } else {
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = &.{};
        state.shared.static_w = 0;
        state.shared.static_h = 0;
    }

    // Navigazione VERSO un video: stessa logica di rilevamento del main
    // (l'estensione ha priorità: l'union `Decoded` non ha variante video, il
    // decoder media produce solo il poster `.image`). Avvia il player nativo
    // come fa il main all'apertura; il primo frame sostituisce il poster in
    // `static_rgba`. Sicuro dai worker thread: `setupVideo` tocca solo libav
    // e lo stato video/buffer condivisi, tutti protetti dal `mutex` già
    // acquisito qui (nessuna risorsa legata al thread finestra).
    // MIDI: synth TinySoundFont nello stesso player solo-audio degli mp3
    // (oscilloscopio e controlli); senza SoundFont resta la card del plugin.
    if (has_video and (layout.winKindFromExt(new_path) == .video or layout.isMidiPath(new_path))) {
        if (installVideo(state, new_path, &pre)) {
            // Instrada tastiera/compose sul percorso video (il decode può
            // aver prodotto un poster `.image` o un errore testuale).
            state.shared.is_text = false;
            state.shared.is_table = false;
        }
    }

    if (!same_file) {
        state.shared.zoom = 1.0;
        state.shared.yaw = 0.0;
        state.shared.pitch = 0.0;
        state.shared.pan_x = 0.0;
        state.shared.pan_y = 0.0;
        // Pagina PDF: si parte dall'alto (o dal fondo, se ci si arriva salendo).
        // Il pan "infinito" è riportato al bordo dal clamp del worker; quando la
        // pagina sta tutta nella finestra diventa 0, centrata come prima.
        if (isPdfPath(new_path)) state.shared.pan_y = if (state.shared.pdf_land_bottom) -1e9 else 1e9;
    }
    state.shared.pdf_land_bottom = false;
    state.shared.scroll_y = 0.0;
    state.shared.scroll_x = 0.0;
    resetScroll(&state.shared.sc);
    freeTextLines(state);
    // Nuovo contenuto: il layout ritenuto del documento precedente non vale più
    // (per i testi verrà ricostruito da `rasterizeText` al prossimo load_seq).
    gui_state_mod.freeTextDoc(state);
    // Follow (-f): riparti dall'inizio del nuovo file (0 = reinizializza al poll).
    state.shared.follow_off = 0;
    state.shared.sel_active = false;
    state.shared.sel_selecting = false;
    state.shared.load_seq +%= 1;
    state.shared.ui_idle_s = 0; // nuovo contenuto: mostra l'etichetta nome file
    state.shared.file_changed = true;
}

/// Apre il player video nativo su `path` e installa il primo frame (poster)
/// in `static_rgba`. Stessa sequenza di setup del main (VideoState + audio
/// dentro `setupVideo`). Da chiamare con `mutex` già acquisito — o prima
/// dello spawn dei thread, come fa `main` — perché tocca il Player e i
/// buffer condivisi col render worker. Ritorna false se il video non è
/// apribile (si resta sul contenuto corrente, es. il poster).
/// Un MIDI non si è aperto nel player: il motivo più comune è il SoundFont.
fn midiHint(e: anyerror) void {
    std.debug.print(
        "MIDI non riproducibile ({s}): SoundFont mancante? Imposta ZUER_SOUNDFONT " ++
            "o installa un GM .sf2 (es. soundfont-fluid) in /usr/share/soundfonts/\n",
        .{@errorName(e)},
    );
}

/// Percorso senza il frammento `#…` (pagina PDF, voce d'archivio).
fn stripFragment(path: []const u8) []const u8 {
    return decoder_mod.stripFragment(path);
}

/// Una sorgente che i player possono aprire senza restare appesi: un URL, o un
/// file regolare. Una FIFO col nome di un video bloccava l'apertura di mpv (e
/// con lei la chiusura dell'app); il decoder dei file la rifiuta già da sé.
fn openableMedia(io: std.Io, path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "://") != null) return true;
    const st = std.Io.Dir.cwd().statFile(io, stripFragment(path), .{}) catch return true; // l'errore lo dirà il player
    return st.kind == .file;
}

pub fn startVideo(state: *GuiAppState, path: []const u8) bool {
    if (!openableMedia(state.io, path)) {
        std.debug.print("Media non apribile: non è un file regolare ({s})\n", .{path});
        return false;
    }
    if (layout.isMidiPath(path)) {
        const mf = videomod.setupMidi(&state.video, path, state.gpa) catch |e| {
            midiHint(e);
            return false;
        };
        gui_state_mod.setAvSrc(state, path, false);
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = mf.rgba;
        state.shared.static_w = mf.w;
        state.shared.static_h = mf.h;
        return true;
    }
    const first = videomod.setupVideo(&state.video, path, state.gpa) catch |e| {
        // Nessuno stream video (mp3, wav, flac…): apri come audio-only →
        // oscilloscopio stile Winamp, riusando la stessa finestra/controlli.
        const af = videomod.setupAudio(&state.video, path, state.gpa) catch |e2| {
            std.debug.print("Media non apribile (video: {s}, audio: {s})\n", .{ @errorName(e), @errorName(e2) });
            return false;
        };
        gui_state_mod.setAvSrc(state, path, false);
        state.gpa.free(state.shared.static_rgba);
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = af.rgba;
        state.shared.static_w = af.w;
        state.shared.static_h = af.h;
        return true;
    };
    gui_state_mod.setAvSrc(state, path, true);
    state.gpa.free(state.shared.static_rgba);
    state.shared.static_serial +%= 1;
    state.shared.static_rgba = first.rgba;
    state.shared.static_w = first.w;
    state.shared.static_h = first.h;
    return true;
}

/// Toggle 'v' durante la riproduzione: spegne il video (resta l'audio → il
/// worker passa all'oscilloscopio, come per gli mp3) o lo riaccende riaprendo
/// il container della sorgente corrente su un thread (rete/disco lenti) e
/// riagganciandosi alla posizione dell'audio.
pub fn toggleVideoTrack(state: *GuiAppState) void {
    if (comptime !has_video) return;
    state.shared.mutex.lockUncancelable(state.io);
    const vs = &state.video;
    if (!vs.isActive() or !state.shared.av_has_video) {
        state.shared.mutex.unlock(state.io);
        return;
    }
    if (!vs.audio_only) {
        // Video → solo audio (vedi `detachVideo`). Con l'audio nel motore va
        // riaperto in un `AudioPlayer`: apertura (rete inclusa) su un thread, fuori
        // dal mutex — sotto, uno stream lento fermava la GUI per tutta l'apertura.
        const dec = vs.decoder.?;
        if (!dec.audio_inside) {
            if (videomod.installDetached(vs, null)) state.shared.file_changed = true;
            state.shared.mutex.unlock(state.io);
            return;
        }
        const asrc = state.gpa.dupe(u8, dec.audio_url_owned orelse dec.path_owned) catch {
            state.shared.mutex.unlock(state.io);
            return;
        };
        const vsrc: ?[]u8 = if (state.shared.av_src_video) |v| (state.gpa.dupe(u8, v) catch null) else null;
        state.shared.mutex.unlock(state.io);
        const t = std.Thread.spawn(.{}, audioDetachWorker, .{ state, asrc, vsrc }) catch {
            state.gpa.free(asrc);
            if (vsrc) |v| state.gpa.free(v);
            return;
        };
        t.detach();
        return;
    }
    const src_ref = state.shared.av_src_video orelse {
        state.shared.mutex.unlock(state.io);
        return;
    };
    const src = state.gpa.dupe(u8, src_ref) catch {
        state.shared.mutex.unlock(state.io);
        return;
    };
    const pos = if (vs.audio) |a| a.clockSeconds() else vs.pos_s;
    const audio_src: ?[]u8 = if (vs.detached_audio_src) |a| (state.gpa.dupe(u8, a) catch null) else null;
    state.shared.mutex.unlock(state.io);
    const t = std.Thread.spawn(.{}, videoReopenWorker, .{ state, src, audio_src, pos }) catch {
        state.gpa.free(src);
        if (audio_src) |a| state.gpa.free(a);
        return;
    };
    t.detach();
}

/// La sorgente del video in riproduzione è finita o caduta a regime (vedi
/// `VideoDecoder.stream_failed`). Uno stream YouTube si riapre dov'era, con
/// indirizzi nuovi; un file si ricarica dal loader: se non è più leggibile ne
/// esce il messaggio d'errore, se lo è riparte. Una seconda caduta a breve
/// distanza non si ritenta (una sorgente che cade sempre non deve diventare un
/// ciclo di riaperture). `at_s` = posizione della caduta. Con `mutex` preso.
pub fn streamFailedLocked(state: *GuiAppState, at_s: f64) void {
    if (comptime !has_video) return;
    if (yt_search.streamFailed(state, at_s)) return;
    const path = state.shared.current_file_path;
    if (path.len == 0) return;
    const now = zicro.widget.nowMs();
    const again = state.shared.stream_fail_ms != 0 and now - state.shared.stream_fail_ms < yt_search.fail_retry_ms;
    state.shared.stream_fail_ms = now;
    if (again) {
        std.log.warn("zuer video: la sorgente è caduta di nuovo: non la riapro", .{});
        return;
    }
    const dup = state.gpa.dupe(u8, path) catch return;
    // `enqueueLoad` prende `shared.mutex`, che qui è già nostro: da un thread.
    const t = std.Thread.spawn(.{}, reloadWorker, .{ state, dup }) catch {
        state.gpa.free(dup);
        return;
    };
    t.detach();
}

fn reloadWorker(state: *GuiAppState, path: []u8) void {
    defer state.gpa.free(path);
    // Se intanto si è navigato altrove non c'è nulla da ricaricare.
    state.shared.mutex.lockUncancelable(state.io);
    const still = std.mem.eql(u8, state.shared.current_file_path, path);
    state.shared.mutex.unlock(state.io);
    if (still) enqueueLoad(state, path);
}

/// Il motore video ha perso il contesto GPU (reset del driver, sospensione su
/// alcune schede): ripartenza controllata del solo motore, alla stessa posizione e
/// con lo stesso stato di play/pausa, dallo stesso percorso della riaccensione col
/// tasto `v` (apertura fuori dal lock, install sotto). Il motore perso non torna
/// nel pool. Chiamata con `mutex` preso.
pub fn restartLostEngineLocked(state: *GuiAppState) void {
    if (comptime !has_video) return;
    const vs = &state.video;
    const dec = vs.decoder orelse return;
    const src_ref = state.shared.av_src_video orelse return;
    const src = state.gpa.dupe(u8, src_ref) catch return;
    const audio_src: ?[]u8 = if (dec.audio_inside) (state.gpa.dupe(u8, dec.audio_url_owned orelse dec.path_owned) catch null) else null;
    const pos = dec.clockSeconds();
    std.log.warn("zuer video: riparto il motore video da {d:.2} s", .{pos});
    vs.decoder = null;
    dec.stopAndDestroy();
    // Lo stato in cui `videoReopenWorker` installa (come a video spento).
    vs.audio_only = true;
    const t = std.Thread.spawn(.{}, videoReopenWorker, .{ state, src, audio_src, pos }) catch {
        state.gpa.free(src);
        if (audio_src) |a| state.gpa.free(a);
        return;
    };
    t.detach();
}

/// Thread dello spegnimento del video (toggle 'v') con l'audio nel motore: apre
/// l'audio in un `AudioPlayer` fuori dal lock, poi lo installa sotto `mutex` se
/// nel frattempo il video è ancora acceso sulla stessa sorgente (altrimenti lo
/// chiude). Il player si allinea alla posizione del motore al momento dell'install.
fn audioDetachWorker(state: *GuiAppState, asrc: []u8, vsrc: ?[]u8) void {
    defer state.gpa.free(asrc);
    defer if (vsrc) |v| state.gpa.free(v);
    if (comptime !has_video) return;
    const opened = videomod.openDetachedAudio(asrc, state.gpa) orelse return;
    state.shared.mutex.lockUncancelable(state.io);
    const vs = &state.video;
    const same_src = if (state.shared.av_src_video) |cur| (if (vsrc) |v| std.mem.eql(u8, cur, v) else false) else vsrc == null;
    const still = vs.decoder != null and !vs.audio_only and same_src and vs.decoder.?.audio_inside;
    if (still and videomod.installDetached(vs, opened)) state.shared.file_changed = true;
    state.shared.mutex.unlock(state.io);
    // Superato (navigato altrove, riacceso, già spento): si chiude fuori dal lock.
    if (!still) opened.deinit();
}

/// Thread di riaccensione del video (toggle 'v'): apre il container fuori dal
/// lock, poi installa player e poster sotto `mutex` se lo stato è ancora
/// audio-only. `seek_to` riallinea video e audio alla posizione corrente.
fn videoReopenWorker(state: *GuiAppState, src: []u8, audio_src: ?[]u8, pos: f64) void {
    defer state.gpa.free(src);
    defer if (audio_src) |a| state.gpa.free(a);
    if (comptime !has_video) return;
    const vo = videomod.openVideoOnly(src, audio_src, @max(pos, 0), state.gpa) catch |e| {
        std.debug.print("[video] riaccensione video fallita: {s}\n", .{@errorName(e)});
        return;
    };

    state.shared.mutex.lockUncancelable(state.io);
    defer state.shared.mutex.unlock(state.io);
    const vs = &state.video;
    // Nel frattempo l'utente può aver navigato altrove (anche verso un ALTRO
    // audio-only) o ri-toggleato: installa solo se siamo ancora in audio-only
    // senza container video e la sorgente corrente è la stessa di partenza.
    const same_src = if (state.shared.av_src_video) |cur| std.mem.eql(u8, cur, src) else false;
    if (!vs.audio_only or vs.decoder != null or !same_src) {
        vo.dec.stopAndDestroy();
        state.gpa.free(vo.rgba);
        return;
    }
    vs.decoder = vo.dec;
    vs.audio_only = false;
    vs.scope_head = 0;
    // Riaggancio alla posizione VERA: il clock audio ha continuato ad avanzare
    // durante l'apertura del container; `pos` è solo il fallback senza audio.
    const now_s = if (vs.audio) |a| a.clockSeconds() else @max(pos, 0);
    if (vo.dec.audio_inside) {
        // L'audio è tornato nel motore (stessa sessione, stesso clock): l'audio
        // del toggle si chiude. Il motore è partito da `pos` (posizione del tasto)
        // e l'audio intanto è andato avanti per tutta l'apertura (~0,1 s col
        // motore riusato): oltre 30 ms si riallinea, altrimenti mpv ripeteva quel
        // tratto (misurato 67–147 ms di contenuto ripetuto con la vecchia
        // tolleranza di 250 ms). Il seek costa un buco breve, non una ripetizione.
        // Il motore è aperto in pausa (`openVideoOnly`): riparte solo qui, dopo
        // che l'audio del toggle è chiuso e col seek già chiesto — prima i due
        // suonavano insieme per 6–17 ms (misurato, ampiezza doppia).
        if (vs.audio) |a| a.stopAndDestroy();
        vs.audio = null;
        if (vs.detached_audio_src) |a| std.heap.smp_allocator.free(a);
        vs.detached_audio_src = null;
        if (@abs(now_s - pos) > 0.03) vo.dec.seekAndFlush(now_s);
        vs.pos_s = now_s;
    } else {
        // Ripiego FFmpeg: il video è muto, l'audio del toggle resta il clock.
        if (vs.audio) |a| a.loop.store(false, .monotonic);
        vs.seek_to = now_s;
    }
    vo.dec.setPlaying(vs.playing);
    state.gpa.free(state.shared.static_rgba);
    state.shared.static_serial +%= 1;
    state.shared.static_rgba = vo.rgba;
    state.shared.static_w = vo.w;
    state.shared.static_h = vo.h;
    state.shared.file_changed = true;
}

pub fn initFileList(state: *GuiAppState) !void {
    const dir_path = std.fs.path.dirname(state.shared.current_file_path) orelse ".";
    var dir = try std.Io.Dir.cwd().openDir(state.io, dir_path, .{ .iterate = true });
    defer dir.close(state.io);

    var iterator = dir.iterate();
    while (try iterator.next(state.io)) |entry| {
        // Stesso filtro di `resolveInitialFile`: salta i file nascosti, così
        // le frecce non navigano su dotfile che l'apertura iniziale salta.
        if (entry.name.len > 0 and entry.name[0] != '.' and entryKind(state.io, dir, entry) == .file) {
            try state.file_list.append(state.gpa, try state.gpa.dupe(u8, entry.name));
        }
    }

    std.mem.sort([]const u8, state.file_list.items, {}, struct {
        fn compare(context: void, a: []const u8, b: []const u8) bool {
            _ = context;
            return std.mem.order(u8, a, b) == .lt;
        }
    }.compare);

    state.current_file_index = indexOfFile(state.io, dir_path, state.file_list.items, std.fs.path.basename(state.shared.current_file_path));
    // Prima dello spawn dei thread: nessun lock da prendere.
    state.gpa.free(state.list_dir);
    state.list_dir = try state.gpa.dupe(u8, std.fs.path.dirname(state.shared.current_file_path) orelse "");
}

pub const indexOfFile = @import("dir_match.zig").indexOfFile;
pub const entryKind = @import("dir_match.zig").entryKind;

pub fn navigate(state: *GuiAppState, direction: i2) void {
    // Direttiva UX: mentre un modello sta caricando (spinner, non ancora
    // visibile) ignora le nuove frecce, così non si accumulano navigazioni e
    // non si "impalla". Esc resta prioritario (gestito prima nel key handler:
    // chiude). Appena il modello è visibile `loading` torna false (lo azzera
    // applyDecoded, anche sulla fase coarse ~0.5s) → frecce reattive all'istante.
    if (state.shared.loading) return;
    if (state.file_list.items.len <= 1) return;
    const current_idx = state.current_file_index orelse return;

    var next_idx: usize = 0;
    if (direction > 0) {
        next_idx = (current_idx + 1) % state.file_list.items.len;
    } else {
        if (current_idx == 0) {
            next_idx = state.file_list.items.len - 1;
        } else {
            next_idx = current_idx - 1;
        }
    }
    navigateTo(state, next_idx);
}

/// Home/Fine: primo o ultimo file della cartella.
pub fn navigateEdge(state: *GuiAppState, last: bool) void {
    if (state.shared.loading) return;
    const n = state.file_list.items.len;
    if (n <= 1) return;
    const target: usize = if (last) n - 1 else 0;
    if (state.current_file_index == target) return;
    navigateTo(state, target);
}

/// Apre il file `next_idx` della lista della cartella (dalla cache dei vicini se
/// c'è, altrimenti in asincrono sul loader). Thread finestra.
fn navigateTo(state: *GuiAppState, next_idx: usize) void {
    // `current_file_path` è liberato/riassegnato da `applyDecoded` (anche sui
    // thread loader) sotto `mutex`: leggilo — e usa la slice di dirname —
    // solo sotto lock, costruendo qui il nuovo percorso.
    // La cartella è quella della LISTA (`list_dir`), non quella del percorso
    // corrente: con uno stream aperto il percorso corrente è vuoto, e prima
    // (quando conteneva il titolo) le frecce cercavano il file per solo nome
    // nella cartella corrente del processo.
    state.shared.mutex.lockUncancelable(state.io);
    const new_path = listedPath(state, next_idx) catch {
        state.shared.mutex.unlock(state.io);
        return;
    };
    // L'indice è letto da `schedulePrefetchAround` (thread loader) sotto
    // `shared.mutex`: scriverlo qui, nella stessa sezione critica, evita il
    // prefetch dei vicini sbagliati durante uno spam di frecce.
    state.current_file_index = next_idx;
    state.shared.mutex.unlock(state.io);
    defer state.gpa.free(new_path);

    // Cache-hit: il vicino è già decodificato (e staged) → swap istantaneo e
    // sincrono (nessuno spinner: è già pronto). Mai per i file con un player.
    if (needsPlayer(new_path)) {
        cacheDrop(state, new_path);
        postLoad(state, new_path);
    } else if (cacheTake(state, new_path)) |pf| {
        installFromCache(state, pf, new_path);
    } else {
        // Cache-miss (scroll più veloce del prefetch, o file troppo grande per
        // il prefetch): carica in ASINCRONO col loader thread, così il worker
        // può mostrare lo spinner e il thread finestra resta reattivo. resize +
        // prefetch li fa `loadWorker` dopo l'apply.
        postLoad(state, new_path);
    }
}

/// Parcheggia nella cache di prefetch il contenuto che sta per essere sostituito
/// (chiave: percorso corrente), invece di distruggerlo: tornando indietro con
/// la freccia è un cache-hit, e il prefetch non deve ridecodificarlo (prima ogni
/// passo avanti ridecodificava da zero il file appena lasciato). Sotto
/// `shared.mutex`; `pf.mutex` viene preso annidato — l'ordine inverso non
/// esiste mai (il prefetch worker non tocca `shared.mutex`). Ritorna true se
/// ha preso possesso di `decoded` (e dell'RGBA statica per le immagini).
fn parkOutgoingLocked(state: *GuiAppState, new_path: []const u8) bool {
    const old_path = state.shared.current_file_path;
    if (old_path.len == 0 or std.mem.eql(u8, old_path, new_path)) return false;
    // Un errore non è il contenuto del file: in cache sopravviverebbe al file creato
    // o reso leggibile dopo, e riaprendolo si rivedrebbe l'errore.
    if (state.shared.decoded_is_message) return false;
    // Nemmeno l'anteprima a bassa risoluzione lo è: se si lascia il file prima che
    // arrivi il decode pieno (poi scartato perché superato), in cache resterebbe una
    // pagina PDF sfocata e senza conteggio delle pagine, che il prefetch non rifà.
    if (state.shared.decoded_is_coarse) return false;
    const d = &state.shared.decoded;
    switch (d.*) {
        .image, .text, .markdown, .csv, .workbook => {},
        else => return false, // mesh: dati CPU già liberati dopo l'upload; err: inutile
    }
    if (layout.winKindFromExt(old_path) == .video or layout.isMidiPath(old_path)) return false; // il player è già fermato
    if (d.* == .text and d.text.len == 0) return false;
    // Se `decoded.image.pixels` è già stato liberato dopo l'espansione in
    // `static_rgba`, il peso effettivo è quello dell'RGBA (+ eventuale mip).
    const img_ready = d.* == .image and state.shared.rotation == 0 and state.shared.static_w != 0 and state.shared.static_rgba.len != 0;
    if (d.* == .image and d.image.pixels.len == 0 and !img_ready) return false;
    const bytes = if (d.* == .image and img_ready) state.shared.static_rgba.len else decodedBytes(d);
    if (bytes > prefetchMaxBytes()) return false;

    var pf = Prefetched{ .decoded = d.*, .bytes = bytes };
    // L'RGBA statica (e i suoi mip) è esattamente l'espansione dell'immagine solo se non ruotata.
    if (img_ready) {
        pf.rgba = state.shared.static_rgba;
        pf.mips = state.shared.mips;
        state.shared.mips = .{};
        state.shared.static_serial +%= 1;
        state.shared.static_rgba = &.{};
        state.shared.static_w = 0;
        state.shared.static_h = 0;
    }

    state.pf.mutex.lockUncancelable(state.io);
    defer state.pf.mutex.unlock(state.io);
    if (state.pf.cache.count() >= 4 or state.pf.cache.contains(old_path)) {
        // Cache piena o già presente: restituisci RGBA e mip e lascia distruggere.
        if (pf.rgba) |r| {
            state.shared.static_serial +%= 1;
            state.shared.static_rgba = r;
            state.shared.static_w = @intCast(d.image.width);
            state.shared.static_h = @intCast(d.image.height);
            state.shared.mips = pf.mips;
            state.shared.mips.src_serial = state.shared.static_serial;
        }
        return false;
    }
    const key = state.gpa.dupe(u8, old_path) catch {
        if (pf.rgba) |r| {
            state.shared.static_serial +%= 1;
            state.shared.static_rgba = r;
            state.shared.static_w = @intCast(d.image.width);
            state.shared.static_h = @intCast(d.image.height);
            state.shared.mips = pf.mips;
            state.shared.mips.src_serial = state.shared.static_serial;
        }
        return false;
    };
    state.pf.cache.put(state.gpa, key, pf) catch {
        state.gpa.free(key);
        if (pf.rgba) |r| {
            state.shared.static_serial +%= 1;
            state.shared.static_rgba = r;
            state.shared.static_w = @intCast(d.image.width);
            state.shared.static_h = @intCast(d.image.height);
            state.shared.mips = pf.mips;
            state.shared.mips.src_serial = state.shared.static_serial;
        }
        return false;
    };
    // Il valore ora appartiene alla cache: il chiamante NON deve fare deinit.
    d.* = .{ .text = "" };
    return true;
}

/// Installa un contenuto preso dalla cache di prefetch (cache-hit): swap
/// sincrono sul thread finestra, niente spinner, poi resize + nuovi vicini.
fn installFromCache(state: *GuiAppState, pf: Prefetched, path: []const u8) void {
    // Latest-wins anche qui: invalida ogni load async in volo, altrimenti
    // un decode full del file PRECEDENTE potrebbe atterrare dopo e
    // sovrascrivere quello appena mostrato dalla cache.
    state.nav.mutex.lockUncancelable(state.io);
    if (state.nav.req) |old| {
        state.gpa.free(old);
        state.nav.req = null;
    }
    state.nav.gen +%= 1;
    state.nav.mutex.unlock(state.io);
    // gen = null: questo swap È la navigazione più recente per costruzione
    // (la generazione è appena stata invalidata qui sopra, e la navigazione
    // gira solo sul thread finestra) → installa sempre. Player A/V e MIDI
    // non sono mai preparati dal prefetch: `applyDecoded` li apre qui.
    applyDecoded(state, pf.decoded, .{ .stage = pf.stage, .rgba = pf.rgba, .mips = pf.mips }, path, null) catch |err| {
        std.debug.print("Impossibile applicare il file (cache): {s}\n", .{@errorName(err)});
        showApplyFailure(state, err, path, null);
    };
    // Contenuto nuovo installato: ridimensiona la finestra sulla forma del
    // contenuto (stessa euristica del sizing iniziale) con un'animazione.
    resizeToContent(state);
    // Precarica i nuovi vicini per rendere istantanea la prossima freccia.
    schedulePrefetchAround(state);
}

/// Ridimensiona (con animazione) la finestra sulla forma del contenuto
/// appena caricato, usando la stessa euristica del sizing iniziale
/// (`initialWindowSize`): immagini adattate all'aspetto reale con tetto,
/// tabelle sulla larghezza naturale delle colonne, documenti/mesh con
/// proporzioni fisse sensate. No-op finché la finestra non esiste.
pub fn resizeToContent(state: *GuiAppState) void {
    const win = state.win orelse return;
    // Snapshot sotto lock (il render worker legge `decoded`/`static_*`
    // concorrentemente). Lo zoom pilota il worker, che lo legge sotto lock: va
    // scritto PRIMA di rilasciare il mutex.
    state.shared.mutex.lockUncancelable(state.io);
    const fit = fitFor(state, &state.shared.decoded, state.shared.static_w, state.shared.static_h);
    state.shared.zoom = fit.zoom;
    const aspect = gui_state_mod.imageAspectLocked(&state.shared);
    state.shared.mutex.unlock(state.io);
    // Proporzioni del contenuto NUOVO prima del resize: la finestra applica il blocco
    // anche alle taglie chieste, e con quelle dell'immagine di prima la schiaccerebbe.
    // (Il worker poi le ritrova uguali: nessuno snap in più.) Il video le imposta
    // dal worker, dalla sorgente.
    // Anche "libere" (0): passando a un testo il blocco dell'immagine non deve restare.
    win.setContentAspect(@intCast(aspect >> 32), @intCast(aspect & 0xffff_ffff));
    // `resizeToContent` gira anche sul loadWorker (navigazione a cache-miss):
    // il resize va differito al thread finestra, le surface Wayland non sono
    // thread-safe (altrimenti `xdg_surface: attached a buffer before configure`).
    win.requestResize(fit.w, fit.h);
}

const Fit = struct { w: u32, h: u32, zoom: f32 };

/// Taglia della finestra e zoom iniziale per un contenuto decodificato, con
/// l'euristica di `initialWindowSize`: immagini sull'aspetto reale con tetto,
/// tabelle sulla larghezza naturale delle colonne, documenti/mesh con
/// proporzioni fisse. `img_w`×`img_h`: l'immagine mostrata (per le immagini).
fn fitFor(state: *GuiAppState, d: *const decoder_mod.Decoded, img_w: u32, img_h: u32) Fit {
    const kind = layout.winKindFromDecoded(d);
    var nat_w: u32 = 0;
    var nat_h: u32 = 0;
    switch (kind) {
        .image => {
            nat_w = img_w;
            nat_h = img_h;
        },
        .table => {
            const opts0 = text_render.RenderOpts{ .width = 1280, .pointsize = 15 };
            const csv0: ?decoder_mod.CsvData = switch (d.*) {
                .csv => |c| c,
                .workbook => |w| w.activeCsv(),
                else => null,
            };
            if (csv0) |c| {
                if (text_render.tableNaturalSize(state.gpa, c, opts0)) |ns| {
                    nat_w = @intCast(ns.w);
                    nat_h = @intCast(ns.h);
                } else |_| {}
            }
        },
        // Documenti/mesh/generic: proporzioni fisse (nat_w/h = 0 → default).
        else => {},
    }
    // Contenuto piccolo → ingrandiscilo un po' e dimensiona la finestra sul
    // contenuto già zoomato (aderente, niente vuoto). Immagini: il compose scala
    // rispetto al FIT della finestra, che è già sul contenuto ingrandito →
    // `zoom = az` raddoppierebbe l'ingrandimento (≈ az², immagine croppata).
    const az = layout.autoZoomForContent(kind, nat_w, nat_h);
    const size = layout.initialWindowSize(kind, layout.scaleDim(nat_w, az), layout.scaleDim(nat_h, az));
    return .{ .w = size.w, .h = size.h, .zoom = if (kind == .image) 1.0 else az };
}

/// Avvio: il decode iniziale parte prima che la finestra esista. Al primo
/// contenuto pronto ne pubblica la forma (main crea la finestra già della taglia
/// giusta, niente salto) e poi aspetta la finestra prima di installare: il player
/// video, il presenter e i resize hanno bisogno di lei. No-op dopo l'avvio.
fn awaitWindow(state: *GuiAppState, d: *const decoder_mod.Decoded) void {
    const st = &state.startup;
    if (st.win_ready.load(.acquire) != 0) return;
    if (st.size.load(.acquire) == 0) {
        const img: [2]u32 = switch (d.*) {
            .image => |im| .{ @intCast(im.width), @intCast(im.height) },
            else => .{ 0, 0 },
        };
        const fit = fitFor(state, d, img[0], img[1]);
        st.zoom_bits.store(@bitCast(fit.zoom), .release);
        st.size.store((@as(u64, fit.w) << 32) | fit.h, .release);
    }
    while (st.win_ready.load(.acquire) == 0) state.io.futexWait(u32, &st.win_ready.raw, 0) catch {};
}

/// Main, appena creata la finestra: sblocca `awaitWindow`.
pub fn windowReady(state: *GuiAppState) void {
    state.startup.win_ready.store(1, .release);
    state.io.futexWake(u32, &state.startup.win_ready.raw, std.math.maxInt(u32));
}

/// Risolve l'argomento iniziale in un percorso di file. Se `arg` è una CARTELLA,
/// restituisce il primo file al suo interno (ordine alfabetico) — così invocando
/// zuer su una cartella si apre una preview navigabile con le frecce (initFileList
/// popola la lista con gli altri file). Se `arg` è già un file, lo duplica. Il
/// chiamante possiede e libera la stringa restituita.
pub fn resolveInitialFile(io: std.Io, gpa: std.mem.Allocator, arg_in: []const u8) !?[]u8 {
    // Non trovato: forse ha gli accenti in un'altra forma Unicode di come è sul disco
    // (vedi unicode_path.zig). Un percorso che esiste non passa di qui.
    var found: ?[]u8 = null;
    defer if (found) |f| gpa.free(f);
    if (std.Io.Dir.cwd().statFile(io, arg_in, .{})) |_| {} else |e| if (e == error.FileNotFound) {
        found = unicode_path.findEquivalent(io, gpa, arg_in) catch |fe| switch (fe) {
            error.AmbiguousName => blk: {
                std.debug.print("'{s}': più file con questo nome, con gli accenti in forme Unicode diverse\n", .{arg_in});
                break :blk null;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    const arg = found orelse arg_in;
    // openDir riesce solo sulle cartelle; su un file dà errore → è già un file.
    var dir = std.Io.Dir.cwd().openDir(io, arg, .{ .iterate = true }) catch
        return try gpa.dupe(u8, arg);
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len > 0 and entry.name[0] != '.' and entryKind(io, dir, entry) == .file)
            try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    if (names.items.len == 0) return null; // cartella senza file visibili

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return try std.fs.path.join(gpa, &.{ arg, names.items[0] });
}

/// Thread loader: attende richieste (`postLoad`) e decodifica il file più recente
/// (latest-wins) fuori dal thread di input, installandolo con `applyDecoded`
/// (che spegne lo spinner). Sugli errori mostra il messaggio come testo.
/// Decodifica il file iniziale su un thread di background e lo installa nello
/// stato quando è pronto (azzerando lo spinner via `applyDecoded`). Sugli errori
/// mostra il messaggio come testo nella finestra invece di terminare il processo.
///
/// `gen` è la generazione letta da chi crea il thread, PRIMA di crearlo: letta qui,
/// un file chiesto nel frattempo (Apple Event dal Finder, una freccia) avrebbe la
/// stessa generazione e il file iniziale potrebbe installarsi sopra di esso.
pub fn decodeInitial(state: *GuiAppState, path: []const u8, gen: u32) void {
    scheduler.setThreadPriority(.interactive);
    // Decode interattivo fuori dal pool: le miniature riducono il parallelismo.
    scheduler.beginForeground();
    defer scheduler.endForeground();
    // Latest-wins anche per il decode iniziale (come `loadWorker`): appena la
    // fase coarse spegne lo spinner l'utente può navigare, e il full del file
    // iniziale — ormai superato — non deve sovrascrivere quello navigato.

    // Fase 1 (progressiva): se la cache texture coarse è calda (riapertura), una
    // resa a bassa risoluzione quasi istantanea; poi la fase 2 raffina a pieno.
    // decodeCoarse ritorna null se il formato non la supporta, o .err se la cache
    // è fredda (prima apertura) → in entrambi i casi si salta alla fase full.
    if (coarseWorthwhile(path)) {
        if (decoder_mod.decodeCoarse(path, state.io, state.gpa)) |coarse| {
            var c = coarse;
            if (!navSuperseded(state, gen) and coarseAcceptable(&c, path)) {
                awaitWindow(state, &c);
                var pre = prepareFor(state, &c, path, false);
                pre.coarse = true;
                applyDecoded(state, c, pre, path, gen) catch |e|
                    std.debug.print("apply coarse: {s}\n", .{@errorName(e)});
            } else c.deinit(state.gpa);
        }
    }

    // L'utente ha già navigato oltre? Salta il full decode (l'operazione costosa).
    if (navSuperseded(state, gen)) return;

    var d = decoder_mod.decode(path, state.io, state.gpa);
    if (navSuperseded(state, gen)) {
        d.deinit(state.gpa);
        return;
    }
    if (d == .err) {
        std.debug.print("[gui] caricamento fallito: {s}: {s}\n", .{ path, d.err });
        const msg: []const u8 = std.fmt.allocPrint(state.gpa, "Errore nel caricamento del file:\n{s}", .{d.err}) catch "";
        d.deinit(state.gpa);
        awaitWindow(state, &.{ .text = "" }); // il messaggio è un documento di testo
        applyMessage(state, msg, path, gen) catch {};
        return;
    }
    awaitWindow(state, &d);
    // Staging GPU, RGBA, player A/V e MIDI preparati QUI, fuori lock.
    const pre = prepareFor(state, &d, path, true);
    applyDecoded(state, d, pre, path, gen) catch |e| {
        std.debug.print("Impossibile applicare il file decodificato: {s}\n", .{@errorName(e)});
        showApplyFailure(state, e, path, gen);
    };
    if (navSuperseded(state, gen)) return;
    // La finestra è nata sulla forma stimata (estensione, il decode non è finito in
    // tempo): adattala al contenuto reale. Se main l'ha creata sulla forma
    // pubblicata da `awaitWindow`, è già giusta.
    if (!state.initial_size_known) resizeToContent(state);
    // Contenuto iniziale pronto: precarica i vicini per una navigazione fluida.
    schedulePrefetchAround(state);
}

/// Thread di caricamento asincrono della navigazione: attende le richieste di
/// `postLoad` (cache-miss), decodifica fuori dal thread finestra e installa il
/// risultato con `applyDecoded` (che spegne lo spinner) + resize + prefetch.
/// Latest-wins: se nel frattempo è arrivata una richiesta più recente (`ld_gen`
/// cambiato) scarta il risultato — la nuova verrà processata al giro dopo.
pub fn loadWorker(state: *GuiAppState) void {
    // Decode chiesti dall'utente (navigazione): il loro lavoro parallelo passa
    // davanti a prefetch e miniature.
    scheduler.setThreadPriority(.interactive);
    const io = state.io;
    const gpa = state.gpa;
    while (true) {
        state.nav.mutex.lockUncancelable(io);
        while (!state.nav.stop and state.nav.req == null)
            state.nav.cond.waitUncancelable(io, &state.nav.mutex);
        if (state.nav.stop) {
            state.nav.mutex.unlock(io);
            break;
        }
        const path = state.nav.req.?;
        state.nav.req = null;
        const gen = state.nav.gen;
        state.nav.mutex.unlock(io);
        defer gpa.free(path);
        // Per tutta la richiesta (anche `continue`): le miniature cedono CPU.
        scheduler.beginForeground();
        defer scheduler.endForeground();

        // Spam di frecce: se è GIÀ arrivata una navigazione più recente, salta
        // questa per intero (niente decode né upload) → la più recente verrà presa
        // al giro dopo. Evita di impegnare il worker su modelli oltrepassati.
        if (navSuperseded(state, gen)) continue;

        // Fase 1 progressiva: se la cache mesh coarse è calda (già visto), una resa
        // blurry quasi istantanea → tornando a un modello con le frecce lo spinner
        // si ferma subito invece di attendere il decode full. Se superata nel
        // frattempo o non disponibile, si scarta.
        if (coarseWorthwhile(path)) {
            if (decoder_mod.decodeCoarse(path, io, gpa)) |coarse| {
                var c = coarse;
                if (!navSuperseded(state, gen) and coarseAcceptable(&c, path)) {
                    var pre = prepareFor(state, &c, path, false);
                    pre.coarse = true;
                    applyDecoded(state, c, pre, path, gen) catch |e|
                        std.debug.print("apply coarse (async): {s}\n", .{@errorName(e)});
                } else c.deinit(gpa);
            }
        }

        // Prima del full decode (l'operazione più costosa, ~secondi): se nel
        // frattempo l'utente ha già navigato oltre, saltalo e vai alla più recente.
        // È qui che si evita il "si impalla" dello spam frecce.
        if (navSuperseded(state, gen)) continue;

        // Decode CPU fuori da ogni lock.
        var d = decoder_mod.decode(path, io, gpa);

        // Superseded da una navigazione più recente? scarta (la più nuova arriverà).
        if (navSuperseded(state, gen)) {
            d.deinit(gpa);
            continue;
        }

        if (d == .err) {
            std.debug.print("[gui] caricamento fallito: {s}: {s}\n", .{ path, d.err });
            const msg: []const u8 = std.fmt.allocPrint(gpa, "Errore nel caricamento del file:\n{s}", .{d.err}) catch "";
            d.deinit(gpa);
            applyMessage(state, msg, path, gen) catch {};
        } else {
            // Staging GPU, RGBA, player A/V e MIDI preparati fuori lock (era
            // tutto dentro `applyDecoded`, con spinner e input congelati).
            const pre = prepareFor(state, &d, path, true);
            applyDecoded(state, d, pre, path, gen) catch |e| {
                std.debug.print("Impossibile applicare il file (async): {s}\n", .{@errorName(e)});
                showApplyFailure(state, e, path, gen);
            };
        }
        // Se nel frattempo la richiesta è stata superata, l'install è stato
        // abortito dentro `applyDecoded`: niente resize/prefetch su contenuto
        // che non è mai stato installato.
        if (navSuperseded(state, gen)) continue;
        resizeToContent(state);
        schedulePrefetchAround(state);
    }
}

/// Thread di prefetch: decodifica (e stage-a, se mesh) i file vicini indicati da
/// `pf_want` nella cache `pf_cache`, evitando quelli già presenti ed evincendo
/// quelli non più desiderati (cache limitata ai 2 vicini). Fa SOLO decode+stage
/// (CPU/memfd): non tocca mai il renderer né lo stato condiviso della finestra.
pub fn prefetchWorker(state: *GuiAppState) void {
    scheduler.setThreadPriority(.background);
    const io = state.io;
    const gpa = state.gpa;
    // Soglia oltre cui NON precaricare (file enormi: lenti e pesanti in RAM;
    // tenerne 2 in cache gonfierebbe la memoria). Configurabile via env; vale
    // sia come pre-check sulla taglia su disco sia sui byte decodificati.
    const max_bytes: u64 = prefetchMaxBytes();
    while (true) {
        // Attende una richiesta (o lo stop) e ne prende una copia dei percorsi.
        state.pf.mutex.lockUncancelable(io);
        // Attende una richiesta NUOVA (pf_dirty), non la semplice presenza di
        // vicini desiderati: pf_want è persistente e resterebbe sempre non-null,
        // facendo girare il worker a vuoto. Consuma il flag qui sotto il lock.
        while (!state.pf.stop and !state.pf.dirty)
            state.pf.cond.waitUncancelable(io, &state.pf.mutex);
        if (state.pf.stop) {
            state.pf.mutex.unlock(io);
            break;
        }
        state.pf.dirty = false;
        var want: [2]?[]u8 = .{ null, null };
        for (&want, state.pf.want) |*w, src| w.* = if (src) |s| (gpa.dupe(u8, s) catch null) else null;
        // Evince dalla cache tutto ciò che non è più tra i vicini desiderati.
        var it = state.pf.cache.iterator();
        var to_evict: [8][]const u8 = undefined;
        var n_evict: usize = 0;
        while (it.next()) |entry| {
            const keep = wantContains(&want, entry.key_ptr.*);
            if (!keep and n_evict < to_evict.len) {
                to_evict[n_evict] = entry.key_ptr.*;
                n_evict += 1;
            }
        }
        for (to_evict[0..n_evict]) |k| {
            if (state.pf.cache.fetchRemove(k)) |kv| {
                var v = kv.value;
                v.deinit(gpa);
                gpa.free(kv.key);
            }
        }
        state.pf.mutex.unlock(io);
        defer for (want) |w| if (w) |x| gpa.free(x);

        // Lascia al file corrente il tempo di comporre e presentare il primo
        // frame prima di contendergli CPU e allocatore (misurato: 133% CPU
        // all'apertura con i vicini in decode). Coalesce anche lo spam frecce.
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .awake) catch {};

        // Decodifica (fuori dal lock) i vicini mancanti.
        for (want) |maybe_path| {
            const path = maybe_path orelse continue;
            state.pf.mutex.lockUncancelable(io);
            // Ricontrolla anche `want` corrente: se l'utente ha già navigato
            // oltre, questo vicino è obsoleto e non va decodificato per intero.
            const already = state.pf.cache.contains(path) or state.pf.stop or !wantContains(&state.pf.want, path);
            state.pf.mutex.unlock(io);
            if (already) continue;

            // Salta i file troppo grandi (memoria) — verranno decodificati
            // sincronamente alla navigazione, come prima.
            if (fileSizeBytes(io, path)) |sz| {
                if (sz > max_bytes) continue;
            }

            var d = decoder_mod.decode(path, io, gpa);
            if (d == .err) {
                d.deinit(gpa);
                continue;
            }
            // Cap sui byte DECODIFICATI (un GLB da 40 MB espande in centinaia di MB).
            const bytes = decodedBytes(&d);
            if (bytes > max_bytes) {
                d.deinit(gpa);
                continue;
            }
            var pf = Prefetched{ .decoded = d, .bytes = bytes };
            // Staging mesh + RGBA immagine (+ mip) qui, fuori lock (mai player/MIDI).
            const pre = prepareFor(state, &pf.decoded, path, false);
            pf.stage = pre.stage;
            pf.rgba = pre.rgba;
            pf.mips = pre.mips;
            // Se RGBA è pronta, libera subito la copia RGB sorgente anche nella cache di prefetch.
            if (pf.decoded == .image and pf.rgba != null and pf.decoded.image.pixels.len > 0) {
                gpa.free(pf.decoded.image.pixels);
                pf.decoded.image.pixels = &.{};
            }

            // Reinserisce solo se ancora desiderato e la richiesta non è cambiata.
            state.pf.mutex.lockUncancelable(io);
            const still_wanted = wantContains(&state.pf.want, path) and !state.pf.stop and !state.pf.cache.contains(path);
            if (still_wanted) {
                const key = gpa.dupe(u8, path) catch {
                    state.pf.mutex.unlock(io);
                    pf.deinit(gpa);
                    continue;
                };
                state.pf.cache.put(gpa, key, pf) catch {
                    gpa.free(key);
                    state.pf.mutex.unlock(io);
                    pf.deinit(gpa);
                    continue;
                };
                state.pf.mutex.unlock(io);
            } else {
                state.pf.mutex.unlock(io);
                pf.deinit(gpa);
            }
        }
    }
}

fn wantContains(want: *const [2]?[]u8, path: []const u8) bool {
    for (want) |w| {
        if (w) |x| if (std.mem.eql(u8, x, path)) return true;
    }
    return false;
}

/// Dimensione del file in byte, o `null` se non stat-abile. Senza aprirlo: su una
/// FIFO l'apertura bloccherebbe il thread di prefetch.
fn fileSizeBytes(io: std.Io, path: []const u8) ?u64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return st.size;
}
