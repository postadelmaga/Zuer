const std = @import("std");
const decoder = @import("decoder");
const texcache = @import("texcache.zig");
const MeshData = decoder.MeshData;
const Face = decoder.Face;
const Decoded = decoder.Decoded;

// stb_image (vendor/stb), compilato dentro il plugin: decodifica le texture
// baseColor embeddate nel GLB (PNG/JPEG nel chunk BIN) in RGBA senza processi.
extern fn stbi_load_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]u8;
extern fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;
extern fn stbi_info_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, comp: *c_int) c_int;

/// Tetto sui pixel di una texture sorgente, lo stesso delle immagini (600 MB di
/// RGBA mentre la si decodifica): le dimensioni stanno nell'header, quindi si
/// controllano PRIMA di decodificare. Senza, un JPEG 65535² dentro il BIN chiedeva
/// decine di GB.
const max_tex_source_pixels: usize = 150_000_000;

/// Oltre questa taglia (4096², 64 MB di RGBA) una texture non si decodifica in
/// parallelo con le altre ma da sola, dopo: il picco è una texture grande alla
/// volta invece di una per core.
const max_parallel_tex_pixels: usize = 4096 * 4096;

/// Tetto sui pixel di TUTTE le texture di un modello dopo la riduzione a
/// `max_tex_dim` (64 texture 2048², 1 GiB): il tetto per immagine non basta, perché
/// cento voci di `images` possono puntare allo stesso PNG da 6 KB. Le texture
/// oltre il budget si perdono (quelle parti restano col colore del materiale).
const max_tex_total_pixels: usize = 64 * 2048 * 2048;

/// Vertici di tutta la scena (48 byte l'uno fra posizioni, normali, UV e
/// tangenti: 768 MB). È il tetto per i file che ISTANZIANO: un file piccolo può
/// ripetere la stessa mesh da decine di migliaia di nodi. Un file che i vertici li
/// contiene davvero ne ha diritto al doppio di quanti ne stanno nel suo BIN (vedi
/// `Builder.max_vertices`), quindi un modello grande ma onesto si apre comunque.
const min_scene_vertices: usize = 16 * 1024 * 1024;

// Limite di risoluzione della texture caricata sulla GPU: oltre, si sottocampiona.
const max_tex_dim: usize = 2048;
// Risoluzione del tier COARSE (prima fase progressiva): decode veloce + cache
// minima su disco; la seconda fase ridecodifica a max_tex_dim per il dettaglio.
const coarse_tex_dim: usize = 256;

const GltfAccessor = struct {
    bufferView: ?usize = null,
    byteOffset: ?usize = null,
    componentType: usize,
    count: usize,
    type: []const u8,
};

const GltfBuffer = struct {
    byteLength: usize = 0,
    uri: ?[]const u8 = null,
};

const GltfBufferView = struct {
    buffer: usize = 0,
    byteOffset: ?usize = null,
    byteLength: usize,
    byteStride: ?usize = null,
};

const GltfPrimitive = struct {
    attributes: std.json.Value,
    indices: ?usize = null,
    material: ?usize = null,
};

const GltfMesh = struct {
    primitives: []GltfPrimitive,
};

const GltfTextureRef = struct {
    index: usize,
};

const GltfPbr = struct {
    baseColorFactor: ?[4]f32 = null,
    metallicFactor: ?f32 = null,
    roughnessFactor: ?f32 = null,
    baseColorTexture: ?GltfTextureRef = null,
};

// Estensione KHR_materials_pbrSpecularGlossiness: workflow diffuse/specular
// (molti asset esportati da Maya/Blender). Mappiamo diffuse→baseColor e
// glossiness→(1-roughness), metallic=0.
const GltfSpecGloss = struct {
    diffuseFactor: ?[4]f32 = null,
    diffuseTexture: ?GltfTextureRef = null,
    glossinessFactor: ?f32 = null,
};

const GltfMaterialExt = struct {
    KHR_materials_pbrSpecularGlossiness: ?GltfSpecGloss = null,
};

const GltfMaterial = struct {
    pbrMetallicRoughness: ?GltfPbr = null,
    extensions: ?GltfMaterialExt = null,
    normalTexture: ?GltfTextureRef = null, // normal map (comune a entrambi i workflow)
};

const GltfTexture = struct {
    source: ?usize = null,
};

const GltfImage = struct {
    bufferView: ?usize = null,
    uri: ?[]const u8 = null,
};

const GltfNode = struct {
    mesh: ?usize = null,
    children: ?[]usize = null,
    matrix: ?[16]f32 = null, // column-major (convenzione glTF)
    translation: ?[3]f32 = null,
    rotation: ?[4]f32 = null, // quaternione xyzw
    scale: ?[3]f32 = null,
};

const GltfScene = struct {
    nodes: ?[]usize = null,
};

const GltfStructure = struct {
    buffers: ?[]GltfBuffer = null,
    accessors: ?[]GltfAccessor = null,
    bufferViews: ?[]GltfBufferView = null,
    meshes: ?[]GltfMesh = null,
    materials: ?[]GltfMaterial = null,
    textures: ?[]GltfTexture = null,
    images: ?[]GltfImage = null,
    nodes: ?[]GltfNode = null,
    scenes: ?[]GltfScene = null,
    scene: ?usize = null,
};

/// Tetto per un singolo buffer o immagine esterna referenziata da un `.gltf`.
const max_gltf_resource_bytes: usize = 256 * 1024 * 1024;

/// Valida e percent-decodifica un URI relativo di `.gltf` (`.bin` o texture).
/// Rifiuta path assoluti, drive Windows, byte nulli e componenti `..` sia prima
/// che dopo il percent-decoding (niente traversal fuori dalla cartella del .gltf).
fn resolveRelativeUri(gpa: std.mem.Allocator, base_dir: []const u8, uri: []const u8) ?[]u8 {
    if (base_dir.len == 0 or uri.len == 0 or uri.len > 1024) return null;
    var dec: [1024]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < uri.len) {
        var ch = uri[i];
        if (ch == '%' and i + 2 < uri.len) {
            const hi = std.fmt.charToDigit(uri[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(uri[i + 2], 16) catch return null;
            ch = (hi << 4) | lo;
            i += 3;
        } else {
            i += 1;
        }
        if (ch == 0 or ch == '\\' or ch == ':') return null;
        if (n >= dec.len) return null;
        dec[n] = ch;
        n += 1;
    }
    const rel = dec[0..n];
    if (rel.len == 0 or rel[0] == '/') return null;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return null;
    }
    return std.fs.path.join(gpa, &.{ base_dir, rel }) catch null;
}

/// Decodifica una data-URI `data:<mime>;base64,<payload>` in un buffer `gpa`.
fn decodeDataUri(gpa: std.mem.Allocator, uri: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, uri, "data:")) return error.UnsupportedUri;
    const marker = ";base64,";
    const pos = std.mem.indexOf(u8, uri, marker) orelse return error.UnsupportedUri;
    const payload = uri[pos + marker.len ..];
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(payload) catch return error.InvalidBase64;
    if (dec_len > max_gltf_resource_bytes) return error.ResourceTooLarge;
    const out = try gpa.alloc(u8, dec_len);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, payload) catch return error.InvalidBase64;
    return out;
}

