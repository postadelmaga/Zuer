const std = @import("std");
const decoder = @import("decoder");
const Face = decoder.Face;
const Decoded = decoder.Decoded;

pub fn decode(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    if (hasExtension(filename, ".stl")) {
        return decodeStl(bytes, filename, allocator);
    }
    if (hasExtension(filename, ".ply") or looksLikePly(bytes)) {
        return decodePly(bytes, filename, allocator);
    }
    return decodeObj(bytes, filename, allocator);
}

fn looksLikePly(bytes: []const u8) bool {
    if (bytes.len < 16) return false;
    if (!(std.mem.startsWith(u8, bytes, "ply\n") or std.mem.startsWith(u8, bytes, "ply\r\n"))) return false;
    return std.mem.indexOf(u8, bytes[0..@min(bytes.len, 256)], "format ") != null;
}

fn hasExtension(filename: []const u8, comptime ext: []const u8) bool {
    if (filename.len < ext.len) return false;
    const tail = filename[filename.len - ext.len ..];
    for (tail, ext) |a, b| {
        if (std.ascii.toLower(a) != b) return false;
    }
    return true;
}

/// Chiude un decode: le due liste diventano le slice di `mesh` (che arriva con nome e
/// misure già a posto), e i conteggi si prendono dalle slice. Se manca la memoria per
/// restringere una lista si libera tutto e si ritorna un errore: mai una mesh che
/// dichiara N vertici con la slice vuota (chi la disegna indicizza senza controllare).
fn finishMesh(allocator: std.mem.Allocator, vertices: *std.ArrayList([3]f32), faces: *std.ArrayList(Face), mesh: decoder.MeshData) Decoded {
    var out = mesh;
    out.vertices = vertices.toOwnedSlice(allocator) catch {
        vertices.deinit(allocator);
        faces.deinit(allocator);
        allocator.free(out.name);
        return .{ .err = "" };
    };
    out.faces = faces.toOwnedSlice(allocator) catch {
        allocator.free(out.vertices);
        faces.deinit(allocator);
        allocator.free(out.name);
        return .{ .err = "" };
    };
    out.num_vertices = out.vertices.len;
    out.num_faces = out.faces.len;
    return .{ .mesh = out };
}

fn decodeObj(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    defer allocator.free(bytes);

    var vertices = std.ArrayList([3]f32).empty;
    errdefer vertices.deinit(allocator);

    var faces = std.ArrayList(Face).empty;
    errdefer faces.deinit(allocator);

    var bbox_min = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var bbox_max = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };

    // Buffer degli indici della faccia corrente: vive FUORI dal loop e viene
    // solo svuotato a ogni "f" (clearRetainingCapacity), altrimenti sarebbe una
    // coppia alloc+free per OGNI faccia dell'OBJ (milioni su mesh dense).
    var v_indices = std.ArrayList(usize).empty;
    defer v_indices.deinit(allocator);

    var line_it = std.mem.splitScalar(u8, bytes, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var token_it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const prefix = token_it.next() orelse continue;

        if (std.mem.eql(u8, prefix, "v")) {
            const x_str = token_it.next() orelse continue;
            const y_str = token_it.next() orelse continue;
            const z_str = token_it.next() orelse continue;

            // `parseFloat` accetta "nan" e "inf": vedi `decoder.finiteOrZero`.
            const x = decoder.finiteOrZero(std.fmt.parseFloat(f32, x_str) catch continue);
            const y = decoder.finiteOrZero(std.fmt.parseFloat(f32, y_str) catch continue);
            const z = decoder.finiteOrZero(std.fmt.parseFloat(f32, z_str) catch continue);

            vertices.append(allocator, .{ x, y, z }) catch continue;

            bbox_min[0] = @min(bbox_min[0], x);
            bbox_min[1] = @min(bbox_min[1], y);
            bbox_min[2] = @min(bbox_min[2], z);

            bbox_max[0] = @max(bbox_max[0], x);
            bbox_max[1] = @max(bbox_max[1], y);
            bbox_max[2] = @max(bbox_max[2], z);
        } else if (std.mem.eql(u8, prefix, "vn")) {
            // Le normali per-vertice non vengono materializzate qui (le ricostruisce
            // `loader.stageToGpu` sull'intera geometria): `normals` resta vuoto.
            continue;
        } else if (std.mem.eql(u8, prefix, "f")) {
            v_indices.clearRetainingCapacity();

            while (token_it.next()) |token| {
                var part_it = std.mem.splitScalar(u8, token, '/');
                const idx_str = part_it.next() orelse continue;
                const idx = std.fmt.parseInt(isize, idx_str, 10) catch continue;

                // Indice 1-based; negativo = relativo alla fine della lista.
                // 0 o fuori range (es. "f -10" prima di 10 vertici) → token
                // scartato: un OBJ corrotto non deve far crashare il parser.
                if (idx == 0) continue;
                const rel: isize = if (idx > 0)
                    idx - 1
                else
                    @as(isize, @intCast(vertices.items.len)) + idx;
                if (rel < 0) continue;
                const u_idx: usize = @intCast(rel);

                v_indices.append(allocator, u_idx) catch {};
            }

            if (v_indices.items.len >= 3) {
                var i: usize = 1;
                while (i < v_indices.items.len - 1) : (i += 1) {
                    faces.append(allocator, .{
                        .v1 = v_indices.items[0],
                        .v2 = v_indices.items[i],
                        .v3 = v_indices.items[i + 1],
                    }) catch {};
                }
            }
        }
    }

    // Mai un letterale: `MeshData.deinit` libera il nome. Senza memoria resta vuoto.
    const name = allocator.dupe(u8, filename) catch "";

    var center = [3]f32{ 0, 0, 0 };
    if (vertices.items.len > 0) {
        center[0] = (bbox_min[0] + bbox_max[0]) / 2.0;
        center[1] = (bbox_min[1] + bbox_max[1]) / 2.0;
        center[2] = (bbox_min[2] + bbox_max[2]) / 2.0;
    } else {
        bbox_min = .{ 0, 0, 0 };
        bbox_max = .{ 0, 0, 0 };
    }

    return finishMesh(allocator, &vertices, &faces, .{
        .num_vertices = 0,
        .num_faces = 0,
        .num_normals = 0,
        .bbox_min = bbox_min,
        .bbox_max = bbox_max,
        .center = center,
        .name = name,
        .vertices = &.{},
        .faces = &.{},
    });
}

