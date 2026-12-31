#version 450

layout(set = 0, binding = 0) uniform sampler2D u_tex;

layout(push_constant) uniform ImagePush {
    uint win_w;
    uint win_h;
    int fit_x;
    int fit_y;
    uint fit_w;
    uint fit_h;
    uint mip_w;
    uint mip_h;
    int mip_level;
    uint rotation;
    uint nearest;
    float corner_radius;
    float glass_r;
    float glass_g;
    float glass_b;
    float glass_a;
    float sheen;
    uint _pad;
} pc;

layout(location = 0) out vec4 out_color;

// Stessa SDF degli angoli arrotondati di Zicro (`paint.roundedRectSdf`).
float roundedRectSdf(vec2 p, vec2 size, float r) {
    vec2 half_sz = size * 0.5;
    vec2 q = abs(p - half_sz) - (half_sz - vec2(r));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

void main() {
    int px = int(floor(gl_FragCoord.x));
    int py = int(floor(gl_FragCoord.y));

    vec4 col;
    if (px >= pc.fit_x && px < pc.fit_x + int(pc.fit_w) &&
        py >= pc.fit_y && py < pc.fit_y + int(pc.fit_h))
    {
        if (pc.nearest != 0u) {
            uint rw = ((pc.rotation & 1u) != 0u) ? pc.mip_h : pc.mip_w;
            uint rh = ((pc.rotation & 1u) != 0u) ? pc.mip_w : pc.mip_h;
            uint rx = uint(px - pc.fit_x);
            uint ry = uint(py - pc.fit_y);
            // Stessa aritmetica intera del ramo nearest di composeFrame:
            // u = min((rx * rw) / fit_w, rw - 1) (1:1 esatto -> u = rx).
            uint u = (rw == pc.fit_w) ? rx : min((rx * rw) / pc.fit_w, rw - 1u);
            uint v = (rh == pc.fit_h) ? ry : min((ry * rh) / pc.fit_h, rh - 1u);
            ivec2 tc;
            if (pc.rotation == 0u) {
                tc = ivec2(int(u), int(v));
            } else if (pc.rotation == 1u) {
                tc = ivec2(int(v), int(pc.mip_h - 1u - u));
            } else if (pc.rotation == 2u) {
                tc = ivec2(int(pc.mip_w - 1u - u), int(pc.mip_h - 1u - v));
            } else {
                tc = ivec2(int(pc.mip_w - 1u - v), int(u));
            }
            col = vec4(texelFetch(u_tex, tc, pc.mip_level).rgb, 1.0);
        } else {
            float u = (float(px) + 0.5 - float(pc.fit_x)) / float(pc.fit_w);
            float v = (float(py) + 0.5 - float(pc.fit_y)) / float(pc.fit_h);
            vec2 suv;
            if (pc.rotation == 0u) {
                suv = vec2(u, v);
            } else if (pc.rotation == 1u) {
                suv = vec2(v, 1.0 - u);
            } else if (pc.rotation == 2u) {
                suv = vec2(1.0 - u, 1.0 - v);
            } else {
                suv = vec2(1.0 - v, u);
            }
            col = vec4(textureLod(u_tex, suv, float(pc.mip_level)).rgb, 1.0);
        }
    } else {
        // Margini attorno all'immagine: tinta vetro premoltiplicata con lo stesso
        // sheen verticale di Zicro (`paint.glassColorAt`). Su KDE/KWin lo sfondo
        // dietro il piano dmabuf resta sfocato esattamente come dietro il parent.
        float ty = clamp((float(py) + 0.5) / max(1.0, float(pc.win_h)), 0.0, 1.0);
        float sheen_mul = 1.0 + pc.sheen * (0.5 - ty);
        vec3 rgb = clamp(vec3(pc.glass_r, pc.glass_g, pc.glass_b) * sheen_mul, 0.0, 1.0);
        col = vec4(rgb * pc.glass_a, pc.glass_a);
    }

    // Ritaglio anti-aliasato degli angoli arrotondati della finestra (ABGR8888
    // premoltiplicato: il piano sta sotto la finestra e non è ritagliato dal parent).
    if (pc.corner_radius > 0.0) {
        float d = roundedRectSdf(vec2(float(px) + 0.5, float(py) + 0.5), vec2(float(pc.win_w), float(pc.win_h)), pc.corner_radius);
        float cov = clamp(0.5 - d, 0.0, 1.0);
        col *= cov;
    }

    out_color = col;
}
