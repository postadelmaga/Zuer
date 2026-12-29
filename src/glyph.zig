//! Motore di rasterizzazione glifi nativo, basato su stb_truetype e sui font
//! Hack embeddati nel binario (le stesse facce del monospace di default di egui,
//! per parità con viewer). Rasterizza i glifi alla dimensione esatta dei pixel
//! (niente scaling → nitido) e li memorizza in cache; è condiviso dal percorso
//! CPU (blend diretto in un buffer RGB) e da quello GPU (atlante di texture).

const std = @import("std");
// Curve gamma/stem-darkening condivise da zicro.paint: stesse LUT del chrome e
// dei panel di zrame, così la resa tipografica è identica per costruzione.
const paint = @import("zicro").paint;
// Tradotto dallo step translate-c di `addStbTruetype` (vedi src/c/stb.h).
const c = @import("stb_c");

/// Facce disponibili (Hack): il codice usa regular+bold, il markdown anche i corsivi.
pub const Style = enum(u2) { regular = 0, bold = 1, italic = 2, bold_italic = 3 };

const font_regular = @embedFile("assets/Hack-Regular.ttf");
const font_bold = @embedFile("assets/Hack-Bold.ttf");
const font_italic = @embedFile("assets/Hack-Italic.ttf");
const font_bold_italic = @embedFile("assets/Hack-BoldItalic.ttf");

/// I file TrueType della famiglia `mono`, per `Style`: la stampa li incorpora
/// nel PDF così la carta usa gli stessi glifi dello schermo.
pub const mono_fonts = [4][]const u8{ font_regular, font_bold, font_italic, font_bold_italic };
/// stb_truetype, per chi deve leggere le metriche delle facce (la stampa).
pub const stb = c;

// Famiglia proporzionale per il rendering "foglio di calcolo" delle tabelle:
// Ubuntu-Light, lo stesso font di default di egui usato da ../viewer, così csv/xlsx
// hanno resa identica. Ubuntu-Light non ha una faccia bold: header e corsivi
// ripiegano sulla stessa faccia (in viewer l'header è distinto solo dal colore).
const font_sans_regular = @embedFile("assets/Ubuntu-Light.ttf");
const font_sans_bold = @embedFile("assets/Ubuntu-Light.ttf");

// Famiglia proporzionale del markdown (testo corrente, titoli, celle): Liberation
// Sans nelle quattro facce, metricamente compatibile con Arial.
const font_prose_regular = @embedFile("assets/LiberationSans-Regular.ttf");
const font_prose_bold = @embedFile("assets/LiberationSans-Bold.ttf");
const font_prose_italic = @embedFile("assets/LiberationSans-Italic.ttf");
const font_prose_bold_italic = @embedFile("assets/LiberationSans-BoldItalic.ttf");

/// I file TrueType della famiglia `prose`, per `Style` (vedi `mono_fonts`).
pub const prose_fonts = [4][]const u8{ font_prose_regular, font_prose_bold, font_prose_italic, font_prose_bold_italic };

/// Famiglia tipografica: `mono` (Hack, per codice/testo, resa a griglia),
/// `sans` (Ubuntu-Light, proporzionale, per le tabelle — parità con ../viewer)
/// oppure `prose` (Liberation Sans, il testo del markdown; corpo per em).
pub const Family = enum { mono, sans, prose };

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn fromHex(comptime hex: []const u8) Rgb {
        return .{
            .r = parseHexByte(hex[1..3]),
            .g = parseHexByte(hex[3..5]),
            .b = parseHexByte(hex[5..7]),
        };
    }
};

fn parseHexByte(comptime s: []const u8) u8 {
    return std.fmt.parseInt(u8, s, 16) catch unreachable;
}

/// Glifo rasterizzato: copertura (alpha 0..255) di dimensione w*h, con offset dal
/// punto di penna e la baseline. bitmap è di proprietà della cache (allocatore gpa).
const Glyph = struct {
    w: i32,
    h: i32,
    xoff: i32,
    yoff: i32,
    /// Avanzamento orizzontale in pixel del glifo (per il layout proporzionale;
    /// con Hack coincide con `Raster.advance`).
    advance: i32,
    bitmap: []const u8,
};