/// STL binario e ASCII. La discriminazione è per coerenza di dimensione
/// (84 + n*50 ≈ len, con tolleranza per il padding), non per l'header
/// "solid": gli STL binari possono legittimamente iniziare con quel testo.
fn decodeStl(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    defer allocator.free(bytes);

    var vertices = std.ArrayList([3]f32).empty;
    errdefer vertices.deinit(allocator);
    var faces = std.ArrayList(Face).empty;
    errdefer faces.deinit(allocator);

    var bbox_min = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var bbox_max = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };

    var is_binary = false;
    if (bytes.len >= 84) {
        const tri_count = std.mem.readInt(u32, bytes[80..84], .little);
        const exact = 84 + @as(u64, tri_count) * 50;
        // Alcuni exporter CAD accodano padding dopo l'ultimo triangolo:
        // si tollera fino a 1 KiB oltre la dimensione dichiarata.
        is_binary = tri_count > 0 and exact <= bytes.len and bytes.len - exact <= 1024;
    }

    if (is_binary) {
        const tri_count = std.mem.readInt(u32, bytes[80..84], .little);
        // Conteggio triangoli noto dall'header: prealloca in un colpo solo invece
        // di pagare ~log2(N) riallocazioni+copie sui modelli CAD grandi.
        if (std.math.mul(usize, tri_count, 3)) |v_total| {
            vertices.ensureTotalCapacityPrecise(allocator, v_total) catch {};
        } else |_| {}
        faces.ensureTotalCapacityPrecise(allocator, tri_count) catch {};
        var i: usize = 0;
        while (i < tri_count) : (i += 1) {
            // 12 byte di normale, poi 3 vertici da 12 byte, poi 2 byte di attributi
            const tri = bytes[84 + i * 50 ..][0..50];
            var v: usize = 0;
            while (v < 3) : (v += 1) {
                const off = 12 + v * 12;
                const x = decoder.finiteOrZero(@bitCast(std.mem.readInt(u32, tri[off..][0..4], .little)));
                const y = decoder.finiteOrZero(@bitCast(std.mem.readInt(u32, tri[off + 4 ..][0..4], .little)));
                const z = decoder.finiteOrZero(@bitCast(std.mem.readInt(u32, tri[off + 8 ..][0..4], .little)));
                vertices.append(allocator, .{ x, y, z }) catch break;
                bbox_min = .{ @min(bbox_min[0], x), @min(bbox_min[1], y), @min(bbox_min[2], z) };
                bbox_max = .{ @max(bbox_max[0], x), @max(bbox_max[1], y), @max(bbox_max[2], z) };
            }
            const base = vertices.items.len;
            if (base >= 3) {
                faces.append(allocator, .{ .v1 = base - 3, .v2 = base - 2, .v3 = base - 1 }) catch {};
            }
        }
    } else {
        // ASCII: ogni "vertex x y z" accumula; ogni 3 vertici chiude un triangolo.
        var pending: usize = 0;
        var line_it = std.mem.splitScalar(u8, bytes, '\n');
        while (line_it.next()) |line| {
            var token_it = std.mem.tokenizeAny(u8, line, " \t\r");
            const prefix = token_it.next() orelse continue;
            if (std.mem.eql(u8, prefix, "facet")) {
                continue;
            } else if (std.mem.eql(u8, prefix, "vertex")) {
                const x = decoder.finiteOrZero(std.fmt.parseFloat(f32, token_it.next() orelse continue) catch continue);
                const y = decoder.finiteOrZero(std.fmt.parseFloat(f32, token_it.next() orelse continue) catch continue);
                const z = decoder.finiteOrZero(std.fmt.parseFloat(f32, token_it.next() orelse continue) catch continue);
                vertices.append(allocator, .{ x, y, z }) catch continue;
                bbox_min = .{ @min(bbox_min[0], x), @min(bbox_min[1], y), @min(bbox_min[2], z) };
                bbox_max = .{ @max(bbox_max[0], x), @max(bbox_max[1], y), @max(bbox_max[2], z) };
                pending += 1;
                if (pending == 3) {
                    pending = 0;
                    const base = vertices.items.len;
                    faces.append(allocator, .{ .v1 = base - 3, .v2 = base - 2, .v3 = base - 1 }) catch {};
                }
            }
        }
        if (vertices.items.len == 0) {
            vertices.deinit(allocator);
            faces.deinit(allocator);
            const msg = allocator.dupe(u8, decoder.tr(.{
                .it = "STL non valido: nessun triangolo trovato.",
                .en = "Invalid STL: no triangles found.",
            })) catch "";
            return .{ .err = msg };
        }
    }

    // Mai un letterale: `MeshData.deinit` libera il nome. Senza memoria resta vuoto.
    const name = allocator.dupe(u8, filename) catch "";

    var center = [3]f32{ 0, 0, 0 };
    if (vertices.items.len > 0) {
        center = .{
            (bbox_min[0] + bbox_max[0]) / 2.0,
            (bbox_min[1] + bbox_max[1]) / 2.0,
            (bbox_min[2] + bbox_max[2]) / 2.0,
        };
    } else {
        bbox_min = .{ 0, 0, 0 };
        bbox_max = .{ 0, 0, 0 };
    }

    return finishMesh(allocator, &vertices, &faces, .{
        .num_vertices = 0,
        .num_faces = 0,
        .num_normals = 0,
        .bbox_min = bbox_min,
        .bbox_max = bbox_max,
        .center = center,
        .name = name,
        .vertices = &.{},
        .faces = &.{},
    });
}

