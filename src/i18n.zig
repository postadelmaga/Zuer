//! Internazionalizzazione di Zuer: lingua dell'interfaccia decisa UNA sola volta
//! all'avvio (prima di creare thread o finestra), tabelle di testi controllate in
//! compilazione (nessun valore predefinito: un campo mancante rompe la build) e
//! helper di formattazione con `inline else` su `Lang`.
//!
//! Priorità della scelta della lingua:
//!   1. `ZUER_LANG` se impostata e valida (`it`, `en`, o tag completo come `it-IT`);
//!   2. lingue preferite dal sistema via `zicro.locale`;
//!   3. inglese (predefinito).

const std = @import("std");
const zicro = @import("zicro");

/// Lingue supportate dall'interfaccia. L'ordine corrisponde a `supported_tags`
/// e al valore `lang` passato ai plugin (vedi `HostServices`).
pub const Lang = enum(u8) {
    it = 0,
    en = 1,
};

pub const default_lang: Lang = .en;
pub const supported_tags = [_][]const u8{ "it", "en" };

comptime {
    if (@typeInfo(Lang).@"enum".field_names.len != supported_tags.len) {
        @compileError("supported_tags deve coincidere 1:1 con i valori di Lang");
    }
}

/// Coppia di testi per i plurali (uno / molti): niente frasi montate a pezzi.
/// Nessun valore predefinito: omettere `one` o `other` rompe la compilazione.
pub const Plural = struct {
    one: []const u8,
    other: []const u8,
};

/// Tutti i testi dell'interfaccia. Nessun campo ha un valore predefinito:
/// omettere un testo in `i18n_it.zig` o `i18n_en.zig` è un errore di compilazione.
pub const Strings = struct {
    // Menu del tasto destro (`context_menu.zig`)
    menu_copy: []const u8,
    menu_copy_all: []const u8,
    menu_copy_link: []const u8,
    menu_copy_page: []const u8,
    menu_copy_image: []const u8,
    menu_copy_path: []const u8,
    menu_select_all: []const u8,
    menu_find: []const u8,
    menu_minimize: []const u8,
    menu_maximize: []const u8,
    menu_restore: []const u8,
    menu_fullscreen: []const u8,
    menu_exit_fullscreen: []const u8,
    menu_close: []const u8,

    // Guida dei tasti (`help_popup.zig`): titoli sezione
    help_sec_everywhere: []const u8,
    help_sec_media: []const u8,
    help_sec_docs: []const u8,
    help_sec_youtube: []const u8,
    help_sec_explorer: []const u8,

    // Guida dei tasti: nomi dei tasti dipendenti dalla lingua
    help_key_home_end: []const u8,
    help_key_zoom: []const u8,
    help_key_click_name: []const u8,
    help_key_right_click: []const u8,
    help_key_space: []const u8,
    help_key_page_up_down: []const u8,
    help_key_click_pdf_page: []const u8,
    help_key_enter_shift_enter: []const u8,
    help_key_enter_esc: []const u8,
    help_key_arrows_pg: []const u8,
    help_key_enter: []const u8,
    /// Parte dopo il modificatore (`Ctrl+` / `⌘`) nella voce coda YouTube.
    help_key_enter_right: []const u8,
    help_key_arrows_enter: []const u8,

    // Guida dei tasti: descrizioni
    help_desc_prev_next_file: []const u8,
    help_desc_file_or_pdf_page: []const u8,
    help_desc_start_end: []const u8,
    help_desc_zoom: []const u8,
    help_desc_fit_actual: []const u8,
    help_desc_rotate_fullscreen: []const u8,
    help_desc_theme: []const u8,
    help_desc_info_help: []const u8,
    help_desc_explorer_youtube: []const u8,
    help_desc_copy_print: []const u8,
    help_desc_reveal: []const u8,
    help_desc_menu_drag: []const u8,
    help_desc_close: []const u8,
    help_desc_play_pause: []const u8,
    help_desc_seek: []const u8,
    help_desc_pitch_step: []const u8,
    help_desc_pitch_reset: []const u8,
    help_desc_audio_video: []const u8,
    help_desc_yt_sub_queue_web: []const u8,
    help_desc_scroll_page: []const u8,
    help_desc_jump_pdf_page: []const u8,
    help_desc_find: []const u8,
    help_desc_next_prev_match: []const u8,
    help_desc_select_all: []const u8,
    help_desc_md_back: []const u8,
    help_desc_alpha_voxel: []const u8,
    help_desc_archive_open_list: []const u8,
    help_desc_yt_pick: []const u8,
    help_desc_yt_search_open: []const u8,
    help_desc_yt_queue_toggle: []const u8,
    help_desc_open_browser: []const u8,
    help_desc_explorer_pick: []const u8,
    help_desc_explorer_filter: []const u8,
    help_desc_parent_dir: []const u8,

    // Piè di pagina guida (toggle aggiornamenti)
    help_updates_off: []const u8,
    help_updates_yes: []const u8,
    help_updates_no: []const u8,
};

