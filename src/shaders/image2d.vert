#version 450

// Triangolo a schermo intero senza vertex buffer: copre NDC [-1, 1]^2.
void main() {
    vec2 pos = vec2((gl_VertexIndex & 1) * 4 - 1, (gl_VertexIndex & 2) * 2 - 1);
    gl_Position = vec4(pos, 0.0, 1.0);
}