const CacheKey = struct { style: Style, cp: u32 };

/// Rasterizzatore legato a una dimensione in pixel: risolve font, metriche e cache
/// dei glifi. Un'istanza per documento (una sola dimensione alla volta).
pub const Raster = struct {
    gpa: std.mem.Allocator,
    infos: [4]c.stbtt_fontinfo,
    scale: [4]f32,
    /// Metriche di riga in pixel (dalla faccia regular).
    ascent: i32,
    descent: i32,
    line_gap: i32,
    /// Avanzamento di cella monospazio in pixel (tutte le facce Hack coincidono).
    advance: i32,
    cache: std.AutoHashMapUnmanaged(CacheKey, Glyph),
    /// Fast-path ASCII: i codepoint < 128 (la quasi totalità del testo latino)
    /// saltano l'hash + il probe della hashmap e si risolvono con due indici.
    /// I glifi qui dentro sono posseduti dalla cache esattamente come quelli in
    /// `cache` (stesso allocatore, liberati da `deinit`), e vanno enumerati
    /// insieme a quelli (vedi `glyphIter`, usato da `buildAtlas`).
    ascii: [4][128]?Glyph,

    pub fn init(gpa: std.mem.Allocator, px_height: f32) !Raster {
        return initFamily(gpa, px_height, .mono);
    }

    pub fn initFamily(gpa: std.mem.Allocator, px_height: f32, family: Family) !Raster {
        const bytes: [4][]const u8 = switch (family) {
            .mono => .{ font_regular, font_bold, font_italic, font_bold_italic },
            // Sans: corsivi ripiegano su regular/bold (le tabelle non li usano).
            .sans => .{ font_sans_regular, font_sans_bold, font_sans_regular, font_sans_bold },
            .prose => prose_fonts,
        };
        var infos: [4]c.stbtt_fontinfo = undefined;
        var scale: [4]f32 = undefined;
        for (bytes, 0..) |data, i| {
            const p: [*c]const u8 = @ptrCast(data.ptr);
            const off = c.stbtt_GetFontOffsetForIndex(p, 0);
            if (c.stbtt_InitFont(&infos[i], p, off) == 0) return error.FontInit;
            // Sans (tabelle): scala per em, come egui/ab_glyph in ../viewer — così un
            // corpo di 13.5 rende identico a egui. Mono (codice/testo, resa a griglia):
            // scala per altezza-pixel (ascent−descent), storicamente usata dal layout.
            scale[i] = switch (family) {
                .sans, .prose => c.stbtt_ScaleForMappingEmToPixels(&infos[i], px_height),
                .mono => c.stbtt_ScaleForPixelHeight(&infos[i], px_height),
            };
        }

        var asc: c_int = 0;
        var desc: c_int = 0;
        var gap: c_int = 0;
        c.stbtt_GetFontVMetrics(&infos[0], &asc, &desc, &gap);

        var adv: c_int = 0;
        var lsb: c_int = 0;
        c.stbtt_GetCodepointHMetrics(&infos[0], 'M', &adv, &lsb);

        const s0 = scale[0];
        return .{
            .gpa = gpa,
            .infos = infos,
            .scale = scale,
            .ascent = @intFromFloat(@round(@as(f32, @floatFromInt(asc)) * s0)),
            .descent = @intFromFloat(@round(@as(f32, @floatFromInt(desc)) * s0)),
            .line_gap = @intFromFloat(@round(@as(f32, @floatFromInt(gap)) * s0)),
            .advance = @intFromFloat(@round(@as(f32, @floatFromInt(adv)) * s0)),
            .cache = .empty,
            .ascii = @splat(@splat(null)),
        };
    }

    pub fn deinit(self: *Raster) void {
        var it = self.cache.valueIterator();
        while (it.next()) |g| if (g.bitmap.len > 0) self.gpa.free(g.bitmap);
        self.cache.deinit(self.gpa);
        for (&self.ascii) |*face| {
            for (face) |*slot| {
                if (slot.*) |g| if (g.bitmap.len > 0) self.gpa.free(g.bitmap);
            }
        }
    }

    /// Altezza di riga (avanzamento verticale) in pixel.
    pub fn lineHeight(self: *const Raster) i32 {
        return self.ascent - self.descent + self.line_gap;
    }

    /// Il font della faccia `style` ha un glifo per `cp`? (Altrimenti stb disegna il
    /// .notdef, il "▯": l'UI preferisce saltare il carattere, es. le emoji nei titoli.)
    pub fn hasGlyph(self: *const Raster, style: Style, cp: u32) bool {
        if (cp < 128) return true;
        return c.stbtt_FindGlyphIndex(&self.infos[@backingInt(style)], @intCast(cp)) != 0;
    }

    pub fn getGlyph(self: *Raster, style: Style, cp: u32) !*const Glyph {
        const si = @backingInt(style);
        // ASCII: indice diretto, niente hashing (percorso caldo del layout).
        if (cp < 128) {
            if (self.ascii[si][cp]) |*g| return g;
        } else {
            if (self.cache.getPtr(.{ .style = style, .cp = cp })) |g| return g;
        }

        var w: c_int = 0;
        var h: c_int = 0;
        var xoff: c_int = 0;
        var yoff: c_int = 0;
        const bmp = c.stbtt_GetCodepointBitmap(&self.infos[si], 0, self.scale[si], @intCast(cp), &w, &h, &xoff, &yoff);
        // Glifo vuoto (spazio, .notdef senza pixel): copertura nulla in cache.
        const owned = if (bmp != null and w > 0 and h > 0) blk: {
            const n: usize = @intCast(w * h);
            const dup = try self.gpa.dupe(u8, bmp[0..n]);
            break :blk dup;
        } else &[_]u8{};
        errdefer if (owned.len > 0) self.gpa.free(owned);
        if (bmp != null) c.stbtt_FreeBitmap(bmp, null);

        // Avanzamento orizzontale del glifo (per il layout proporzionale).
        var adv: c_int = 0;
        var lsb: c_int = 0;
        c.stbtt_GetCodepointHMetrics(&self.infos[si], @intCast(cp), &adv, &lsb);
        const advance: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(adv)) * self.scale[si]));

        const g = Glyph{ .w = w, .h = h, .xoff = xoff, .yoff = yoff, .advance = advance, .bitmap = owned };
        if (cp < 128) {
            self.ascii[si][cp] = g;
            return &self.ascii[si][cp].?;
        }
        const key = CacheKey{ .style = style, .cp = cp };
        try self.cache.put(self.gpa, key, g);
        return self.cache.getPtr(key).?;
    }

    /// Enumera TUTTI i glifi in cache: prima il fast-path ASCII, poi la hashmap.
    /// Il percorso GPU (`buildAtlas`) deve vedere entrambi, altrimenti l'atlante
    /// perderebbe proprio i caratteri più usati.
    pub fn glyphIter(self: *const Raster) CacheIter {
        return .{ .raster = self, .map_it = self.cache.iterator() };
    }

    pub const CacheIter = struct {
        raster: *const Raster,
        si: usize = 0,
        cp: u32 = 0,
        map_it: std.AutoHashMapUnmanaged(CacheKey, Glyph).Iterator,

        pub const Entry = struct { key: CacheKey, glyph: *const Glyph };

        pub fn next(self: *CacheIter) ?Entry {
            while (self.si < 4) {
                while (self.cp < 128) {
                    const cp = self.cp;
                    self.cp += 1;
                    if (self.raster.ascii[self.si][cp]) |*g| {
                        return .{ .key = .{ .style = @fromBackingInt(@intCast(@as(u2, @intCast(self.si)))), .cp = cp }, .glyph = g };
                    }
                }
                self.si += 1;
                self.cp = 0;
            }
            if (self.map_it.next()) |e| return .{ .key = e.key_ptr.*, .glyph = e.value_ptr };
            return null;
        }
    };

    /// Disegna un codepoint dentro il buffer RGBA32 (buf_w*buf_h*4) fondendo il
    /// colore sopra lo sfondo esistente secondo la copertura del glifo (lascia
    /// intatto il canale alpha). pen_x è il bordo sinistro della cella,
    /// baseline_y la baseline. Non avanza la penna: in modalità monospazio il
    /// chiamante usa `advance` per la griglia.
    pub fn drawCodepoint(
        self: *Raster,
        buf: []u8,
        buf_w: i32,
        buf_h: i32,
        pen_x: i32,
        baseline_y: i32,
        style: Style,
        cp: u32,
        color: Rgb,
    ) !void {
        const g = try self.getGlyph(style, cp);
        if (g.bitmap.len == 0) return;
        const gx0 = pen_x + g.xoff;
        const gy0 = baseline_y + g.yoff;
        var gy: i32 = 0;
        while (gy < g.h) : (gy += 1) {
            const py = gy0 + gy;
            if (py < 0 or py >= buf_h) continue;
            var gx: i32 = 0;
            while (gx < g.w) : (gx += 1) {
                const px = gx0 + gx;
                if (px < 0 or px >= buf_w) continue;
                const cov = g.bitmap[@intCast(gy * g.w + gx)];
                if (cov == 0) continue;
                const idx: usize = @intCast((py * buf_w + px) * 4);
                blend(buf[idx .. idx + 3], color, cov);
            }
        }
    }
};