pub const Field = std.meta.FieldEnum(Strings);

/// Restituisce la tabella costante per la lingua `l` nota in compilazione.
pub fn table(comptime l: Lang) Strings {
    return switch (l) {
        .it => @import("i18n_it.zig").strings,
        .en => @import("i18n_en.zig").strings,
    };
}

// Verifica a comptime che entrambe le tabelle siano analizzate e complete.
comptime {
    for (@typeInfo(Lang).@"enum".field_values) |val| {
        const l: Lang = @fromBackingInt(@intCast(val));
        _ = table(l);
    }
}

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

var current_lang: Lang = default_lang;
var initialized: bool = false;

/// Interpreta il valore di `ZUER_LANG` (`it`, `en`, o un tag come `it-IT`).
/// Ritorna `null` se vuoto o non corrisponde a una lingua supportata.
pub fn parseEnv(raw: []const u8) ?Lang {
    var buf: [64]u8 = undefined;
    const tag = zicro.locale.parseTag(raw, &buf) orelse return null;
    const idx = zicro.locale.choose(&.{tag}, &supported_tags) orelse return null;
    return @fromBackingInt(@intCast(idx));
}

/// Risolve la lingua secondo la priorità: `env_lang` valida → `sys_tags` → inglese.
pub fn resolve(env_lang: ?[]const u8, sys_tags: []const []const u8) Lang {
    if (env_lang) |raw| {
        if (parseEnv(raw)) |l| return l;
    }
    if (zicro.locale.choose(sys_tags, &supported_tags)) |idx| {
        return @fromBackingInt(@intCast(idx));
    }
    return default_lang;
}

/// Decide la lingua UNA volta sola all'avvio, prima di creare thread e finestra.
/// Chiamate successive sono no-op.
pub fn init() void {
    if (initialized) return;
    initialized = true;
    const env_val: ?[]const u8 = if (getenv("ZUER_LANG")) |p| std.mem.span(p) else null;
    var tag_slots: [16][]const u8 = undefined;
    var buf: [256]u8 = undefined;
    const sys = zicro.locale.preferred(&tag_slots, &buf);
    current_lang = resolve(env_val, sys);
}

/// Lingua attiva (immutabile dopo `init`).
pub fn lang() Lang {
    return current_lang;
}

/// Tabella testi della lingua attiva (per stringhe senza segnaposto).
pub fn tr() *const Strings {
    return trLang(current_lang);
}

pub fn trLang(l: Lang) *const Strings {
    return switch (l) {
        inline else => |cl| &comptime table(cl),
    };
}

/// Sceglie forma singolare (`n == 1`) o plurale da una coppia `Plural`.
pub fn pickPlural(p: Plural, n: anytype) []const u8 {
    return if (n == 1) p.one else p.other;
}