// ── PLY (Stanford Triangle Format: ASCII e binary LE/BE) ────────────────────

const PlyScalar = enum {
    i8,
    u8,
    i16,
    u16,
    i32,
    u32,
    f32,
    f64,

    fn parse(s: []const u8) ?PlyScalar {
        if (std.mem.eql(u8, s, "char") or std.mem.eql(u8, s, "int8")) return .i8;
        if (std.mem.eql(u8, s, "uchar") or std.mem.eql(u8, s, "uint8")) return .u8;
        if (std.mem.eql(u8, s, "short") or std.mem.eql(u8, s, "int16")) return .i16;
        if (std.mem.eql(u8, s, "ushort") or std.mem.eql(u8, s, "uint16")) return .u16;
        if (std.mem.eql(u8, s, "int") or std.mem.eql(u8, s, "int32")) return .i32;
        if (std.mem.eql(u8, s, "uint") or std.mem.eql(u8, s, "uint32")) return .u32;
        if (std.mem.eql(u8, s, "float") or std.mem.eql(u8, s, "float32")) return .f32;
        if (std.mem.eql(u8, s, "double") or std.mem.eql(u8, s, "float64")) return .f64;
        return null;
    }

    fn size(self: PlyScalar) usize {
        return switch (self) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .i32, .u32, .f32 => 4,
            .f64 => 8,
        };
    }

    fn readFloat(self: PlyScalar, data: []const u8, endian: std.builtin.Endian) f32 {
        return switch (self) {
            .f32 => decoder.finiteOrZero(@bitCast(std.mem.readInt(u32, data[0..4], endian))),
            .f64 => decoder.finiteOrZero(@floatCast(@as(f64, @bitCast(std.mem.readInt(u64, data[0..8], endian))))),
            .i8 => @floatFromInt(@as(i8, @bitCast(data[0]))),
            .u8 => @floatFromInt(data[0]),
            .i16 => @floatFromInt(std.mem.readInt(i16, data[0..2], endian)),
            .u16 => @floatFromInt(std.mem.readInt(u16, data[0..2], endian)),
            .i32 => @floatFromInt(std.mem.readInt(i32, data[0..4], endian)),
            .u32 => @floatFromInt(std.mem.readInt(u32, data[0..4], endian)),
        };
    }

    fn readUsize(self: PlyScalar, data: []const u8, endian: std.builtin.Endian) ?usize {
        return switch (self) {
            .u8 => data[0],
            .i8 => std.math.cast(usize, @as(i8, @bitCast(data[0]))),
            .u16 => std.mem.readInt(u16, data[0..2], endian),
            .i16 => std.math.cast(usize, std.mem.readInt(i16, data[0..2], endian)),
            .u32 => std.math.cast(usize, std.mem.readInt(u32, data[0..4], endian)),
            .i32 => std.math.cast(usize, std.mem.readInt(i32, data[0..4], endian)),
            .f32, .f64 => null,
        };
    }
};

const PlyFormat = enum { ascii, binary_le, binary_be };

const PlyProp = union(enum) {
    scalar: struct { ty: PlyScalar, name: []const u8 },
    list: struct { count_ty: PlyScalar, item_ty: PlyScalar, name: []const u8 },
};

const PlyElementKind = enum { vertex, face, other };

const PlyElement = struct {
    kind: PlyElementKind,
    count: usize,
    props: std.ArrayList(PlyProp) = .empty,

    /// Minimo numero di byte consumati nel corpo binario da un singolo record
    /// di questo elemento (0 se non ha proprietà). Serve a limitare ogni ciclo
    /// binario ai byte effettivamente presenti nel file.
    fn minRecordBytes(self: *const PlyElement) usize {
        var total: usize = 0;
        for (self.props.items) |p| {
            total += switch (p) {
                .scalar => |s| s.ty.size(),
                .list => |l| l.count_ty.size(),
            };
        }
        return total;
    }
};

const max_ply_vertices: usize = 20_000_000;
const max_ply_faces: usize = 40_000_000;
const max_ply_props: usize = 1024;

fn decodePly(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) Decoded {
    defer allocator.free(bytes);
    return decodePlyInner(bytes, filename, allocator) catch |err| switch (err) {
        error.OutOfMemory => decoder.pluginError(allocator, .{
            .it = "Memoria esaurita durante la lettura del PLY.",
            .en = "Out of memory while reading the PLY.",
        }, .{}),
    };
}