/// Carica un URI `.gltf` (data-URI base64 o file relativo in `base_dir`).
fn loadGltfUri(gpa: std.mem.Allocator, base_dir: []const u8, uri: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, uri, "data:")) return decodeDataUri(gpa, uri);
    const full = resolveRelativeUri(gpa, base_dir, uri) orelse return error.UnsafeUri;
    defer gpa.free(full);
    return decoder.readFileLibc(gpa, full, max_gltf_resource_bytes) catch error.ExternalResourceMissing;
}

// --- Matrici 4×4 column-major (convenzione glTF) -------------------------
const Mat4 = [16]f32;

const identity4: Mat4 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

fn mat4Mul(a: Mat4, b: Mat4) Mat4 {
    var r: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var s: f32 = 0;
            for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
            r[col * 4 + row] = s;
        }
    }
    return r;
}

/// Matrice locale del nodo: `matrix` esplicita oppure composizione T·R·S.
fn nodeLocalMatrix(node: GltfNode) Mat4 {
    if (node.matrix) |m| return m;

    const t = node.translation orelse [3]f32{ 0, 0, 0 };
    const q = node.rotation orelse [4]f32{ 0, 0, 0, 1 };
    const s = node.scale orelse [3]f32{ 1, 1, 1 };

    const x = q[0];
    const y = q[1];
    const z = q[2];
    const w = q[3];
    // Rotazione dal quaternione (righe m00..m22), poi scala per colonna.
    const m00 = 1 - 2 * (y * y + z * z);
    const m01 = 2 * (x * y - w * z);
    const m02 = 2 * (x * z + w * y);
    const m10 = 2 * (x * y + w * z);
    const m11 = 1 - 2 * (x * x + z * z);
    const m12 = 2 * (y * z - w * x);
    const m20 = 2 * (x * z - w * y);
    const m21 = 2 * (y * z + w * x);
    const m22 = 1 - 2 * (x * x + y * y);

    return .{
        m00 * s[0], m10 * s[0], m20 * s[0], 0, // colonna 0
        m01 * s[1], m11 * s[1], m21 * s[1], 0, // colonna 1
        m02 * s[2], m12 * s[2], m22 * s[2], 0, // colonna 2
        t[0], t[1], t[2], 1, // colonna 3 (traslazione)
    };
}

fn transformPoint(m: Mat4, p: [3]f32) [3]f32 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
}

fn transformDir(m: Mat4, d: [3]f32) [3]f32 {
    return .{
        m[0] * d[0] + m[4] * d[1] + m[8] * d[2],
        m[1] * d[0] + m[5] * d[1] + m[9] * d[2],
        m[2] * d[0] + m[6] * d[1] + m[10] * d[2],
    };
}

/// Texture decodificata in RGBA8, posseduta dallo scratch allocator della cache.
const DecodedTex = struct { pixels: []u8, w: usize, h: usize };

/// Indice dell'immagine sorgente referenziata da un GltfTextureRef, o null.
fn texSource(gltf: GltfStructure, tex_ref: GltfTextureRef) ?usize {
    const textures = gltf.textures orelse return null;
    if (tex_ref.index >= textures.len) return null;
    return textures[tex_ref.index].source;
}

/// Decodifica in RGBA8 l'immagine sorgente `source` (PNG/JPEG embeddato via
/// bufferView oppure URI data-base64 / file relativo per `.gltf`). Sottocampiona
/// (box filter) oltre `max_tex_dim`.
fn decodeImageSource(
    gltf: GltfStructure,
    buffers: []const []const u8,
    base_dir: []const u8,
    source: usize,
    allocator: std.mem.Allocator,
    out_w: *usize,
    out_h: *usize,
    coarse: bool,
    /// null = decodifica qualunque taglia. Altrimenti le texture oltre
    /// `max_parallel_tex_pixels` non si decodificano: si segnala qui e si torna null.
    too_big: ?*bool,
) ?[]u8 {
    const images = gltf.images orelse return null;
    if (source >= images.len) return null;
    var owned_encoded: ?[]u8 = null;
    defer if (owned_encoded) |oe| allocator.free(oe);
    const encoded: []const u8 = if (images[source].bufferView) |bv_idx| blk: {
        const bufferViews = gltf.bufferViews orelse return null;
        if (bv_idx >= bufferViews.len) return null;
        const bv = bufferViews[bv_idx];
        if (bv.buffer >= buffers.len) return null;
        const bin_data = buffers[bv.buffer];
        // Offset/lunghezze arrivano dal JSON (usize ostili): somma controllata.
        const start = bv.byteOffset orelse 0;
        const end = std.math.add(usize, start, bv.byteLength) catch return null;
        if (end > bin_data.len) return null;
        break :blk bin_data[start..end];
    } else if (images[source].uri) |uri| blk: {
        const loaded = loadGltfUri(allocator, base_dir, uri) catch return null;
        owned_encoded = loaded;
        break :blk loaded;
    } else return null;
    if (encoded.len == 0 or encoded.len > std.math.maxInt(c_int)) return null;

    // Fase COARSE: SOLO lettura della cache 256² (nessun decode stbi). Un miss
    // ritorna null → il chiamante abortisce la fase coarse (niente doppio decode
    // alla prima apertura); la cache 256 la popola la fase full.
    if (coarse) return texcache.read_cached(allocator, encoded, out_w, out_h);

    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    if (stbi_info_from_memory(encoded.ptr, @intCast(encoded.len), &w, &h, &channels) == 0) return null;
    if (w <= 0 or h <= 0) return null;
    const src_pixels = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    if (src_pixels > max_tex_source_pixels) return null;
    if (too_big) |flag| if (src_pixels > max_parallel_tex_pixels) {
        flag.* = true;
        return null;
    };
    const data = stbi_load_from_memory(encoded.ptr, @intCast(encoded.len), &w, &h, &channels, 4) orelse return null;
    defer stbi_image_free(data);
    if (w <= 0 or h <= 0) return null;

    const rgba = downscaleRgba(data, @intCast(w), @intCast(h), max_tex_dim, allocator, out_w, out_h) orelse return null;
    // Popola la cache coarse (256²) da questa decodifica full: sotto-campiona a 256
    // in un buffer temporaneo e scrivilo, così la prossima apertura ha la coarse.
    var cw: usize = 0;
    var ch: usize = 0;
    if (downscaleRgba(rgba.ptr, out_w.*, out_h.*, coarse_tex_dim, allocator, &cw, &ch)) |cr| {
        texcache.write_cached(allocator, encoded, cw, ch, cr);
        allocator.free(cr);
    }
    return rgba;
}

// --- Cache texture decodificate in parallelo ------------------------------
// Le texture embeddate (spesso 4K) si decodificano con stbi e si sotto-campionano
// sulla CPU: un GLB texture-heavy (es. 16 texture 4096²) costava decine di secondi
// perché fatte in sequenza sul thread di decode. Qui le decodifichiamo una sola
// volta per immagine sorgente (i materiali possono condividerle) e in parallelo su
// tutti i core — è lavoro puramente CPU (stbi usa il malloc di libc, thread-safe) e
// i buffer d'uscita vengono da page_allocator (thread-safe). Ogni submesh a valle
// ne prende una copia col proprio allocatore, quindi l'ownership resta invariata.

const TexCache = std.AutoHashMapUnmanaged(usize, DecodedTex);

