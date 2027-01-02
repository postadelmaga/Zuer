//! Menu del tasto destro: le voci del contenuto (copia, seleziona tutto, cerca) e quelle
//! della finestra, che non ha barra del titolo. Si apre al rilascio di un clic fermo; il
//! destro tenuto e trascinato sposta la finestra (`input.zig`). Sostituisce il menu
//! finestra di zrame, che si prenderebbe ogni pressione del destro. Qui stanno stato, puntatore, tasti e disegno; le azioni le esegue `input.zig`, con
//! lo stesso codice delle scorciatoie.

const std = @import("std");
const builtin = @import("builtin");
const zicro = @import("zicro");
const zrame = @import("zrame");
const paint = zicro.paint;
const glyph = @import("glyph.zig");
const ui_theme = @import("ui_theme.zig");
const overlay_ui = @import("overlay_ui.zig");
const i18n = @import("i18n.zig");

pub const Action = enum { copy, select_all, find, minimize, maximize, fullscreen, close };
pub const max_items = @typeInfo(Action).@"enum".field_names.len;

/// Su macOS zicro non ha il comando: lì c'è lo schermo intero.
pub const has_maximize = builtin.os.tag != .macos;

/// Quale voce di copia mostrare in cima al menu, in base al contenuto aperto.
pub const CopyKind = enum { copy, copy_all, copy_link, copy_page, copy_image, copy_path };

/// Cosa c'è sotto il puntatore: decide le voci e i loro nomi.
pub const Target = struct {
    copy_kind: CopyKind = .copy_path,
    select_all: bool = false,
    find: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
};

const mod = if (builtin.os.tag == .macos) "⌘" else "Ctrl+";
const KEY_ESC = 1;
const KEY_ENTER = 28;
const KEY_KPENTER = 96;
const KEY_UP = 103;
const KEY_DOWN = 108;

const pad: i32 = 6; // bordo del pannello
const sep_h: i32 = 9; // riga che separa le voci della finestra
const cols: i32 = 31; // larghezza in caratteri: voce e scorciatoia

/// Esito di un evento: `pass` = non riguarda il menu, prosegue il giro normale.
pub const Outcome = union(enum) { pass, consumed, run: Action };

/// Stato del menu, sotto `shared.mutex`.
pub const Ui = struct {
    open: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    hover: ?u8 = null,
    target: Target = .{},
    items: [max_items]Action = undefined,
    n: u8 = 0,
    /// Prima voce della finestra: sopra va la riga di separazione.
    win_from: u8 = 0,
    /// Il clic che ha agito o chiuso il menu: anche il suo rilascio è del menu.
    swallow: ?u32 = null,
    // Posizione e altezza delle voci dell'ultimo disegno: servono ai clic.
    rect: [4]i32 = .{ 0, 0, 0, 0 },
    item_h: i32 = 0,

    pub fn show(self: *Ui, x: f32, y: f32, target: Target) void {
        self.* = .{ .open = true, .x = @intFromFloat(x), .y = @intFromFloat(y), .target = target };
        self.add(.copy);
        if (target.select_all) self.add(.select_all);
        if (target.find) self.add(.find);
        self.win_from = self.n;
        self.add(.minimize);
        if (has_maximize) self.add(.maximize);
        self.add(.fullscreen);
        self.add(.close);
    }

    fn add(self: *Ui, a: Action) void {
        self.items[self.n] = a;
        self.n += 1;
    }

    /// Bordo superiore della voce `i`, relativo al pannello.
    fn itemY(self: *const Ui, i: usize) i32 {
        return pad + self.item_h * @as(i32, @intCast(i)) + if (i >= self.win_from) sep_h else 0;
    }

    pub fn close(self: *Ui) void {
        self.open = false;
        self.hover = null;
    }

    fn itemAt(self: *const Ui, mx: f32, my: f32) ?u8 {
        if (self.item_h <= 0) return null;
        const x: i32 = @intFromFloat(mx);
        const y: i32 = @intFromFloat(my);
        const r = self.rect;
        if (x < r[0] or x >= r[0] + r[2]) return null;
        for (0..self.n) |i| {
            const top = r[1] + self.itemY(i);
            if (y >= top and y < top + self.item_h) return @intCast(i);
        }
        return null;
    }

    fn inside(self: *const Ui, mx: f32, my: f32) bool {
        const r = self.rect;
        const x: i32 = @intFromFloat(mx);
        const y: i32 = @intFromFloat(my);
        return x >= r[0] and x < r[0] + r[2] and y >= r[1] and y < r[1] + r[3];
    }

    /// `(mx, my)`: posizione del puntatore (i clic non la portano su ogni sistema).
    pub fn onMouse(self: *Ui, event: zrame.MouseEvent, mx: f32, my: f32) Outcome {
        if (event.kind == .release and self.swallow == event.button) {
            self.swallow = null;
            return .consumed;
        }
        if (!self.open) return .pass;
        switch (event.kind) {
            .motion => {
                self.hover = self.itemAt(event.x, event.y);
                return .consumed;
            },
            .press => {
                if (event.button == 0x110) {
                    if (self.itemAt(mx, my)) |i| {
                        self.close();
                        self.swallow = event.button;
                        return .{ .run = self.items[i] };
                    }
                    if (self.inside(mx, my)) return .consumed;
                }
                self.close();
                // Un altro clic destro riapre il menu dove si trova ora il puntatore.
                if (event.button == 0x111) return .pass;
                self.swallow = event.button;
                return .consumed;
            },
            .release => return .consumed,
            .scroll => {
                self.close();
                return .pass;
            },
            .leave => {
                self.hover = null;
                return .pass;
            },
        }
    }

    /// Frecce e Invio scelgono, Esc chiude; ogni altro tasto chiude e vale come sempre.
    pub fn onKey(self: *Ui, key: u32) Outcome {
        if (!self.open) return .pass;
        switch (key) {
            KEY_DOWN => self.hover = if (self.hover) |h| (if (h + 1 >= self.n) 0 else h + 1) else 0,
            KEY_UP => self.hover = if (self.hover) |h| (if (h == 0) self.n - 1 else h - 1) else self.n - 1,
            KEY_ENTER, KEY_KPENTER => {
                const h = self.hover orelse return .consumed;
                self.close();
                return .{ .run = self.items[h] };
            },
            KEY_ESC => self.close(),
            else => {
                self.close();
                return .pass;
            },
        }
        return .consumed;
    }

    /// Centro della voce `i` nell'ultimo disegno (riga di stato delle prove GUI).
    pub fn itemCenter(self: *const Ui, i: usize) [2]i32 {
        return .{ self.rect[0] + @divTrunc(self.rect[2], 2), self.rect[1] + self.itemY(i) + @divTrunc(self.item_h, 2) };
    }
};