/// Cache dei rasterizzatori, chiave (famiglia, corpo in px): senza di essa ogni
/// impaginazione rifà `Raster.initFamily` — quattro `stbtt_InitFont` e, peggio,
/// la perdita completa della cache dei glifi già rasterizzati, che va così
/// ricostruita da zero a ogni scroll/zoom/cambio file.
///
/// NON è thread-safe: nel viewer vive dentro `GuiAppState` ed è usata SOLO dal
/// render worker (`rasterizeText` e la pittura per viewport girano entrambe lì).
/// I `Raster` sono allocati sull'heap e mai sfrattati: il puntatore restituito
/// resta valido per tutta la vita della cache, così i layout ritenuti possono
/// tenerlo senza possederlo. Le dimensioni distinte sono poche (i passi di zoom),
/// quindi la crescita è limitata.
pub const RasterCache = struct {
    const Entry = struct { family: Family, px: f32, raster: *Raster };

    entries: std.ArrayList(Entry) = .empty,

    /// Rasterizzatore per (famiglia, corpo): riusa quello in cache o lo crea.
    /// Il chiamante NON possiede il puntatore.
    pub fn get(self: *RasterCache, gpa: std.mem.Allocator, px_height: f32, family: Family) !*Raster {
        for (self.entries.items) |e| {
            if (e.family == family and e.px == px_height) return e.raster;
        }
        const r = try gpa.create(Raster);
        errdefer gpa.destroy(r);
        r.* = try Raster.initFamily(gpa, px_height, family);
        errdefer r.deinit();
        try self.entries.append(gpa, .{ .family = family, .px = px_height, .raster = r });
        return r;
    }

    pub fn deinit(self: *RasterCache, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| {
            e.raster.deinit();
            gpa.destroy(e.raster);
        }
        self.entries.deinit(gpa);
    }
};