const TexJob = struct {
    gltf: GltfStructure,
    buffers: []const []const u8,
    base_dir: []const u8,
    srcs: []const usize,
    results: []?DecodedTex,
    next: std.atomic.Value(usize),
    coarse: bool,
    missed: std.atomic.Value(bool), // coarse: una texture non era in cache 256²
    /// Texture troppo grandi per la fase parallela: le decodifica dopo, una alla
    /// volta, il thread che ha lanciato il job. Ogni indice lo scrive un solo worker.
    deferred: []bool,
    /// Pixel ancora disponibili (vedi `max_tex_total_pixels`).
    pixels_left: std.atomic.Value(isize),
    /// Almeno una texture è stata scartata per budget pixel esaurito.
    tex_dropped: std.atomic.Value(bool),
};

fn decodeTex(job: *TexJob, i: usize, parallel: bool) void {
    var w: usize = 0;
    var h: usize = 0;
    var too_big = false;
    if (decodeImageSource(job.gltf, job.buffers, job.base_dir, job.srcs[i], std.heap.page_allocator, &w, &h, job.coarse, if (parallel) &too_big else null)) |px| {
        const n: isize = @intCast(w * h);
        if (job.pixels_left.fetchSub(n, .monotonic) < n) {
            std.heap.page_allocator.free(px); // budget finito: questa texture si perde
            job.tex_dropped.store(true, .monotonic);
            return;
        }
        job.results[i] = .{ .pixels = px, .w = w, .h = h };
    } else if (too_big) {
        job.deferred[i] = true;
    } else if (job.coarse) {
        // Cache coarse mancante per questa texture: la fase coarse non è
        // completabile senza decodificare (ciò che vogliamo evitare) → segnala.
        job.missed.store(true, .monotonic);
    }
}

fn texWorker(job: *TexJob) void {
    while (true) {
        const i = job.next.fetchAdd(1, .monotonic);
        if (i >= job.srcs.len) break;
        decodeTex(job, i, true);
    }
}

/// Corpo per `HostServices.parallel_for`: ogni indice è una texture sorgente,
/// ognuna scrive solo il proprio `results[i]`.
fn texBody(ctx: ?*anyopaque, i: usize) callconv(.c) void {
    decodeTex(@ptrCast(@alignCast(ctx.?)), i, true);
}

/// Servizi dell'host (scheduler condiviso), impostati da `pluginSetHost` al
/// caricamento del plugin, sotto il mutex del registro: ogni decode successivo
/// passa da quel mutex, quindi vede il valore già pubblicato. Null = host che
/// non li offre (Android, tool vecchi): si ripiega sui thread propri qui sotto.
var host_services: ?*const decoder.HostServices = null;

pub fn pluginSetHost(services: *const decoder.HostServices) void {
    if (services.size < @sizeOf(decoder.HostServices)) return;
    host_services = services;
}

/// Budget di worker thread per la decodifica texture, CONDIVISO tra tutte le
/// chiamate concorrenti a `buildTexCache`: il decode in primo piano e il
/// prefetch dei vicini girano su thread diversi e possono sovrapporsi, e prima
/// ognuno spawnava fino a (core−1) thread PER SÉ — su una CPU a pochi core
/// (es. 2C/4T) due decode insieme arrivavano a 6+ thread CPU-bound contro 4
/// hardware thread, mettendo in ginocchio anche il thread finestra per minuti
/// (percepito come "si impalla" navigando in rapida successione tra modelli
/// testurizzati). Inizializzato pigro a cores-1: un solo decode in volo si
/// comporta come prima (nessuna regressione), più decode concorrenti si
/// spartiscono lo stesso budget invece di sommare i propri.
var texworker_budget: std.atomic.Value(i32) = .init(-1); // -1 = non inizializzato

/// Riserva fino a `want` slot dal budget condiviso (satura a 0). Ritorna
/// quanti se ne sono ottenuti davvero (≤ want) — mai negativo, mai in attesa:
/// se il budget è esaurito la decode chiamante lavora comunque in linea (vedi
/// `texWorker(&job)` in `buildTexCache`), solo senza aiuto extra.
fn reserveTexWorkers(want: usize) usize {
    if (want == 0) return 0;
    var cur = texworker_budget.load(.monotonic);
    if (cur < 0) {
        const cores = std.Thread.getCpuCount() catch 1;
        const initial: i32 = @intCast(@max(0, @as(isize, @intCast(cores)) - 1));
        // Init lazy ATOMICA: solo chi vince il cmpxchg dalla sentinella -1
        // pubblica il valore; chi perde riparte da quello del vincitore (già
        // eventualmente decrementato). Lo store incondizionato di prima poteva
        // RESETTARE il budget mentre un altro decode aveva slot riservati →
        // oversubscription CPU.
        if (texworker_budget.cmpxchgStrong(-1, initial, .monotonic, .monotonic)) |actual| {
            cur = actual;
        } else {
            cur = initial;
        }
    }
    var reserved: usize = 0;
    while (reserved < want and cur > 0) {
        if (texworker_budget.cmpxchgWeak(cur, cur - 1, .monotonic, .monotonic)) |actual| {
            cur = actual;
        } else {
            reserved += 1;
            cur -= 1;
        }
    }
    return reserved;
}

/// Restituisce al budget condiviso gli slot riservati da `reserveTexWorkers`.
fn releaseTexWorkers(n: usize) void {
    if (n == 0) return;
    _ = texworker_budget.fetchAdd(@intCast(n), .monotonic);
}

fn freeTexCache(cache: *TexCache, allocator: std.mem.Allocator) void {
    var it = cache.valueIterator();
    while (it.next()) |dt| std.heap.page_allocator.free(dt.pixels);
    cache.deinit(allocator);
}

/// Decodifica in parallelo tutte le texture (baseColor/diffuse + normal) uniche
/// referenziate dai materiali, indicizzate per immagine sorgente.
fn buildTexCache(gltf: GltfStructure, buffers: []const []const u8, base_dir: []const u8, allocator: std.mem.Allocator, coarse: bool, tex_dropped_out: *bool) !TexCache {
    var cache: TexCache = .empty;
    errdefer freeTexCache(&cache, allocator);

    // Insieme delle immagini sorgente uniche da decodificare.
    var srcset: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer srcset.deinit(allocator);
    if (gltf.materials) |mats| {
        for (mats) |m| {
            var base: ?GltfTextureRef = null;
            if (m.pbrMetallicRoughness) |pbr| {
                base = pbr.baseColorTexture;
            } else if (m.extensions) |ext| {
                if (ext.KHR_materials_pbrSpecularGlossiness) |sg| base = sg.diffuseTexture;
            }
            for ([_]?GltfTextureRef{ base, m.normalTexture }) |r| {
                if (r) |tr| if (texSource(gltf, tr)) |s| try srcset.put(allocator, s, {});
            }
        }
    }
    const n = srcset.count();
    if (n == 0) return cache;

    const srcs = try allocator.alloc(usize, n);
    defer allocator.free(srcs);
    {
        var it = srcset.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) srcs[i] = k.*;
    }

    const results = try allocator.alloc(?DecodedTex, n);
    defer allocator.free(results);
    @memset(results, null);

    const deferred = try allocator.alloc(bool, n);
    defer allocator.free(deferred);
    @memset(deferred, false);

    var job = TexJob{ .gltf = gltf, .buffers = buffers, .base_dir = base_dir, .srcs = srcs, .results = results, .next = .init(0), .coarse = coarse, .missed = .init(false), .deferred = deferred, .pixels_left = .init(max_tex_total_pixels), .tex_dropped = .init(false) };

    // Spawn fino a un budget condiviso da TUTTE le decode in volo (contro
    // (core−1) thread PER CHIAMATA: il decode in primo piano e il prefetch dei
    // vicini girano su thread diversi e possono sovrapporsi, moltiplicando gli
    // spawn — su una CPU a pochi core questo mette in ginocchio anche il thread
    // finestra per minuti, percepito come "si impalla"). Il thread corrente
    // drena comunque la coda, così anche con 0 spawn (budget esaurito) tutte le
    // texture vengono decodificate, solo più lentamente.
    if (host_services) |hs| {
        // Scheduler condiviso dell'host: worker già vivi, limitati per tutto il
        // processo e ordinati per priorità (il decode che l'utente ha aperto
        // passa davanti al prefetch). Ritorna a lavoro finito.
        hs.parallel_for(n, &job, texBody);
    } else {
        var pool: [31]?std.Thread = @splat(null);
        const want = @min(n -| 1, pool.len);
        const spawn_n = reserveTexWorkers(want);
        defer releaseTexWorkers(spawn_n);
        for (0..spawn_n) |i| pool[i] = std.Thread.spawn(.{}, texWorker, .{&job}) catch null;
        texWorker(&job);
        for (0..spawn_n) |i| if (pool[i]) |t| t.join();
    }
    // Le texture grandi, una alla volta (i worker hanno finito: nessuna corsa).
    for (deferred, 0..) |d, i| if (d) decodeTex(&job, i, false);

    // Fase coarse con cache 256² incompleta: aborta (il chiamante farà il full).
    // I risultati parziali (hit di cache) non sono ancora nella map → liberali qui.
    if (coarse and job.missed.load(.monotonic)) {
        for (results) |r| if (r) |dt| std.heap.page_allocator.free(dt.pixels);
        return error.CoarseCacheIncomplete;
    }

    // Popola la mappa sorgente→texture (single-thread, ownership al chiamante).
    tex_dropped_out.* = job.tex_dropped.load(.monotonic);
    for (srcs, results) |s, r| {
        if (r) |dt| try cache.put(allocator, s, dt);
    }
    return cache;
}

