//! Radice unica dei test unitari dei plugin decoder (`zig build test`).
//! Tutti importano `decoder` (`plugin_sdk_mod`); nei test `exportPlugin` è un
//! no-op, quindi convivono in un solo binario senza collisioni di simboli.

test {
    _ = @import("csv.zig");
    _ = @import("glb.zig");
    _ = @import("markdown.zig");
    _ = @import("mesh.zig");
    _ = @import("office.zig");
    _ = @import("pdf_poppler.zig");
    _ = @import("tar.zig");
    _ = @import("text.zig");
}