/// Posizione e metriche di un glifo dentro l'atlante (coordinate in pixel).
pub const AtlasGlyph = struct {
    ax: u32,
    ay: u32,
    w: u32,
    h: u32,
    xoff: i32,
    yoff: i32,
};

/// Atlante di glifi a canale singolo (copertura): tutti i glifi rasterizzati
/// impacchettati in una bitmap, per il percorso GPU (una texture, un quad per
/// glifo). Costruito dai glifi già in cache nel `Raster`.
pub const Atlas = struct {
    gpa: std.mem.Allocator,
    pixels: []u8, // copertura 0..255, w*h
    w: usize,
    h: usize,
    map: std.AutoHashMapUnmanaged(CacheKey, AtlasGlyph),

    pub fn deinit(self: *Atlas) void {
        self.gpa.free(self.pixels);
        self.map.deinit(self.gpa);
    }

    pub fn get(self: *const Atlas, style: Style, cp: u32) ?AtlasGlyph {
        return self.map.get(.{ .style = style, .cp = cp });
    }
};

/// Impacchetta tutti i glifi attualmente in cache nel `Raster` in un atlante
/// (packer a scaffali). Larghezza fissa, altezza cresce con gli scaffali.
pub fn buildAtlas(raster: *Raster) !Atlas {
    const gpa = raster.gpa;
    const atlas_w: usize = 1024;
    const pad: usize = 1;

    var map: std.AutoHashMapUnmanaged(CacheKey, AtlasGlyph) = .empty;
    errdefer map.deinit(gpa);

    // Passo 1: posizioni a scaffali, calcola l'altezza necessaria.
    var x: usize = pad;
    var y: usize = pad;
    var shelf_h: usize = 0;
    var it = raster.glyphIter();
    while (it.next()) |e| {
        const g = e.glyph.*;
        const gw: usize = @intCast(@max(g.w, 0));
        const gh: usize = @intCast(@max(g.h, 0));
        if (g.bitmap.len == 0 or gw == 0 or gh == 0) {
            try map.put(gpa, e.key, .{ .ax = 0, .ay = 0, .w = 0, .h = 0, .xoff = g.xoff, .yoff = g.yoff });
            continue;
        }
        if (x + gw + pad > atlas_w) {
            x = pad;
            y += shelf_h + pad;
            shelf_h = 0;
        }
        try map.put(gpa, e.key, .{
            .ax = @intCast(x),
            .ay = @intCast(y),
            .w = @intCast(gw),
            .h = @intCast(gh),
            .xoff = g.xoff,
            .yoff = g.yoff,
        });
        x += gw + pad;
        shelf_h = @max(shelf_h, gh);
    }
    const atlas_h: usize = y + shelf_h + pad;

    const pixels = try gpa.alloc(u8, atlas_w * atlas_h);
    errdefer gpa.free(pixels);
    @memset(pixels, 0);

    // Passo 2: copia le coperture dei glifi nelle posizioni assegnate.
    var it2 = raster.glyphIter();
    while (it2.next()) |e| {
        const g = e.glyph.*;
        if (g.bitmap.len == 0) continue;
        const ag = map.get(e.key).?;
        const gw: usize = ag.w;
        const gh: usize = ag.h;
        var row: usize = 0;
        while (row < gh) : (row += 1) {
            const src = g.bitmap[row * gw .. row * gw + gw];
            const dst_off = (ag.ay + row) * atlas_w + ag.ax;
            @memcpy(pixels[dst_off .. dst_off + gw], src);
        }
    }

    return .{ .gpa = gpa, .pixels = pixels, .w = atlas_w, .h = atlas_h, .map = map };
}