/// Preleva dalla cache la texture per `tex_ref`. La copia con l'allocatore del
/// builder avviene UNA volta per immagine sorgente e viene condivisa da tutti i
/// submesh che la referenziano (i glTF riusano lo stesso atlas su decine di
/// primitive: N copie da ~16 MB diventano una). L'ownership del buffer condiviso
/// è del primo submesh in ordine; `decoder.freeSubmeshTextures` libera ogni
/// puntatore una sola volta. null se non decodificata.
fn takeCachedTex(b: *Builder, tex_ref: GltfTextureRef, out_w: *usize, out_h: *usize) ?[]u8 {
    const s = texSource(b.gltf, tex_ref) orelse return null;
    if (b.shared_tex.get(s)) |st| {
        out_w.* = st.w;
        out_h.* = st.h;
        return st.pixels;
    }
    const dt = b.tex_cache.getPtr(s) orelse return null;
    if (dt.pixels.len == 0) return null; // già ceduta, e la memoizzazione era fallita
    const px = b.allocator.dupe(u8, dt.pixels) catch return null;
    // La copia decodificata non serve più: tenerla fino alla fine raddoppiava il
    // picco di ogni modello con texture (`freeTexCache` libera ciò che resta).
    std.heap.page_allocator.free(dt.pixels);
    dt.pixels = &.{};
    // Se la memoizzazione fallisce il submesh possiede la copia da solo:
    // corretto comunque (solo meno condivisione).
    b.shared_tex.put(b.allocator, s, .{ .pixels = px, .w = dt.w, .h = dt.h }) catch {};
    out_w.* = dt.w;
    out_h.* = dt.h;
    return px;
}

/// Copia (ed eventualmente riduce con media per area) i pixel RGBA in un buffer
/// dell'allocator del chiamante, entro `max_dim`×`max_dim`.
fn downscaleRgba(src: [*]const u8, src_w: usize, src_h: usize, max_dim: usize, allocator: std.mem.Allocator, out_w: *usize, out_h: *usize) ?[]u8 {
    const fw: f32 = @floatFromInt(src_w);
    const fh: f32 = @floatFromInt(src_h);
    const fmax: f32 = @floatFromInt(max_dim);
    const scale = @min(1.0, @min(fmax / fw, fmax / fh));
    const dst_w = @max(1, @as(usize, @intFromFloat(@round(fw * scale))));
    const dst_h = @max(1, @as(usize, @intFromFloat(@round(fh * scale))));

    const pixels = allocator.alloc(u8, dst_w * dst_h * 4) catch return null;

    if (dst_w == src_w and dst_h == src_h) {
        @memcpy(pixels, src[0 .. src_w * src_h * 4]);
    } else {
        for (0..dst_h) |dy| {
            const y0 = dy * src_h / dst_h;
            const y1 = @max(y0 + 1, (dy + 1) * src_h / dst_h);
            for (0..dst_w) |dx| {
                const x0 = dx * src_w / dst_w;
                const x1 = @max(x0 + 1, (dx + 1) * src_w / dst_w);
                var sum = [4]u64{ 0, 0, 0, 0 };
                for (y0..y1) |sy| {
                    for (x0..x1) |sx| {
                        const s = (sy * src_w + sx) * 4;
                        inline for (0..4) |c| sum[c] += src[s + c];
                    }
                }
                const count: u64 = @intCast((y1 - y0) * (x1 - x0));
                const d = (dy * dst_w + dx) * 4;
                inline for (0..4) |c| pixels[d + c] = @intCast(sum[c] / count);
            }
        }
    }

    out_w.* = dst_w;
    out_h.* = dst_h;
    return pixels;
}

/// Indice intero di un attributo (es. "NORMAL") nell'oggetto attributes, o null.
fn attributeIndex(attributes: std.json.Value, key: []const u8) ?usize {
    switch (attributes) {
        .object => |obj| if (obj.get(key)) |val| switch (val) {
            .integer => |idx| return std.math.cast(usize, idx), // negativo → null
            else => return null,
        } else return null,
        else => return null,
    }
}

/// Legge un accessor di float (VEC2/VEC3) in un array di `comps` componenti per
/// elemento. `expected_count` vincola il numero di elementi (deve combaciare coi
/// vertici). Ritorna null se l'accessor è assente o incompatibile.
fn readFloatAccessor(
    comptime comps: usize,
    gltf: GltfStructure,
    buffers: []const []const u8,
    accessor_idx: usize,
    expected_count: usize,
    allocator: std.mem.Allocator,
) !?[][comps]f32 {
    const accessors = gltf.accessors orelse return null;
    const bufferViews = gltf.bufferViews orelse return null;
    if (accessor_idx >= accessors.len) return null;
    const acc = accessors[accessor_idx];
    if (acc.componentType != 5126) return null; // solo f32
    if (acc.count != expected_count) return null;
    const want_type = switch (comps) {
        2 => "VEC2",
        3 => "VEC3",
        else => "VEC4",
    };
    if (!std.mem.eql(u8, acc.type, want_type)) return null;

    const bv_idx = acc.bufferView orelse return null;
    if (bv_idx >= bufferViews.len) return null;
    const bv = bufferViews[bv_idx];
    if (bv.buffer >= buffers.len) return null;
    const bin_data = buffers[bv.buffer];
    // Offset e stride arrivano dal JSON (usize ostili): l'aritmetica va fatta
    // con somme/moltiplicazioni controllate, e si valida a monte che l'ULTIMO
    // elemento stia dentro il BIN (così il loop non ha bisogno di controlli).
    const base = std.math.add(usize, bv.byteOffset orelse 0, acc.byteOffset orelse 0) catch return null;
    const stride = bv.byteStride orelse (comps * 4);
    // Uno stride più corto dell'elemento (0 compreso) farebbe stare nel BIN
    // qualunque `count`: l'allocazione qui sotto non avrebbe più un limite.
    if (stride < comps * 4) return null;
    if (expected_count == 0) return null;
    const span = std.math.mul(usize, expected_count - 1, stride) catch return null;
    const last = std.math.add(usize, base, span) catch return null;
    const end = std.math.add(usize, last, comps * 4) catch return null;
    if (end > bin_data.len) return null;

    const out = try allocator.alloc([comps]f32, expected_count);
    errdefer allocator.free(out);
    var i: usize = 0;
    while (i < expected_count) : (i += 1) {
        const off = base + i * stride;
        inline for (0..comps) |c| {
            out[i][c] = @bitCast(std.mem.readInt(u32, bin_data[off + c * 4 ..][0..4], .little));
        }
    }
    return out;
}