fn decodePlyInner(bytes: []const u8, filename: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!Decoded {
    var fmt_opt: ?PlyFormat = null;
    var elements: [16]PlyElement = undefined;
    var elem_len: usize = 0;
    defer {
        for (elements[0..elem_len]) |*el| el.props.deinit(allocator);
    }

    // 1) Parsing dell'header testuale fino a `end_header`.
    var pos: usize = 0;
    var found_end = false;
    var first_line = true;
    while (pos < bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
        const line = std.mem.trim(u8, bytes[pos..nl], " \t\r");
        pos = if (nl < bytes.len) nl + 1 else bytes.len;
        if (first_line) {
            first_line = false;
            if (!std.mem.eql(u8, line, "ply")) {
                return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: header 'ply' assente.",
                    .en = "Invalid PLY: missing 'ply' header.",
                }, .{});
            }
            continue;
        }
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "end_header")) {
            found_end = true;
            break;
        }
        var tok = std.mem.tokenizeAny(u8, line, " \t");
        const kw = tok.next() orelse continue;
        if (std.mem.eql(u8, kw, "comment") or std.mem.eql(u8, kw, "obj_info")) {
            continue;
        } else if (std.mem.eql(u8, kw, "format")) {
            const f = tok.next() orelse return decoder.pluginError(allocator, .{ .it = "PLY non valido: formato mancante.", .en = "Invalid PLY: missing format." }, .{});
            if (std.mem.eql(u8, f, "ascii")) fmt_opt = .ascii else if (std.mem.eql(u8, f, "binary_little_endian")) fmt_opt = .binary_le else if (std.mem.eql(u8, f, "binary_big_endian")) fmt_opt = .binary_be else return decoder.pluginError(allocator, .{ .it = "PLY non valido: formato sconosciuto.", .en = "Invalid PLY: unknown format." }, .{});
        } else if (std.mem.eql(u8, kw, "element")) {
            if (elem_len >= elements.len) return decoder.pluginError(allocator, .{
                .it = "PLY non supportato: troppi elementi.",
                .en = "Unsupported PLY: too many elements.",
            }, .{});
            const ename = tok.next() orelse return decoder.pluginError(allocator, .{
                .it = "PLY non valido: nome elemento assente.",
                .en = "Invalid PLY: missing element name.",
            }, .{});
            const cstr = tok.next() orelse return decoder.pluginError(allocator, .{
                .it = "PLY non valido: conteggio elemento assente.",
                .en = "Invalid PLY: missing element count.",
            }, .{});
            const cnt = std.fmt.parseInt(usize, cstr, 10) catch return decoder.pluginError(allocator, .{
                .it = "PLY non valido: conteggio elemento errato.",
                .en = "Invalid PLY: wrong element count.",
            }, .{});
            const kind: PlyElementKind = if (std.mem.eql(u8, ename, "vertex"))
                .vertex
            else if (std.mem.eql(u8, ename, "face"))
                .face
            else
                .other;
            if ((kind == .vertex and cnt > max_ply_vertices) or (kind == .face and cnt > max_ply_faces)) {
                return decoder.pluginError(allocator, .{ .it = "PLY troppo grande.", .en = "PLY too large." }, .{});
            }
            elements[elem_len] = .{ .kind = kind, .count = cnt };
            elem_len += 1;
        } else if (std.mem.eql(u8, kw, "property")) {
            if (elem_len == 0) return decoder.pluginError(allocator, .{
                .it = "PLY non valido: proprietà fuori da un elemento.",
                .en = "Invalid PLY: property outside an element.",
            }, .{});
            const el = &elements[elem_len - 1];
            if (el.props.items.len >= max_ply_props) {
                return decoder.pluginError(allocator, .{
                    .it = "PLY non supportato: troppe proprietà in un elemento.",
                    .en = "Unsupported PLY: too many properties in an element.",
                }, .{});
            }
            const t1 = tok.next() orelse return decoder.pluginError(allocator, .{
                .it = "PLY non valido: tipo proprietà mancante.",
                .en = "Invalid PLY: missing property type.",
            }, .{});
            if (std.mem.eql(u8, t1, "list")) {
                const ct_s = tok.next() orelse return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: tipo conteggio lista mancante.",
                    .en = "Invalid PLY: missing list count type.",
                }, .{});
                const it_s = tok.next() orelse return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: tipo elemento lista mancante.",
                    .en = "Invalid PLY: missing list item type.",
                }, .{});
                const ct = PlyScalar.parse(ct_s) orelse return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: tipo scalare lista sconosciuto.",
                    .en = "Invalid PLY: unknown list count type.",
                }, .{});
                const it = PlyScalar.parse(it_s) orelse return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: tipo elemento lista sconosciuto.",
                    .en = "Invalid PLY: unknown list item type.",
                }, .{});
                const pname = tok.next() orelse "";
                try el.props.append(allocator, .{ .list = .{ .count_ty = ct, .item_ty = it, .name = pname } });
            } else {
                const ty = PlyScalar.parse(t1) orelse return decoder.pluginError(allocator, .{
                    .it = "PLY non valido: tipo proprietà sconosciuto.",
                    .en = "Invalid PLY: unknown property type.",
                }, .{});
                const pname = tok.next() orelse "";
                try el.props.append(allocator, .{ .scalar = .{ .ty = ty, .name = pname } });
            }
        }
    }
    const fmt = fmt_opt orelse return decoder.pluginError(allocator, .{
        .it = "PLY non valido: formato mancante o sconosciuto.",
        .en = "Invalid PLY: missing or unknown format.",
    }, .{});
    if (!found_end) return decoder.pluginError(allocator, .{
        .it = "PLY non valido: 'end_header' assente.",
        .en = "Invalid PLY: missing 'end_header'.",
    }, .{});

    var vertices: std.ArrayList([3]f32) = .empty;
    errdefer vertices.deinit(allocator);
    var faces: std.ArrayList(Face) = .empty;
    errdefer faces.deinit(allocator);
    var bbox_min = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var bbox_max = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };

    const body = bytes[pos..];
    if (fmt == .ascii) {
        var line_it = std.mem.splitScalar(u8, body, '\n');
        var poly: std.ArrayList(usize) = .empty;
        defer poly.deinit(allocator);

        for (elements[0..elem_len]) |el| {
            switch (el.kind) {
                .vertex => {
                    var x_idx: ?usize = null;
                    var y_idx: ?usize = null;
                    var z_idx: ?usize = null;
                    for (el.props.items, 0..) |p, pi| {
                        if (p == .scalar) {
                            if (std.mem.eql(u8, p.scalar.name, "x")) x_idx = pi else if (std.mem.eql(u8, p.scalar.name, "y")) y_idx = pi else if (std.mem.eql(u8, p.scalar.name, "z")) z_idx = pi;
                        }
                    }
                    const xi = x_idx orelse 0;
                    const yi = y_idx orelse 1;
                    const zi = z_idx orelse 2;
                    // Stima conservativa sulla capacità (almeno 5 byte per riga ASCII).
                    try vertices.ensureUnusedCapacity(allocator, @min(el.count, body.len / 5 + 1));
                    var i: usize = 0;
                    while (i < el.count) : (i += 1) {
                        const raw = line_it.next() orelse break;
                        var tok = std.mem.tokenizeAny(u8, raw, " \t\r");
                        var x: f32 = 0;
                        var y: f32 = 0;
                        var z: f32 = 0;
                        var got_x = false;
                        var got_y = false;
                        var got_z = false;
                        var col: usize = 0;
                        const max_col = @max(xi, @max(yi, zi));
                        while (tok.next()) |v| : (col += 1) {
                            if (col == xi) {
                                x = decoder.finiteOrZero(std.fmt.parseFloat(f32, v) catch 0);
                                got_x = true;
                            }
                            if (col == yi) {
                                y = decoder.finiteOrZero(std.fmt.parseFloat(f32, v) catch 0);
                                got_y = true;
                            }
                            if (col == zi) {
                                z = decoder.finiteOrZero(std.fmt.parseFloat(f32, v) catch 0);
                                got_z = true;
                            }
                            if (col >= max_col) break;
                        }
                        if (!got_x or !got_y or !got_z) continue;
                        try vertices.append(allocator, .{ x, y, z });
                        bbox_min = .{ @min(bbox_min[0], x), @min(bbox_min[1], y), @min(bbox_min[2], z) };
                        bbox_max = .{ @max(bbox_max[0], x), @max(bbox_max[1], y), @max(bbox_max[2], z) };
                    }
                },
                .face => {
                    var i: usize = 0;
                    while (i < el.count) : (i += 1) {
                        const raw = line_it.next() orelse break;
                        var tok = std.mem.tokenizeAny(u8, raw, " \t\r");
                        const n_str = tok.next() orelse continue;
                        const n = std.fmt.parseInt(usize, n_str, 10) catch continue;
                        if (n < 3 or n > 64) continue;
                        poly.clearRetainingCapacity();
                        var valid = true;
                        for (0..n) |_| {
                            const idx = std.fmt.parseInt(usize, tok.next() orelse {
                                valid = false;
                                break;
                            }, 10) catch {
                                valid = false;
                                break;
                            };
                            if (idx >= vertices.items.len) {
                                valid = false;
                                break;
                            }
                            try poly.append(allocator, idx);
                        }
                        if (!valid or poly.items.len < 3) continue;
                        var k: usize = 1;
                        while (k + 1 < poly.items.len) : (k += 1) {
                            try faces.append(allocator, .{ .v1 = poly.items[0], .v2 = poly.items[k], .v3 = poly.items[k + 1] });
                        }
                    }
                },
                .other => {
                    var i: usize = 0;
                    while (i < el.count) : (i += 1) {
                        _ = line_it.next() orelse break;
                    }
                },
            }
        }
    } else {
        const endian: std.builtin.Endian = if (fmt == .binary_le) .little else .big;
        var off: usize = 0;
        var poly: std.ArrayList(usize) = .empty;
        defer poly.deinit(allocator);

        for (elements[0..elem_len]) |el| {
            switch (el.kind) {
                .vertex => {
                    var stride: usize = 0;
                    var x_off: ?usize = null;
                    var y_off: ?usize = null;
                    var z_off: ?usize = null;
                    var x_ty: PlyScalar = .f32;
                    var y_ty: PlyScalar = .f32;
                    var z_ty: PlyScalar = .f32;
                    var has_list = false;
                    for (el.props.items) |p| {
                        switch (p) {
                            .scalar => |s| {
                                if (std.mem.eql(u8, s.name, "x")) {
                                    x_off = stride;
                                    x_ty = s.ty;
                                } else if (std.mem.eql(u8, s.name, "y")) {
                                    y_off = stride;
                                    y_ty = s.ty;
                                } else if (std.mem.eql(u8, s.name, "z")) {
                                    z_off = stride;
                                    z_ty = s.ty;
                                }
                                stride += s.ty.size();
                            },
                            .list => has_list = true,
                        }
                    }
                    if (has_list or stride == 0 or x_off == null or y_off == null or z_off == null) {
                        vertices.deinit(allocator);
                        faces.deinit(allocator);
                        return decoder.pluginError(allocator, .{
                            .it = "PLY binario: layout vertici non supportato.",
                            .en = "Binary PLY: unsupported vertex layout.",
                        }, .{});
                    }
                    const avail_verts = (body.len - off) / stride;
                    const n_verts = @min(el.count, avail_verts);
                    try vertices.ensureUnusedCapacity(allocator, n_verts);
                    for (0..n_verts) |_| {
                        const rec = body[off..][0..stride];
                        const x = x_ty.readFloat(rec[x_off.?..], endian);
                        const y = y_ty.readFloat(rec[y_off.?..], endian);
                        const z = z_ty.readFloat(rec[z_off.?..], endian);
                        off += stride;
                        try vertices.append(allocator, .{ x, y, z });
                        bbox_min = .{ @min(bbox_min[0], x), @min(bbox_min[1], y), @min(bbox_min[2], z) };
                        bbox_max = .{ @max(bbox_max[0], x), @max(bbox_max[1], y), @max(bbox_max[2], z) };
                    }
                },
                .face => {
                    const min_rec = el.minRecordBytes();
                    // Elemento senza proprietà (0 byte/record): non consuma byte e
                    // non deve ciclare su un conteggio potenzialmente enorme.
                    if (min_rec == 0) continue;
                    const max_recs = @min(el.count, (body.len - off) / min_rec);
                    var i: usize = 0;
                    while (i < max_recs and off < body.len) : (i += 1) {
                        for (el.props.items) |p| {
                            switch (p) {
                                .scalar => |s| {
                                    const sz = s.ty.size();
                                    if (body.len - off < sz) {
                                        off = body.len;
                                        break;
                                    }
                                    off += sz;
                                },
                                .list => |l| {
                                    const csz = l.count_ty.size();
                                    if (body.len - off < csz) {
                                        off = body.len;
                                        break;
                                    }
                                    const n = l.count_ty.readUsize(body[off..], endian) orelse {
                                        off = body.len;
                                        break;
                                    };
                                    off += csz;
                                    const isz = l.item_ty.size();
                                    const bytes_needed = std.math.mul(usize, n, isz) catch {
                                        off = body.len;
                                        break;
                                    };
                                    if (body.len - off < bytes_needed) {
                                        off = body.len;
                                        break;
                                    }
                                    const is_verts = std.mem.eql(u8, l.name, "vertex_indices") or std.mem.eql(u8, l.name, "vertex_index") or el.props.items.len == 1;
                                    if (is_verts and n >= 3 and n <= 64) {
                                        poly.clearRetainingCapacity();
                                        var valid = true;
                                        for (0..n) |k| {
                                            const idx = l.item_ty.readUsize(body[off + k * isz ..], endian) orelse {
                                                valid = false;
                                                break;
                                            };
                                            if (idx >= vertices.items.len) {
                                                valid = false;
                                                break;
                                            }
                                            try poly.append(allocator, idx);
                                        }
                                        if (valid and poly.items.len >= 3) {
                                            var k: usize = 1;
                                            while (k + 1 < poly.items.len) : (k += 1) {
                                                try faces.append(allocator, .{ .v1 = poly.items[0], .v2 = poly.items[k], .v3 = poly.items[k + 1] });
                                            }
                                        }
                                    }
                                    off += bytes_needed;
                                },
                            }
                        }
                    }
                },
                .other => {
                    const min_rec = el.minRecordBytes();
                    // Elemento senza proprietà (0 byte/record): evita cicli infiniti
                    // su conteggi enormi.
                    if (min_rec == 0) continue;
                    const max_recs = @min(el.count, (body.len - off) / min_rec);
                    var i: usize = 0;
                    while (i < max_recs and off < body.len) : (i += 1) {
                        for (el.props.items) |p| {
                            switch (p) {
                                .scalar => |s| {
                                    const sz = s.ty.size();
                                    if (body.len - off < sz) {
                                        off = body.len;
                                        break;
                                    }
                                    off += sz;
                                },
                                .list => |l| {
                                    const csz = l.count_ty.size();
                                    if (body.len - off < csz) {
                                        off = body.len;
                                        break;
                                    }
                                    const n = l.count_ty.readUsize(body[off..], endian) orelse {
                                        off = body.len;
                                        break;
                                    };
                                    off += csz;
                                    const bytes_needed = std.math.mul(usize, n, l.item_ty.size()) catch {
                                        off = body.len;
                                        break;
                                    };
                                    if (body.len - off < bytes_needed) {
                                        off = body.len;
                                        break;
                                    }
                                    off += bytes_needed;
                                },
                            }
                        }
                    }
                },
            }
        }
    }

    if (vertices.items.len == 0) {
        vertices.deinit(allocator);
        faces.deinit(allocator);
        return decoder.pluginError(allocator, .{
            .it = "PLY non valido: nessun vertice trovato.",
            .en = "Invalid PLY: no vertices found.",
        }, .{});
    }

    const name = try allocator.dupe(u8, filename);
    const center = [3]f32{
        (bbox_min[0] + bbox_max[0]) / 2.0,
        (bbox_min[1] + bbox_max[1]) / 2.0,
        (bbox_min[2] + bbox_max[2]) / 2.0,
    };
    return finishMesh(allocator, &vertices, &faces, .{
        .num_vertices = 0,
        .num_faces = 0,
        .num_normals = 0,
        .bbox_min = bbox_min,
        .bbox_max = bbox_max,
        .center = center,
        .name = name,
        .vertices = &.{},
        .faces = &.{},
    });
}