/// Helper generici di formattazione per qualunque tabella `tableFn(comptime Lang) T`,
/// così `std.fmt` riceve sempre un formato noto in compilazione (`inline else`).
pub fn fmtBuf(comptime tableFn: anytype, l: Lang, buf: []u8, comptime field: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return switch (l) {
        inline else => |cl| std.fmt.bufPrint(buf, @field(comptime tableFn(cl), @tagName(field)), args),
    };
}

pub fn fmtAlloc(comptime tableFn: anytype, l: Lang, allocator: std.mem.Allocator, comptime field: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return switch (l) {
        inline else => |cl| std.fmt.allocPrint(allocator, @field(comptime tableFn(cl), @tagName(field)), args),
    };
}

pub fn fmtBufPlural(comptime tableFn: anytype, l: Lang, buf: []u8, comptime field: anytype, n: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return switch (l) {
        inline else => |cl| {
            const p: Plural = @field(comptime tableFn(cl), @tagName(field));
            return if (n == 1)
                std.fmt.bufPrint(buf, p.one, args)
            else
                std.fmt.bufPrint(buf, p.other, args);
        },
    };
}

pub fn fmtAllocPlural(comptime tableFn: anytype, l: Lang, allocator: std.mem.Allocator, comptime field: anytype, n: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return switch (l) {
        inline else => |cl| {
            const p: Plural = @field(comptime tableFn(cl), @tagName(field));
            return if (n == 1)
                std.fmt.allocPrint(allocator, p.one, args)
            else
                std.fmt.allocPrint(allocator, p.other, args);
        },
    };
}

pub fn fmtPluginError(
    comptime tableFn: anytype,
    comptime pluginErrorFn: anytype,
    l: Lang,
    allocator: std.mem.Allocator,
    comptime field: anytype,
    args: anytype,
) @TypeOf(pluginErrorFn(allocator, "", .{})) {
    return switch (l) {
        inline else => |cl| pluginErrorFn(allocator, @field(comptime tableFn(cl), @tagName(field)), args),
    };
}

pub fn bufPrint(buf: []u8, comptime field: Field, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBuf(table, current_lang, buf, field, args);
}

pub fn bufPrintLang(l: Lang, buf: []u8, comptime field: Field, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBuf(table, l, buf, field, args);
}

pub fn allocPrint(allocator: std.mem.Allocator, comptime field: Field, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAlloc(table, current_lang, allocator, field, args);
}

pub fn allocPrintLang(l: Lang, allocator: std.mem.Allocator, comptime field: Field, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAlloc(table, l, allocator, field, args);
}

pub fn bufPrintPlural(buf: []u8, comptime field: Field, n: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBufPlural(table, current_lang, buf, field, n, args);
}

pub fn bufPrintPluralLang(l: Lang, buf: []u8, comptime field: Field, n: anytype, args: anytype) std.fmt.BufPrintError![]u8 {
    return fmtBufPlural(table, l, buf, field, n, args);
}

pub fn allocPrintPlural(allocator: std.mem.Allocator, comptime field: Field, n: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAllocPlural(table, current_lang, allocator, field, n, args);
}

pub fn allocPrintPluralLang(l: Lang, allocator: std.mem.Allocator, comptime field: Field, n: anytype, args: anytype) std.mem.Allocator.Error![]u8 {
    return fmtAllocPlural(table, l, allocator, field, n, args);
}

pub fn pluginError(
    comptime pluginErrorFn: anytype,
    allocator: std.mem.Allocator,
    comptime field: Field,
    args: anytype,
) @TypeOf(pluginErrorFn(allocator, "", .{})) {
    return fmtPluginError(table, pluginErrorFn, current_lang, allocator, field, args);
}

pub fn pluginErrorLang(
    comptime pluginErrorFn: anytype,
    l: Lang,
    allocator: std.mem.Allocator,
    comptime field: Field,
    args: anytype,
) @TypeOf(pluginErrorFn(allocator, "", .{})) {
    return fmtPluginError(table, pluginErrorFn, l, allocator, field, args);
}

// ── Test unitari ────────────────────────────────────────────────────────────