pub fn decode(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator, coarse: bool) Decoded {
    return decodeAt(bytes, filename, "", allocator, coarse);
}

pub fn decodeAt(bytes: []const u8, filename: []const u8, base_dir: []const u8, allocator: std.mem.Allocator, coarse: bool) Decoded {
    defer allocator.free(bytes);

    // GLB binario (magic "glTF") vs glTF JSON (.gltf) con buffer esterni o data-URI.
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "glTF")) {
        if (bytes.len < 20) return decoder.pluginError(allocator, .{ .it = "File GLB troppo piccolo", .en = "GLB file too small" }, .{});
        const version = std.mem.readInt(u32, bytes[4..8], .little);
        if (version != 2) return decoder.pluginError(allocator, .{
            .it = "Versione glTF non supportata (solo v2)",
            .en = "Unsupported glTF version (v2 only)",
        }, .{});

        // Chunk 0: JSON. Le lunghezze arrivano dal file (u32 ostili): tutta
        // l'aritmetica degli offset si fa in usize con controlli espliciti, così un
        // GLB corrotto produce un errore e mai un overflow/OOB.
        const chunk0_len: usize = std.mem.readInt(u32, bytes[12..16], .little);
        const chunk0_type = std.mem.readInt(u32, bytes[16..20], .little);
        if (chunk0_type != 0x4E4F534A) return decoder.pluginError(allocator, .{ .it = "Il primo chunk GLB deve essere JSON", .en = "The first GLB chunk must be JSON" }, .{});
        const json_end = std.math.add(usize, 20, chunk0_len) catch return decoder.pluginError(allocator, .{
            .it = "JSON chunk fuori dai limiti del file",
            .en = "JSON chunk outside the file bounds",
        }, .{});
        if (json_end > bytes.len) return decoder.pluginError(allocator, .{
            .it = "JSON chunk fuori dai limiti del file",
            .en = "JSON chunk outside the file bounds",
        }, .{});
        const json_str = bytes[20..json_end];

        // Chunk 1: BIN
        const chunk1_offset = json_end;
        const chunk1_hdr_end = std.math.add(usize, chunk1_offset, 8) catch return decoder.pluginError(allocator, .{ .it = "Nessun chunk BIN trovato", .en = "No BIN chunk found" }, .{});
        if (chunk1_hdr_end > bytes.len) return decoder.pluginError(allocator, .{ .it = "Nessun chunk BIN trovato", .en = "No BIN chunk found" }, .{});
        const chunk1_len: usize = std.mem.readInt(u32, bytes[chunk1_offset..][0..4], .little);
        const chunk1_type = std.mem.readInt(u32, bytes[chunk1_offset + 4 ..][0..4], .little);
        if (chunk1_type != 0x004E4942) return decoder.pluginError(allocator, .{
            .it = "Il secondo chunk GLB deve essere BIN",
            .en = "The second GLB chunk must be BIN",
        }, .{});
        const bin_end = std.math.add(usize, chunk1_hdr_end, chunk1_len) catch return decoder.pluginError(allocator, .{
            .it = "BIN chunk fuori dai limiti del file",
            .en = "BIN chunk outside the file bounds",
        }, .{});
        if (bin_end > bytes.len) return decoder.pluginError(allocator, .{
            .it = "BIN chunk fuori dai limiti del file",
            .en = "BIN chunk outside the file bounds",
        }, .{});
        const bin_data = bytes[chunk1_hdr_end..bin_end];

        var parsed = std.json.parseFromSlice(GltfStructure, allocator, json_str, .{ .ignore_unknown_fields = true }) catch |err| {
            const msg = decoder.allocTr(allocator, .{ .it = "Errore parsing JSON glTF: {s}", .en = "Error parsing glTF JSON: {s}" }, .{@errorName(err)}) catch "";
            return .{ .err = msg };
        };
        defer parsed.deinit();

        const bufs = [_][]const u8{bin_data};
        const mesh_data = decodeGltfScene(parsed.value, &bufs, "", filename, allocator, coarse) catch |err| {
            const msg = decoder.allocTr(allocator, .{
                .it = "Errore decodifica modello 3D GLB: {s}",
                .en = "Error decoding GLB 3D model: {s}",
            }, .{@errorName(err)}) catch "";
            return .{ .err = msg };
        };
        return .{ .mesh = mesh_data };
    }

    // glTF JSON (.gltf): parsa il JSON e carica i buffer (data-URI o file .bin relativi).
    const trimmed = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') {
        return decoder.pluginError(allocator, .{ .it = "Formato glTF/GLB non valido", .en = "Invalid glTF/GLB format" }, .{});
    }
    var parsed = std.json.parseFromSlice(GltfStructure, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        const msg = decoder.allocTr(allocator, .{ .it = "Errore parsing JSON glTF: {s}", .en = "Error parsing glTF JSON: {s}" }, .{@errorName(err)}) catch "";
        return .{ .err = msg };
    };
    defer parsed.deinit();
    const gltf = parsed.value;

    const buf_defs = gltf.buffers orelse return decoder.pluginError(allocator, .{ .it = "File glTF senza buffer", .en = "glTF file without buffers" }, .{});
    if (buf_defs.len == 0 or buf_defs.len > 256) return decoder.pluginError(allocator, .{ .it = "Numero buffer glTF non valido", .en = "Invalid number of glTF buffers" }, .{});
    const owned_bufs = allocator.alloc([]u8, buf_defs.len) catch return .{ .err = "" };
    var loaded_count: usize = 0;
    defer {
        for (owned_bufs[0..loaded_count]) |ob| allocator.free(ob);
        allocator.free(owned_bufs);
    }
    for (buf_defs, 0..) |bd, i| {
        if (bd.byteLength > max_gltf_resource_bytes) return decoder.pluginError(allocator, .{ .it = "Buffer glTF troppo grande", .en = "glTF buffer too large" }, .{});
        const uri = bd.uri orelse return decoder.pluginError(allocator, .{ .it = "Buffer glTF senza URI", .en = "glTF buffer without a URI" }, .{});
        owned_bufs[i] = loadGltfUri(allocator, base_dir, uri) catch |err| {
            const msg = decoder.allocTr(allocator, .{ .it = "Errore caricamento buffer glTF: {s}", .en = "Error loading glTF buffer: {s}" }, .{@errorName(err)}) catch "";
            return .{ .err = msg };
        };
        loaded_count += 1;
    }
    const buf_views = allocator.alloc([]const u8, buf_defs.len) catch return .{ .err = "" };
    defer allocator.free(buf_views);
    for (owned_bufs, 0..) |ob, i| buf_views[i] = ob;

    const mesh_data = decodeGltfScene(gltf, buf_views, base_dir, filename, allocator, coarse) catch |err| {
        const msg = decoder.allocTr(allocator, .{
            .it = "Errore decodifica modello 3D glTF: {s}",
            .en = "Error decoding glTF 3D model: {s}",
        }, .{@errorName(err)}) catch "";
        return .{ .err = msg };
    };
    return .{ .mesh = mesh_data };
}