// Blending gamma-corretto (in luce lineare) per una resa tipografica. Fondere la
// copertura del glifo direttamente in sRGB (come faceva la vecchia `blend`) rende
// i bordi troppo scuri/frastagliati su fondo scuro; convertendo in lineare, fondendo
// e riconvertendo in sRGB le sfumature dell'antialiasing hanno il peso corretto.
// Le LUT vengono da zicro.paint (servizio condiviso): niente copie locali.

const srgb_to_linear = paint.srgb_byte_to_linear;
const linearToSrgb = paint.linearToSrgbByte;
const smooth_cov = paint.smooth_coverage_lut;

/// out = srgb(lin(out)*(1-a) + lin(color)*a), con a = smoothing(cov/255), per canale.
/// Pubblica: il percorso viewport di text_render fonde i glifi direttamente nel
/// buffer RGBA della finestra con la stessa matematica del percorso RGB.
pub fn blend(dst: []u8, color: Rgb, cov: u8) void {
    if (cov == 255) {
        dst[0] = color.r;
        dst[1] = color.g;
        dst[2] = color.b;
        return;
    }
    const a: f32 = smooth_cov[cov];
    const ia: f32 = 1.0 - a;
    const cr = [3]u8{ color.r, color.g, color.b };
    inline for (0..3) |ch| {
        const out = srgb_to_linear[dst[ch]] * ia + srgb_to_linear[cr[ch]] * a;
        dst[ch] = linearToSrgb(out);
    }
}

