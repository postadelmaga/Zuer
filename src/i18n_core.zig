//! Nucleo minimo dell'internazionalizzazione, privo di dipendenze (solo `std`):
//! nessuna dipendenza da `zicro` né dalle tabelle della GUI, così può essere
//! esposto dal modulo `decoder` e usato sia dall'host (`i18n.zig`) sia dai
//! plugin dinamici e dai decoder linkati su Android.

const std = @import("std");

/// Lingue supportate dall'interfaccia e dai decoder. L'ordine corrisponde a
/// `supported_tags` e al valore `lang` passato ai plugin (vedi `HostServices`).
pub const Lang = enum(u8) {
    it = 0,
    en = 1,

    /// Converte un byte ABI (`HostServices.lang`) in `Lang`; valori sconosciuti
    /// ricadono su `default_lang` (inglese).
    pub fn fromByte(v: u8) Lang {
        return switch (v) {
            @backingInt(Lang.it) => .it,
            @backingInt(Lang.en) => .en,
            else => default_lang,
        };
    }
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

test "Lang.fromByte e helper di formattazione con inline else, segnaposto con nome e plurali" {
    try std.testing.expectEqual(Lang.it, Lang.fromByte(0));
    try std.testing.expectEqual(Lang.en, Lang.fromByte(1));
    try std.testing.expectEqual(Lang.en, Lang.fromByte(2));
    try std.testing.expectEqual(Lang.en, Lang.fromByte(255));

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