/// Stato di fusione della scena: geometria unica + submesh per-materiale.
const Builder = struct {
    gltf: GltfStructure,
    buffers: []const []const u8,
    allocator: std.mem.Allocator,
    tex_cache: TexCache,
    /// Copie (con b.allocator) memoizzate per immagine sorgente: i submesh che
    /// condividono un atlas puntano allo stesso buffer (vedi takeCachedTex).
    shared_tex: TexCache,
    vertices: std.ArrayList([3]f32),
    normals: std.ArrayList([3]f32),
    uvs: std.ArrayList([2]f32),
    tangents: std.ArrayList([4]f32),
    faces: std.ArrayList(Face),
    submeshes: std.ArrayList(decoder.SubMesh),
    bbox_min: [3]f32,
    bbox_max: [3]f32,
    /// Nodi già attraversati. In glTF la gerarchia è un albero (un nodo ha al più
    /// un genitore): un nodo raggiunto due volte è un ciclo o un ventaglio
    /// (`children: [0, 0]`), e senza questo erano 2^64 visite.
    visited: []bool,
    /// Tetti della scena: il doppio dei vertici che stanno nel BIN, e mai meno di
    /// `min_scene_vertices`; due facce per vertice (24 byte l'una).
    max_vertices: usize,
    max_faces: usize,
    all_normals: bool, // false appena una primitiva è priva di NORMAL affidabili
    all_tangents: bool, // false appena una primitiva è priva di TANGENT
};

fn accessorCount(gltf: GltfStructure, idx: usize) ?usize {
    const accessors = gltf.accessors orelse return null;
    if (idx >= accessors.len) return null;
    return accessors[idx].count;
}

/// Radici della scena: la scena esplicita se presente, altrimenti null (il
/// chiamante ripiega sui nodi non referenziati come figli).
fn rootsFromScene(gltf: GltfStructure) ?[]const usize {
    const scenes = gltf.scenes orelse return null;
    if (scenes.len == 0) return null;
    const idx = gltf.scene orelse 0;
    const si = if (idx < scenes.len) idx else 0;
    return scenes[si].nodes orelse null;
}

/// Aggiunge una primitiva alla geometria fusa, trasformata dalla matrice di
/// mondo del nodo, e registra il submesh (intervallo indici + materiale/texture).
fn addPrimitive(b: *Builder, prim: GltfPrimitive, world: Mat4) !void {
    const pos_idx = attributeIndex(prim.attributes, "POSITION") orelse return;
    const count = accessorCount(b.gltf, pos_idx) orelse return;
    if (count == 0) return;
    if (count > b.max_vertices - b.vertices.items.len) return error.SceneTooLarge;
    const positions = (try readFloatAccessor(3, b.gltf, b.buffers, pos_idx, count, b.allocator)) orelse return;
    defer b.allocator.free(positions);

    const vertex_offset = b.vertices.items.len;

    // Le liste per-vertice crescono tutte di esattamente `count` elementi: una
    // sola riserva a monte evita la catena di riallocazioni geometriche (e le
    // relative copie) che gli append farebbero primitiva per primitiva.
    try b.vertices.ensureUnusedCapacity(b.allocator, count);
    try b.normals.ensureUnusedCapacity(b.allocator, count);
    try b.uvs.ensureUnusedCapacity(b.allocator, count);
    try b.tangents.ensureUnusedCapacity(b.allocator, count);

    for (positions) |p| {
        const t = transformPoint(world, p);
        const wp: [3]f32 = .{ decoder.finiteOrZero(t[0]), decoder.finiteOrZero(t[1]), decoder.finiteOrZero(t[2]) };
        b.vertices.appendAssumeCapacity(wp);
        inline for (0..3) |c| {
            b.bbox_min[c] = @min(b.bbox_min[c], wp[c]);
            b.bbox_max[c] = @max(b.bbox_max[c], wp[c]);
        }
    }

    // Normali autorali trasformate; se assenti, zeri e flag → ricostruzione a valle.
    if (attributeIndex(prim.attributes, "NORMAL")) |ni| {
        if (try readFloatAccessor(3, b.gltf, b.buffers, ni, count, b.allocator)) |ns| {
            defer b.allocator.free(ns);
            for (ns) |n| b.normals.appendAssumeCapacity(transformDir(world, n));
        } else {
            b.all_normals = false;
            @memset(b.normals.addManyAsSliceAssumeCapacity(count), .{ 0, 0, 0 });
        }
    } else {
        b.all_normals = false;
        @memset(b.normals.addManyAsSliceAssumeCapacity(count), .{ 0, 0, 0 });
    }

    // UV (sempre una per vertice: (0,0) se assenti).
    var had_uv = false;
    if (attributeIndex(prim.attributes, "TEXCOORD_0")) |ui| {
        if (try readFloatAccessor(2, b.gltf, b.buffers, ui, count, b.allocator)) |us| {
            defer b.allocator.free(us);
            had_uv = true;
            // Non finite → 0: a valle le UV diventano indici di pixel.
            for (us) |u| b.uvs.appendAssumeCapacity(.{ decoder.finiteOrZero(u[0]), decoder.finiteOrZero(u[1]) });
        } else {
            @memset(b.uvs.addManyAsSliceAssumeCapacity(count), .{ 0, 0 });
        }
    } else {
        @memset(b.uvs.addManyAsSliceAssumeCapacity(count), .{ 0, 0 });
    }

    // Tangenti autorali (vec4: xyz direzione + w handedness). xyz trasformate
    // dalla matrice di mondo; se assenti, zeri e flag → il loader le ricostruisce.
    if (attributeIndex(prim.attributes, "TANGENT")) |ti| {
        if (try readFloatAccessor(4, b.gltf, b.buffers, ti, count, b.allocator)) |ts| {
            defer b.allocator.free(ts);
            for (ts) |t| {
                const wt = transformDir(world, .{ t[0], t[1], t[2] });
                b.tangents.appendAssumeCapacity(.{ wt[0], wt[1], wt[2], t[3] });
            }
        } else {
            b.all_tangents = false;
            @memset(b.tangents.addManyAsSliceAssumeCapacity(count), .{ 0, 0, 0, 1 });
        }
    } else {
        b.all_tangents = false;
        @memset(b.tangents.addManyAsSliceAssumeCapacity(count), .{ 0, 0, 0, 1 });
    }

    // Facce (indici con offset dei vertici del submesh).
    const first_index = b.faces.items.len * 3;
    try addFaces(b, prim, count, vertex_offset);
    const index_count = b.faces.items.len * 3 - first_index;
    if (index_count == 0) return;

    // Materiale + texture baseColor del submesh. Supporta sia il workflow
    // standard metallic-roughness sia l'estensione specular-glossiness.
    var sub = decoder.SubMesh{ .first_index = first_index, .index_count = index_count };
    if (prim.material) |mat_idx| {
        if (b.gltf.materials) |materials| {
            if (mat_idx < materials.len) {
                const mat = materials[mat_idx];
                var tex_ref: ?GltfTextureRef = null;
                if (mat.pbrMetallicRoughness) |pbr| {
                    if (pbr.baseColorFactor) |bc| sub.base_color = bc;
                    if (pbr.metallicFactor) |mv| sub.metallic = mv;
                    if (pbr.roughnessFactor) |rv| sub.roughness = rv;
                    tex_ref = pbr.baseColorTexture;
                } else if (mat.extensions) |ext| {
                    if (ext.KHR_materials_pbrSpecularGlossiness) |sg| {
                        if (sg.diffuseFactor) |df| sub.base_color = df;
                        sub.metallic = 0; // spec-gloss: superficie non metallica
                        // roughness = 1-glossiness, con un minimo per evitare la
                        // degenerazione GGX (alpha=roughness²→0) senza il gloss map.
                        if (sg.glossinessFactor) |g| sub.roughness = @max(0.05, 1.0 - g);
                        tex_ref = sg.diffuseTexture;
                    }
                }
                if (had_uv) {
                    if (tex_ref) |tref| {
                        if (takeCachedTex(b, tref, &sub.tex_width, &sub.tex_height)) |px| {
                            sub.tex_pixels = px;
                        }
                    }
                    // Normal map (dati lineari, decodifica identica in RGBA8).
                    if (mat.normalTexture) |nref| {
                        if (takeCachedTex(b, nref, &sub.nrm_tex_width, &sub.nrm_tex_height)) |px| {
                            sub.nrm_tex_pixels = px;
                        }
                    }
                }
            }
        }
    }
    try b.submeshes.append(b.allocator, sub);
}

