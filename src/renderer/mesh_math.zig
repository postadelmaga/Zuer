//! Matematica di camera e luci per il renderer 3D Vulkan (mesh e voxel).
//!
//! Costruisce le push constants (MVP ortografica con fit al 70% del viewport,
//! matrice ortografica della shadow map e raggi in spazio griglia per il
//! ray-march voxel). Modulo puro senza dipendenze da Vulkan, testabile in isolamento.

const std = @import("std");

/// Fattori del materiale PBR passati al renderer (glTF metallic-roughness).
pub const Material = struct {
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    metallic: f32 = 1.0,
    roughness: f32 = 1.0,
};

pub const PushConstants = extern struct {
    mvp: [16]f32,
    nrm0: [4]f32,
    nrm1: [4]f32,
    nrm2: [4]f32,
    material: [4]f32,
    light_vp: [16]f32,
    light_dir_cam: [4]f32,
    /// Virtual texture baseColor: x=larghezza, y=altezza (in texel) del livello
    /// residente, z=1 se attiva (altrimenti solo il fattore materiale), w libero.
    /// Lo shader deriva tiles_x=ceil(w/inner) e mappa uv→texel con la larghezza
    /// reale (allineamento esatto dei centri texel anche se w non è multiplo di 124).
    vt: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const ShadowPush = extern struct {
    light_vp: [16]f32,
};

pub const VoxelPush = extern struct {
    origin: [4]f32,
    right: [4]f32,
    up: [4]f32,
    dir: [4]f32,
    light_g: [4]f32,
    light_obj: [4]f32,
};

/// Matrice MVP per il fit ortografico (stessa geometria del renderer CPU:
/// centratura, yaw attorno a Y, pitch attorno a X, fit al 70% del viewport).
pub fn buildPushConstants(
    center: [3]f32,
    max_size: f32,
    yaw: f32,
    pitch: f32,
    width: u32,
    height: u32,
    material: Material,
) PushConstants {
    const cos_y = @cos(yaw);
    const sin_y = @sin(yaw);
    const cos_p = @cos(pitch);
    const sin_p = @sin(pitch);

    // Rotazione combinata Rx(pitch)*Ry(yaw), identica al path CPU.
    const r0 = [3]f32{ cos_y, 0, -sin_y };
    const r1 = [3]f32{ -sin_p * sin_y, cos_p, -sin_p * cos_y };
    const r2 = [3]f32{ cos_p * sin_y, sin_p, cos_p * cos_y };

    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const fit = 0.7 * @min(w, h);
    const denom = if (max_size > 0) max_size else 1.0;
    const scale = fit / denom;
    const a = scale / (w / 2.0); // x → NDC
    const b = scale / (h / 2.0); // y → NDC (Vulkan: y verso il basso, il CPU path ha y in su)
    const c = 0.5 / denom; // z → depth attorno a 0.5; più vicino = depth minore

    // Righe della MVP (row-major); traslazione = -(riga·centro) + offset.
    var rows: [4][4]f32 = .{
        .{ a * r0[0], a * r0[1], a * r0[2], 0 },
        .{ -b * r1[0], -b * r1[1], -b * r1[2], 0 },
        .{ -c * r2[0], -c * r2[1], -c * r2[2], 0.5 },
        .{ 0, 0, 0, 1 },
    };
    for (0..3) |i| {
        rows[i][3] -= rows[i][0] * center[0] + rows[i][1] * center[1] + rows[i][2] * center[2];
    }

    // GLSL vuole column-major.
    var mvp: [16]f32 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            mvp[col * 4 + row] = rows[row][col];
        }
    }

    // --- Ombre: matrice ortografica oggetto→clip della luce ----------------
    // Key light FISSA nello spazio oggetto (dall'alto-fronte): così l'ombra
    // resta ancorata al modello mentre la camera orbita. La shadow map è
    // renderizzata in spazio oggetto e il lookup usa la posizione oggetto del
    // frammento, quindi la matrice non dipende da yaw/pitch.
    const lo = normalize3(.{ 0.35, 0.9, 0.45 }); // direzione superficie→luce
    // Direzione della key light in spazio camera (per l'illuminazione).
    const light_dir_cam = [4]f32{
        r0[0] * lo[0] + r0[1] * lo[1] + r0[2] * lo[2],
        r1[0] * lo[0] + r1[1] * lo[1] + r1[2] * lo[2],
        r2[0] * lo[0] + r2[1] * lo[1] + r2[2] * lo[2],
        0,
    };

    const ft = [3]f32{ -lo[0], -lo[1], -lo[2] }; // forward: luce→modello
    const up_hint: [3]f32 = if (@abs(ft[1]) > 0.99) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const s = normalize3(cross3(ft, up_hint)); // destra
    const u = cross3(s, ft); // su effettivo
    const e = if (max_size > 0) max_size * 0.75 else 1.0; // semi-estensione xy
    const rr = if (max_size > 0) max_size else 1.0; // semi-profondità

    const lrows: [4][4]f32 = .{
        .{ s[0] / e, s[1] / e, s[2] / e, -(s[0] * center[0] + s[1] * center[1] + s[2] * center[2]) / e },
        .{ u[0] / e, u[1] / e, u[2] / e, -(u[0] * center[0] + u[1] * center[1] + u[2] * center[2]) / e },
        .{ ft[0] / (2 * rr), ft[1] / (2 * rr), ft[2] / (2 * rr), -(ft[0] * center[0] + ft[1] * center[1] + ft[2] * center[2]) / (2 * rr) + 0.5 },
        .{ 0, 0, 0, 1 },
    };
    var light_vp: [16]f32 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            light_vp[col * 4 + row] = lrows[row][col];
        }
    }

    return .{
        .mvp = mvp,
        // Base di rotazione oggetto→camera (senza scala) per le normali; nei `w`
        // viaggiano roughness e metallic del materiale.
        .nrm0 = .{ r0[0], r0[1], r0[2], material.roughness },
        .nrm1 = .{ r1[0], r1[1], r1[2], material.metallic },
        .nrm2 = .{ r2[0], r2[1], r2[2], 0 },
        .material = material.base_color,
        .light_vp = light_vp,
        .light_dir_cam = light_dir_cam,
    };
}