pub const plugin_name = "mesh";

pub fn pluginDecode(req: decoder.PluginRequest) decoder.Decoded {
    return decode(req.content, std.fs.path.basename(req.path), req.allocator);
}

comptime {
    decoder.exportPlugin(@This());
}

test "decode: nessuna perdita se un'allocazione fallisce" {
    const Case = struct {
        text: []const u8,
        name: []const u8,
        fn run(self: @This(), a: std.mem.Allocator) void {
            // `decode` prende possesso dei byte, come nel plugin.
            const bytes = a.dupe(u8, self.text) catch return;
            var d = decode(bytes, self.name, a);
            d.deinit(a);
        }
    };
    const obj = "o cubo\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvn 0 0 1\nf 1 2 3\nf 1//1 3//1 4//1\nf 1 2 3 4\n";
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = obj, .name = "cubo.obj" }, Case.run);
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = "v 0 0 0\nf 1 2 99\n", .name = "rotto.obj" }, Case.run);
    const stl = "solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n";
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = stl, .name = "t.stl" }, Case.run);
    // STL binario: intestazione di 80 byte, un triangolo.
    var bin: [80 + 4 + 50]u8 = @splat(0);
    bin[80] = 1;
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = &bin, .name = "b.stl" }, Case.run);
    const ply_ascii =
        \\ply
        \\format ascii 1.0
        \\element vertex 4
        \\property float x
        \\property float y
        \\property float z
        \\element face 1
        \\property list uchar int vertex_indices
        \\end_header
        \\0 0 0
        \\1 0 0
        \\1 1 0
        \\0 1 0
        \\4 0 1 2 3
        \\
    ;
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = ply_ascii, .name = "quad.ply" }, Case.run);
    // PLY binario: verifica zero leak su fallimento di qualunque allocazione.
    const ply_bin_hdr =
        "ply\nformat binary_little_endian 1.0\n" ++
        "element vertex 3\nproperty float x\nproperty float y\nproperty float z\n" ++
        "element face 1\nproperty list uchar int vertex_indices\nend_header\n";
    var ply_bin: [ply_bin_hdr.len + 3 * 12 + 1 + 3 * 4]u8 = @splat(0);
    @memcpy(ply_bin[0..ply_bin_hdr.len], ply_bin_hdr);
    ply_bin[ply_bin_hdr.len + 36] = 3;
    std.mem.writeInt(i32, ply_bin[ply_bin_hdr.len + 41 ..][0..4], 1, .little);
    std.mem.writeInt(i32, ply_bin[ply_bin_hdr.len + 45 ..][0..4], 2, .little);
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = &ply_bin, .name = "b.ply" }, Case.run);
    try decoder.expectNoLeakOnAllocFailure(Case{ .text = "", .name = "vuoto.obj" }, Case.run);
}