fn addFaces(b: *Builder, prim: GltfPrimitive, pos_count: usize, vertex_offset: usize) !void {
    if (prim.indices) |ind_idx| {
        const accessors = b.gltf.accessors orelse return error.NoAccessors;
        if (ind_idx >= accessors.len) return error.AccessorOutOfBounds;
        const acc = accessors[ind_idx];
        const bvs = b.gltf.bufferViews orelse return error.NoBufferViews;
        const bv_idx = acc.bufferView orelse return error.NoBufferViewForIndices;
        if (bv_idx >= bvs.len) return error.BufferViewOutOfBounds;
        const bv = bvs[bv_idx];
        if (bv.buffer >= b.buffers.len) return error.BufferViewOutOfBounds;
        const bin_data = b.buffers[bv.buffer];
        // Somma controllata: gli offset arrivano dal JSON (usize ostili).
        const ind_offset = std.math.add(usize, bv.byteOffset orelse 0, acc.byteOffset orelse 0) catch return error.OutOfBounds;
        // Numero di triangoli noto a priori dall'accessor: una riserva sola. Il
        // tetto conta le facce di tutta la scena: ogni nodo che istanzia la mesh
        // le riaggiunge, e `count` da solo è limitato appena dalla taglia del BIN.
        if (acc.count / 3 > b.max_faces - b.faces.items.len) return error.SceneTooLarge;
        try b.faces.ensureUnusedCapacity(b.allocator, acc.count / 3);
        var j: usize = 0;
        while (j + 2 < acc.count) : (j += 3) {
            const v1 = try readIndex(bin_data, ind_offset, j, acc.componentType);
            const v2 = try readIndex(bin_data, ind_offset, j + 1, acc.componentType);
            const v3 = try readIndex(bin_data, ind_offset, j + 2, acc.componentType);
            b.faces.appendAssumeCapacity(.{ .v1 = v1 + vertex_offset, .v2 = v2 + vertex_offset, .v3 = v3 + vertex_offset });
        }
    } else {
        // Senza indici i vertici sono già in ordine di triangolo: count/3 facce.
        try b.faces.ensureUnusedCapacity(b.allocator, pos_count / 3);
        var j: usize = 0;
        while (j + 2 < pos_count) : (j += 3) {
            b.faces.appendAssumeCapacity(.{ .v1 = j + vertex_offset, .v2 = j + 1 + vertex_offset, .v3 = j + 2 + vertex_offset });
        }
    }
}

fn addNode(b: *Builder, node_idx: usize, parent: Mat4, depth: u32) !void {
    if (depth > 64) return; // profondità della ricorsione
    const nodes = b.gltf.nodes orelse return;
    if (node_idx >= nodes.len) return;
    if (b.visited[node_idx]) return;
    b.visited[node_idx] = true;
    const node = nodes[node_idx];
    const world = mat4Mul(parent, nodeLocalMatrix(node));
    if (node.mesh) |mi| {
        if (b.gltf.meshes) |meshes| {
            if (mi < meshes.len) {
                for (meshes[mi].primitives) |prim| try addPrimitive(b, prim, world);
            }
        }
    }
    if (node.children) |children| {
        for (children) |c| try addNode(b, c, world, depth + 1);
    }
}