/// Push constant del ray-march voxel: stessa camera ortografica di
/// `buildPushConstants` (yaw/pitch/fit), ma espressa come raggio (origine +
/// right·ndc.x + up·ndc.y, marcia lungo `dir`) in spazio griglia [0,1]³.
pub fn buildVoxelPush(
    center: [3]f32,
    max_size: f32,
    yaw: f32,
    pitch: f32,
    width: u32,
    height: u32,
    bbox_min: [3]f32,
    bbox_size: [3]f32,
    dim: u32,
) VoxelPush {
    const cos_y = @cos(yaw);
    const sin_y = @sin(yaw);
    const cos_p = @cos(pitch);
    const sin_p = @sin(pitch);
    const r0 = [3]f32{ cos_y, 0, -sin_y };
    const r1 = [3]f32{ -sin_p * sin_y, cos_p, -sin_p * cos_y };
    const r2 = [3]f32{ cos_p * sin_y, sin_p, cos_p * cos_y };

    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const denom = if (max_size > 0) max_size else 1.0;
    const fit = 0.7 * @min(w, h);
    const half_w = (w / 2.0) * denom / fit; // estensione ortografica oggetto per ndc.x
    const half_h = (h / 2.0) * denom / fit;

    // Assi camera in spazio oggetto: right=+r0, up=-r1 (la MVP inverte y),
    // direzione di vista (nella scena) = -r2; l'occhio sta sul lato +r2.
    const up = [3]f32{ -r1[0], -r1[1], -r1[2] };
    const fwd = [3]f32{ -r2[0], -r2[1], -r2[2] };
    const big_t = 1.5 * denom;
    const eye = [3]f32{ center[0] + r2[0] * big_t, center[1] + r2[1] * big_t, center[2] + r2[2] * big_t };

    const inv = [3]f32{
        1.0 / (if (bbox_size[0] > 1e-9) bbox_size[0] else 1e-9),
        1.0 / (if (bbox_size[1] > 1e-9) bbox_size[1] else 1e-9),
        1.0 / (if (bbox_size[2] > 1e-9) bbox_size[2] else 1e-9),
    };
    const toGridDir = struct {
        fn f(v: [3]f32, iv: [3]f32) [3]f32 {
            return .{ v[0] * iv[0], v[1] * iv[1], v[2] * iv[2] };
        }
    }.f;

    const origin_g = [3]f32{ (eye[0] - bbox_min[0]) * inv[0], (eye[1] - bbox_min[1]) * inv[1], (eye[2] - bbox_min[2]) * inv[2] };
    const right_g = toGridDir(.{ r0[0] * half_w, r0[1] * half_w, r0[2] * half_w }, inv);
    const up_g = toGridDir(.{ up[0] * half_h, up[1] * half_h, up[2] * half_h }, inv);
    const dir_g = toGridDir(fwd, inv);

    const lo = normalize3(.{ 0.35, 0.9, 0.45 }); // superficie→luce, spazio oggetto
    const light_g = normalize3(toGridDir(lo, inv));

    return .{
        .origin = .{ origin_g[0], origin_g[1], origin_g[2], 0 },
        .right = .{ right_g[0], right_g[1], right_g[2], 0 },
        .up = .{ up_g[0], up_g[1], up_g[2], 0 },
        .dir = .{ dir_g[0], dir_g[1], dir_g[2], 0 },
        .light_g = .{ light_g[0], light_g[1], light_g[2], 0 },
        .light_obj = .{ lo[0], lo[1], lo[2], @floatFromInt(dim) },
    };
}

fn normalize3(v: [3]f32) [3]f32 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (len < 1e-12) return .{ 0, 1, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

test "buildPushConstants: centro proietta in (0, 0, 0.5) con yaw=pitch=0" {
    const pc = buildPushConstants(.{ 2, -3, 5 }, 4.0, 0, 0, 800, 600, .{ .metallic = 0.2, .roughness = 0.7 });
    // Column-major: mvp * (2, -3, 5, 1)
    const cx = pc.mvp[0] * 2 + pc.mvp[4] * -3 + pc.mvp[8] * 5 + pc.mvp[12];
    const cy = pc.mvp[1] * 2 + pc.mvp[5] * -3 + pc.mvp[9] * 5 + pc.mvp[13];
    const cz = pc.mvp[2] * 2 + pc.mvp[6] * -3 + pc.mvp[10] * 5 + pc.mvp[14];
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cx, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cy, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cz, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), pc.nrm0[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), pc.nrm1[3], 1e-6);
}

test "buildVoxelPush: raggio centrato punta verso il centro griglia" {
    const vp = buildVoxelPush(.{ 0.5, 0.5, 0.5 }, 1.0, 0, 0, 512, 512, .{ 0, 0, 0 }, .{ 1, 1, 1 }, 64);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), vp.origin[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), vp.origin[1], 1e-5);
    try std.testing.expect(vp.origin[2] > 1.0);
    try std.testing.expect(vp.dir[2] < 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 64.0), vp.light_obj[3], 1e-5);
}