test "PLY: ASCII e binario little-endian" {
    const a = std.testing.allocator;
    const ply_ascii =
        \\ply
        \\format ascii 1.0
        \\element vertex 4
        \\property float x
        \\property float y
        \\property float z
        \\element face 1
        \\property list uchar int vertex_indices
        \\end_header
        \\0 0 0
        \\1 0 0
        \\1 1 0
        \\0 1 0
        \\4 0 1 2 3
        \\
    ;
    var d1 = decode(try a.dupe(u8, ply_ascii), "quad.ply", a);
    defer d1.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), d1.mesh.vertices.len);
    try std.testing.expectEqual(@as(usize, 2), d1.mesh.faces.len);

    // PLY binary_little_endian con 3 vertici f32 e 1 triangolo.
    const hdr =
        "ply\nformat binary_little_endian 1.0\n" ++
        "element vertex 3\nproperty float x\nproperty float y\nproperty float z\n" ++
        "element face 1\nproperty list uchar int vertex_indices\nend_header\n";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, hdr);
    const pts = [_][3]f32{ .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 2, 0 } };
    for (pts) |p| {
        for (p) |c| {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(u32, &b4, @bitCast(c), .little);
            try buf.appendSlice(a, &b4);
        }
    }
    try buf.append(a, 3);
    for ([_]i32{ 0, 1, 2 }) |idx| {
        var b4: [4]u8 = undefined;
        std.mem.writeInt(i32, &b4, idx, .little);
        try buf.appendSlice(a, &b4);
    }
    var d2 = decode(try a.dupe(u8, buf.items), "tri.ply", a);
    defer d2.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), d2.mesh.vertices.len);
    try std.testing.expectEqual(@as(usize, 1), d2.mesh.faces.len);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), d2.mesh.bbox_max[0], 1e-6);
}