/// Carica l'intera scena glTF: attraversa il grafo dei nodi applicando le
/// trasformazioni, fonde tutte le mesh/primitive in un'unica geometria e
/// produce un submesh per primitiva (materiale + texture propri).
fn decodeGltfScene(gltf: GltfStructure, buffers: []const []const u8, base_dir: []const u8, filename: []const u8, allocator: std.mem.Allocator, coarse: bool) !MeshData {
    // Texture decodificate in parallelo, una per immagine sorgente (vedi buildTexCache).
    var tex_dropped = false;
    var tex_cache = try buildTexCache(gltf, buffers, base_dir, allocator, coarse, &tex_dropped);
    defer freeTexCache(&tex_cache, allocator);

    var total_bin_bytes: usize = 0;
    for (buffers) |buf| total_bin_bytes +|= buf.len;
    const max_vertices = @max(min_scene_vertices, total_bin_bytes / 12 * 2);
    const visited = try allocator.alloc(bool, if (gltf.nodes) |n| n.len else 0);
    defer allocator.free(visited);
    @memset(visited, false);

    var b = Builder{
        .gltf = gltf,
        .buffers = buffers,
        .allocator = allocator,
        .tex_cache = tex_cache,
        .shared_tex = .empty,
        .vertices = .empty,
        .normals = .empty,
        .uvs = .empty,
        .tangents = .empty,
        .faces = .empty,
        .submeshes = .empty,
        .bbox_min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
        .bbox_max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
        .visited = visited,
        .max_vertices = max_vertices,
        .max_faces = max_vertices * 2,
        .all_normals = true,
        .all_tangents = true,
    };
    // La mappa di memoizzazione si libera sempre (i pixel appartengono ai
    // submesh, qui si rilascia solo la struttura).
    defer b.shared_tex.deinit(allocator);
    errdefer {
        b.vertices.deinit(allocator);
        b.normals.deinit(allocator);
        b.uvs.deinit(allocator);
        b.tangents.deinit(allocator);
        b.faces.deinit(allocator);
        // Le texture possono essere condivise tra submesh: free dedup-aware.
        decoder.freeSubmeshTextures(b.submeshes.items, allocator);
        b.submeshes.deinit(allocator);
    }

    if (gltf.nodes) |nodes| {
        if (rootsFromScene(gltf)) |roots| {
            for (roots) |r| try addNode(&b, r, identity4, 0);
        } else {
            // Nessuna scena esplicita: radici = nodi non referenziati come figli.
            const is_child = try allocator.alloc(bool, nodes.len);
            defer allocator.free(is_child);
            @memset(is_child, false);
            for (nodes) |n| if (n.children) |ch| {
                for (ch) |c| if (c < nodes.len) {
                    is_child[c] = true;
                };
            };
            for (0..nodes.len) |i| if (!is_child[i]) try addNode(&b, i, identity4, 0);
        }
    } else if (gltf.meshes) |meshes| {
        // Nessun grafo di scena: tutte le mesh all'identità.
        for (meshes) |mesh| for (mesh.primitives) |prim| try addPrimitive(&b, prim, identity4);
    }

    if (b.vertices.items.len == 0) return error.NoGeometry;
    const vcount = b.vertices.items.len;

    const name = try allocator.dupe(u8, filename);
    errdefer allocator.free(name);

    const center = [3]f32{
        (b.bbox_min[0] + b.bbox_max[0]) / 2.0,
        (b.bbox_min[1] + b.bbox_max[1]) / 2.0,
        (b.bbox_min[2] + b.bbox_max[2]) / 2.0,
    };

    // Le liste diventano slice una alla volta, ognuna col suo `errdefer`: se una
    // conversione fallisce, quelle già fatte non restano orfane. Una lista svuotata
    // da `toOwnedSlice` o da `clearAndFree` resta valida per l'`errdefer` in cima
    // (con `deinit` sarebbe stata liberata due volte).

    // Normali solo se ogni primitiva le aveva; altrimenti si scartano e il
    // loader le ricostruisce smooth sull'intera geometria fusa.
    var normals_slice: [][3]f32 = &.{};
    if (b.all_normals and b.normals.items.len == vcount) {
        normals_slice = try b.normals.toOwnedSlice(allocator);
    } else {
        b.normals.clearAndFree(allocator);
    }
    errdefer allocator.free(normals_slice);

    // Tangenti: solo se ogni primitiva le aveva; altrimenti si scartano e il
    // loader le ricostruisce da UV/posizioni (serve solo dove c'è normal map).
    var tangents_slice: [][4]f32 = &.{};
    if (b.all_tangents and b.tangents.items.len == vcount) {
        tangents_slice = try b.tangents.toOwnedSlice(allocator);
    } else {
        b.tangents.clearAndFree(allocator);
    }
    errdefer allocator.free(tangents_slice);

    const num_faces = b.faces.items.len;
    const vertices_slice = try b.vertices.toOwnedSlice(allocator);
    errdefer allocator.free(vertices_slice);
    const faces_slice = try b.faces.toOwnedSlice(allocator);
    errdefer allocator.free(faces_slice);
    const uvs_slice = try b.uvs.toOwnedSlice(allocator);
    errdefer allocator.free(uvs_slice);
    // Ultima: dopo questa niente fallisce più (le texture restano dei submesh).
    const submeshes_slice = try b.submeshes.toOwnedSlice(allocator);
    const trunc_owned: []const u8 = if (tex_dropped)
        (allocator.dupe(u8, decoder.tr(.{
            .it = "alcune texture omesse per limite memoria",
            .en = "some textures omitted due to the memory limit",
        })) catch "")
    else
        &.{};

    return .{
        .num_vertices = vcount,
        .num_faces = num_faces,
        .num_normals = normals_slice.len,
        .bbox_min = b.bbox_min,
        .bbox_max = b.bbox_max,
        .center = center,
        .name = name,
        .vertices = vertices_slice,
        .faces = faces_slice,
        .normals = normals_slice,
        .uvs = uvs_slice,
        .tangents = tangents_slice,
        .submeshes = submeshes_slice,
        .truncated = trunc_owned,
    };
}

fn readIndex(bin_data: []const u8, offset: usize, index: usize, component_type: usize) !usize {
    // `index` deriva da acc.count (JSON ostile): aritmetica controllata.
    switch (component_type) {
        5121 => { // u8
            const idx = std.math.add(usize, offset, index) catch return error.OutOfBounds;
            if (idx >= bin_data.len) return error.OutOfBounds;
            return bin_data[idx];
        },
        5123 => { // u16
            const rel = std.math.mul(usize, index, 2) catch return error.OutOfBounds;
            const idx = std.math.add(usize, offset, rel) catch return error.OutOfBounds;
            const end = std.math.add(usize, idx, 2) catch return error.OutOfBounds;
            if (end > bin_data.len) return error.OutOfBounds;
            return std.mem.readInt(u16, bin_data[idx..][0..2], .little);
        },
        5125 => { // u32
            const rel = std.math.mul(usize, index, 4) catch return error.OutOfBounds;
            const idx = std.math.add(usize, offset, rel) catch return error.OutOfBounds;
            const end = std.math.add(usize, idx, 4) catch return error.OutOfBounds;
            if (end > bin_data.len) return error.OutOfBounds;
            return std.mem.readInt(u32, bin_data[idx..][0..4], .little);
        },
        else => return error.UnsupportedIndexType,
    }
}

pub const plugin_name = "glb";

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    const clean = decoder.stripFragment(req.path);
    return decodeAt(req.content, std.fs.path.basename(clean), std.fs.path.dirname(clean) orelse ".", req.allocator, false);
}

/// Prima fase progressiva: texture al tier coarse (256², da cache se presente →
/// resa istantanea). L'host la usa opzionalmente prima del decode pieno.
pub fn pluginDecodeCoarse(req: decoder.PluginRequest) decoder.Decoded {
    const clean = decoder.stripFragment(req.path);
    return decodeAt(req.content, std.fs.path.basename(clean), std.fs.path.dirname(clean) orelse ".", req.allocator, true);
}

comptime {
    decoder.exportPlugin(@This());
}

test "resolveRelativeUri: rifiuta traversal e path assoluti" {
    const a = std.testing.allocator;
    const ok = resolveRelativeUri(a, "/tmp/model", "textures/albedo%201.png").?;
    defer a.free(ok);
    try std.testing.expectEqualStrings("/tmp/model/textures/albedo 1.png", ok);
    try std.testing.expect(resolveRelativeUri(a, "/tmp/model", "../secret.bin") == null);
    try std.testing.expect(resolveRelativeUri(a, "/tmp/model", "%2e%2e/secret.bin") == null);
    try std.testing.expect(resolveRelativeUri(a, "/tmp/model", "/etc/passwd") == null);
    try std.testing.expect(resolveRelativeUri(a, "/tmp/model", "C:\\foo.bin") == null);
}

test "decode .gltf con buffer data-URI base64" {
    const a = std.testing.allocator;
    // 3 vertici f32 (36 byte): (0,0,0), (1,0,0), (0,1,0) → base64
    var raw: [36]u8 = undefined;
    const pts = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    for (pts, 0..) |v, i| std.mem.writeInt(u32, raw[i * 4 ..][0..4], @bitCast(v), .little);
    var b64_buf: [64]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, &raw);
    const json = try std.fmt.allocPrint(a,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":36,"uri":"data:application/octet-stream;base64,{s}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}]}}
    , .{b64});
    var d = decode(json, "tri.gltf", a, false);
    defer d.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), d.mesh.vertices.len);
    try std.testing.expectEqual(@as(usize, 1), d.mesh.faces.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), d.mesh.bbox_max[0], 1e-6);

    // .gltf con buffer esterno .bin nella stessa cartella.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "geom.bin", .data = &raw });
    const base_dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(base_dir);
    const ext_json = try a.dupe(u8,
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":36,"uri":"geom.bin"}],"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}
    );
    var d_ext = decodeAt(ext_json, "ext.gltf", base_dir, a, false);
    defer d_ext.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), d_ext.mesh.vertices.len);
    try std.testing.expectEqual(@as(usize, 1), d_ext.mesh.faces.len);
}