/// Tabella per-run da 1 KiB (in stack, L1-hot) per fondere un colore fisso
/// (`fg`) su uno sfondo uniforme (`bg`): trasforma i 3 float+LUT per pixel del
/// loop interno dei glifi in una singola lettura `px[cov]` ogni volta che il
/// pixel di destinazione è ancora `bg_word` (~99,9% dei pixel).
pub const RunLut = struct {
    bg_word: u32,
    px: [256]u32,

    pub fn init(bg_rgb: Rgb, fg_rgb: Rgb, opaque_bg: bool) RunLut {
        return initWithKey(bg_rgb, bg_rgb, fg_rgb, opaque_bg);
    }

    /// Come `init`, ma distingue la parola sentinella dello sfondo (`key_rgb`,
    /// tipicamente la key di trasparenza `#080810` con alpha 0) dal colore di
    /// fusione per l'anti-aliasing (`blend_bg`): così nel tema chiaro i bordi dei
    /// glifi si fondono contro il vetro chiaro invece che contro `#080810`.
    pub fn initGlass(key_rgb: Rgb, blend_bg: Rgb, fg_rgb: Rgb) RunLut {
        return initWithKey(key_rgb, blend_bg, fg_rgb, false);
    }

    fn initWithKey(key_rgb: Rgb, blend_bg: Rgb, fg_rgb: Rgb, opaque_bg: bool) RunLut {
        const bg_a: u32 = if (opaque_bg) 0xFF else 0;
        const bg_w: u32 = @as(u32, key_rgb.r) | (@as(u32, key_rgb.g) << 8) | (@as(u32, key_rgb.b) << 16) | (bg_a << 24);
        var out: RunLut = .{ .bg_word = bg_w, .px = undefined };
        out.px[0] = bg_w;
        const bg_lin = [3]f32{ srgb_to_linear[blend_bg.r], srgb_to_linear[blend_bg.g], srgb_to_linear[blend_bg.b] };
        const fg_lin = [3]f32{ srgb_to_linear[fg_rgb.r], srgb_to_linear[fg_rgb.g], srgb_to_linear[fg_rgb.b] };
        var cov: usize = 1;
        while (cov < 255) : (cov += 1) {
            const a: f32 = smooth_cov[cov];
            const ia: f32 = 1.0 - a;
            const r = linearToSrgb(bg_lin[0] * ia + fg_lin[0] * a);
            const g = linearToSrgb(bg_lin[1] * ia + fg_lin[1] * a);
            const b = linearToSrgb(bg_lin[2] * ia + fg_lin[2] * a);
            const alpha: u32 = if (opaque_bg or !(r == key_rgb.r and g == key_rgb.g and b == key_rgb.b)) 0xFF else 0;
            out.px[cov] = @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | (alpha << 24);
        }
        const fg_a: u32 = if (opaque_bg or !(fg_rgb.r == key_rgb.r and fg_rgb.g == key_rgb.g and fg_rgb.b == key_rgb.b)) 0xFF else 0;
        out.px[255] = @as(u32, fg_rgb.r) | (@as(u32, fg_rgb.g) << 8) | (@as(u32, fg_rgb.b) << 16) | (fg_a << 24);
        return out;
    }
};