test "PLY: 62 proprietà scalari, tipi sconosciuti, elemento vuoto con count enorme, OOM come errore" {
    const a = std.testing.allocator;

    // 1) 62 proprietà scalari (es. Gaussian Splatting: x, y, z + 59 float extra)
    //    in binario little-endian: stride = 62 * 4 = 248 byte.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try buf.appendSlice(a, "ply\nformat binary_little_endian 1.0\nelement vertex 3\n");
        try buf.appendSlice(a, "property float x\nproperty float y\nproperty float z\n");
        for (0..59) |pi| {
            var line_buf: [32]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "property float f_{d}\n", .{pi});
            try buf.appendSlice(a, line);
        }
        try buf.appendSlice(a, "element face 1\nproperty list uchar int vertex_indices\nend_header\n");

        const pts = [_][3]f32{ .{ 1.0, 2.0, 3.0 }, .{ 4.5, 5.5, 6.5 }, .{ -7.0, 8.0, 9.25 } };
        for (pts) |p| {
            for (p) |c| {
                var b4: [4]u8 = undefined;
                std.mem.writeInt(u32, &b4, @bitCast(c), .little);
                try buf.appendSlice(a, &b4);
            }
            // 59 float di riempimento (236 byte) con valore sentinella != 0 per smascherare stride errati.
            for (0..59) |pi| {
                var b4: [4]u8 = undefined;
                const fill: f32 = @floatFromInt(100 + pi);
                std.mem.writeInt(u32, &b4, @bitCast(fill), .little);
                try buf.appendSlice(a, &b4);
            }
        }
        try buf.append(a, 3);
        for ([_]i32{ 0, 1, 2 }) |idx| {
            var b4: [4]u8 = undefined;
            std.mem.writeInt(i32, &b4, idx, .little);
            try buf.appendSlice(a, &b4);
        }

        var d = decode(try a.dupe(u8, buf.items), "splat62.ply", a);
        defer d.deinit(a);
        try std.testing.expect(d == .mesh);
        try std.testing.expectEqual(@as(usize, 3), d.mesh.vertices.len);
        try std.testing.expectEqual(@as(usize, 1), d.mesh.faces.len);
        for (pts, 0..) |want, i| {
            try std.testing.expectApproxEqAbs(want[0], d.mesh.vertices[i][0], 1e-6);
            try std.testing.expectApproxEqAbs(want[1], d.mesh.vertices[i][1], 1e-6);
            try std.testing.expectApproxEqAbs(want[2], d.mesh.vertices[i][2], 1e-6);
        }
    }

    // 2) Proprietà con tipo sconosciuto (scalare o lista): errore esplicito.
    const bad_props = [_][]const u8{
        "ply\nformat ascii 1.0\nelement vertex 1\nproperty float x\nproperty float y\nproperty half z\nend_header\n0 0 0\n",
        "ply\nformat ascii 1.0\nelement vertex 3\nproperty float x\nproperty float y\nproperty float z\nelement face 1\nproperty list badtype int vertex_indices\nend_header\n0 0 0\n1 0 0\n0 1 0\n3 0 1 2\n",
        "ply\nformat ascii 1.0\nelement vertex 3\nproperty float x\nproperty float y\nproperty float z\nelement face 1\nproperty list uchar badtype vertex_indices\nend_header\n0 0 0\n1 0 0\n0 1 0\n3 0 1 2\n",
    };
    for (bad_props) |src| {
        var d = decode(try a.dupe(u8, src), "bad.ply", a);
        defer d.deinit(a);
        try std.testing.expect(d == .err);
    }

    // 3) Elementi binari senza proprietà con conteggio enorme: nessun ciclo infinito.
    {
        const hdr =
            "ply\nformat binary_little_endian 1.0\n" ++
            "element empty 1000000000000\n" ++
            "element vertex 3\nproperty float x\nproperty float y\nproperty float z\n" ++
            "element face 40000000\n" ++
            "end_header\n";
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try buf.appendSlice(a, hdr);
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }) |p| {
            for (p) |c| {
                var b4: [4]u8 = undefined;
                std.mem.writeInt(u32, &b4, @bitCast(c), .little);
                try buf.appendSlice(a, &b4);
            }
        }
        var d = decode(try a.dupe(u8, buf.items), "empty_elem.ply", a);
        defer d.deinit(a);
        try std.testing.expect(d == .mesh);
        try std.testing.expectEqual(@as(usize, 3), d.mesh.vertices.len);
        try std.testing.expectEqual(@as(usize, 0), d.mesh.faces.len);
    }

    // 4) OutOfMemory: deve restituire `.err`, mai una mesh troncata.
    {
        const ply_ascii =
            \\ply
            \\format ascii 1.0
            \\element vertex 4
            \\property float x
            \\property float y
            \\property float z
            \\element face 1
            \\property list uchar int vertex_indices
            \\end_header
            \\0 0 0
            \\1 0 0
            \\1 1 0
            \\0 1 0
            \\4 0 1 2 3
            \\
        ;
        // Fai fallire a turno ciascuna allocazione dopo il dupe dei byte di ingresso:
        // o riesce con TUTTI i 4 vertici e le 2 facce, oppure ritorna `.err`.
        var fail_idx: usize = 1;
        var saw_err = false;
        while (fail_idx < 25) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
            const alloc = fa.allocator();
            const raw = alloc.dupe(u8, ply_ascii) catch continue;
            var d = decode(raw, "oom.ply", alloc);
            defer d.deinit(alloc);
            if (d == .err) {
                saw_err = true;
            } else {
                try std.testing.expectEqual(@as(usize, 4), d.mesh.vertices.len);
                try std.testing.expectEqual(@as(usize, 2), d.mesh.faces.len);
            }
        }
        try std.testing.expect(saw_err);
    }
}