/// Disegna il menu vicino al puntatore, tenendolo dentro il frame. Con `shared.mutex`.
pub fn draw(buf: []u8, W: u32, H: u32, raster: *glyph.Raster, ui: *Ui, th: *const ui_theme.Theme) void {
    if (!ui.open) return;
    const adv = raster.advance;
    const line_h = raster.ascent - raster.descent;
    const wi: i32 = @intCast(W);
    const hi: i32 = @intCast(H);
    ui.item_h = line_h + 10;
    const w = @min(wi, cols * adv + 2 * pad + 16);
    const h = ui.itemY(ui.n) + pad;
    const x = @max(0, @min(ui.x, wi - w - 2));
    const y = @max(0, @min(ui.y, hi - h - 2));
    ui.rect = .{ x, y, w, h };

    const u32px: [*]u32 = @ptrCast(@alignCast(buf.ptr));
    var canvas = paint.Canvas.initRgba8(u32px[0 .. @as(usize, W) * H], W, H);
    canvas.fillRoundedRect(@floatFromInt(x - 1), @floatFromInt(y - 1), @floatFromInt(w + 2), @floatFromInt(h + 2), 9.0, th.panel_border);
    canvas.fillRoundedRect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h), 8.0, th.panel_bg);
    const sy = y + ui.itemY(ui.win_from) - @divTrunc(sep_h, 2) - 1;
    canvas.fillRoundedRect(@floatFromInt(x + pad + 4), @floatFromInt(sy), @floatFromInt(w - 2 * pad - 8), 1.0, 0, th.divider);
    const s = i18n.tr();
    for (ui.items[0..ui.n], 0..) |it, i| {
        const iy = y + ui.itemY(i);
        const hot = ui.hover != null and ui.hover.? == i;
        if (hot) canvas.fillRoundedRect(@floatFromInt(x + pad), @floatFromInt(iy), @floatFromInt(w - 2 * pad), @floatFromInt(ui.item_h), 5.0, th.surface_hi);
        const label: []const u8 = switch (it) {
            .copy => copyLabel(s, ui.target.copy_kind),
            .select_all => s.menu_select_all,
            .find => s.menu_find,
            .minimize => s.menu_minimize,
            .maximize => if (ui.target.maximized) s.menu_restore else s.menu_maximize,
            .fullscreen => if (ui.target.fullscreen) s.menu_exit_fullscreen else s.menu_fullscreen,
            .close => s.menu_close,
        };
        const keys: []const u8 = switch (it) {
            .copy => mod ++ "C",
            .select_all => mod ++ "A",
            .find => mod ++ "F",
            .minimize, .maximize => "",
            .fullscreen => "f",
            .close => mod ++ "W",
        };
        const base = iy + 5 + raster.ascent;
        const tx = x + pad + 8;
        const kw = @as(i32, @intCast(std.unicode.utf8CountCodepoints(keys) catch keys.len)) * adv;
        _ = overlay_ui.drawMonoText(buf, W, H, raster, tx, base, label, if (hot) th.accent_rgb else th.fg, w - 2 * pad - 16);
        _ = overlay_ui.drawMonoText(buf, W, H, raster, x + w - pad - 8 - kw, base, keys, th.dim, kw + adv);
    }
}

fn copyLabel(s: *const i18n.Strings, kind: CopyKind) []const u8 {
    return switch (kind) {
        .copy => s.menu_copy,
        .copy_all => s.menu_copy_all,
        .copy_link => s.menu_copy_link,
        .copy_page => s.menu_copy_page,
        .copy_image => s.menu_copy_image,
        .copy_path => s.menu_copy_path,
    };
}

// Verifica in compilazione che ogni voce + scorciatoia entri in `cols` per tutte le lingue.
comptime {
    @setEvalBranchQuota(50_000);
    const short_max = (std.unicode.utf8CountCodepoints(mod ++ "C") catch unreachable) + 2;
    const info = @typeInfo(i18n.Lang).@"enum";
    for (info.field_names, info.field_values) |name, val| {
        const s = i18n.table(@fromBackingInt(@intCast(val)));
        const labels = [_][]const u8{
            s.menu_copy,            s.menu_copy_all,  s.menu_copy_link,  s.menu_copy_page,
            s.menu_copy_image,      s.menu_copy_path, s.menu_select_all, s.menu_find,
            s.menu_minimize,        s.menu_maximize,  s.menu_restore,    s.menu_fullscreen,
            s.menu_exit_fullscreen, s.menu_close,
        };
        for (labels) |lbl| {
            const len = std.unicode.utf8CountCodepoints(lbl) catch unreachable;
            if (len + short_max > cols) @compileError("voce menu troppo lunga (" ++ name ++ "): " ++ lbl);
        }
    }
}