test "parseEnv e resolve: ZUER_LANG, poi sistema, poi inglese" {
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it"));
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it-CH"));
    try std.testing.expectEqual(@as(?Lang, .it), parseEnv("it_IT.UTF-8"));
    try std.testing.expectEqual(@as(?Lang, .en), parseEnv("en"));
    try std.testing.expectEqual(@as(?Lang, .en), parseEnv("EN_US"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv("fr"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv("C"));
    try std.testing.expectEqual(@as(?Lang, null), parseEnv(""));

    // ZUER_LANG valida vince sul sistema.
    try std.testing.expectEqual(Lang.en, resolve("en", &.{"it-IT"}));
    try std.testing.expectEqual(Lang.it, resolve("it", &.{"en-US"}));
    // ZUER_LANG non valida lascia decidere al sistema.
    try std.testing.expectEqual(Lang.it, resolve("fr", &.{ "de-DE", "it-CH" }));
    try std.testing.expectEqual(Lang.en, resolve("", &.{"en-GB"}));
    // Nessuna lingua supportata dal sistema → inglese.
    try std.testing.expectEqual(Lang.en, resolve(null, &.{ "de-DE", "fr-FR" }));
    try std.testing.expectEqual(Lang.en, resolve(null, &.{}));
}

test "helper di formattazione con inline else, segnaposto con nome e plurali" {
    const Demo = struct {
        reordered: []const u8,
        pages: Plural,
        err_msg: []const u8,
    };
    const demoTable = struct {
        fn get(comptime l: Lang) Demo {
            return switch (l) {
                .it => .{
                    .reordered = "Pagina {[cur]d} di {[tot]d} ({[name]s})",
                    .pages = .{ .one = "{d} pagina", .other = "{d} pagine" },
                    .err_msg = "Impossibile aprire {s}",
                },
                .en => .{
                    .reordered = "{[name]s}: {[cur]d}/{[tot]d}",
                    .pages = .{ .one = "{d} page", .other = "{d} pages" },
                    .err_msg = "Cannot open {s}",
                },
            };
        }
    }.get;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Pagina 2 di 5 (doc.pdf)",
        try fmtBuf(demoTable, .it, &buf, .reordered, .{ .cur = @as(u32, 2), .tot = @as(u32, 5), .name = "doc.pdf" }),
    );
    try std.testing.expectEqualStrings(
        "doc.pdf: 2/5",
        try fmtBuf(demoTable, .en, &buf, .reordered, .{ .cur = @as(u32, 2), .tot = @as(u32, 5), .name = "doc.pdf" }),
    );
    try std.testing.expectEqualStrings("1 pagina", try fmtBufPlural(demoTable, .it, &buf, .pages, 1, .{@as(u32, 1)}));
    try std.testing.expectEqualStrings("3 pagine", try fmtBufPlural(demoTable, .it, &buf, .pages, 3, .{@as(u32, 3)}));
    try std.testing.expectEqualStrings("1 page", try fmtBufPlural(demoTable, .en, &buf, .pages, 1, .{@as(u32, 1)}));
    try std.testing.expectEqualStrings("0 pages", try fmtBufPlural(demoTable, .en, &buf, .pages, 0, .{@as(u32, 0)}));

    const alloc = std.testing.allocator;
    const s = try fmtAlloc(demoTable, .en, alloc, .reordered, .{ .cur = @as(u32, 1), .tot = @as(u32, 4), .name = "a.txt" });
    defer alloc.free(s);
    try std.testing.expectEqualStrings("a.txt: 1/4", s);

    const FakeDecoded = struct { err: []const u8 };
    const fakePluginError = struct {
        fn make(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) FakeDecoded {
            return .{ .err = std.fmt.allocPrint(a, fmt, args) catch "" };
        }
    }.make;
    const dec_err = fmtPluginError(demoTable, fakePluginError, .en, alloc, .err_msg, .{"x.bin"});
    defer alloc.free(dec_err.err);
    try std.testing.expectEqualStrings("Cannot open x.bin", dec_err.err);
}
