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

/// Lingua attiva di questo binario. L'host la decide una volta all'avvio (`i18n.init`),
/// prima di creare thread. Un plugin ha una copia sua di questa variabile: la riceve
/// dall'host con `HostServices.lang`, prima di qualunque decodifica.
pub var active: Lang = default_lang;

/// Un testo nelle due lingue, scritto dove serve. Lo usano i decoder, la TUI e gli errori
/// lontani dall'interfaccia; i testi della GUI stanno nelle tabelle `i18n_it.zig` e
/// `i18n_en.zig`. Un campo per lingua, col nome di `Lang`: una lingua che manca è un
/// errore di compilazione. In un formato, se l'ordine dei valori cambia da una lingua
/// all'altra servono i segnaposto con nome.
pub const Msg = struct {
    it: []const u8,
    en: []const u8,

    pub fn in(comptime m: Msg, comptime l: Lang) []const u8 {
        return @field(m, @tagName(l));
    }

    /// Nella lingua attiva, per un testo scelto durante l'esecuzione (elementi di tabelle).
    pub fn text(m: Msg) []const u8 {
        return switch (active) {
            inline else => |l| @field(m, @tagName(l)),
        };
    }
};

/// `m` nella lingua attiva.
pub fn tr(comptime m: Msg) []const u8 {
    return switch (active) {
        inline else => |l| comptime m.in(l),
    };
}

pub fn allocTr(allocator: std.mem.Allocator, comptime m: Msg, args: anytype) std.mem.Allocator.Error![]u8 {
    return switch (active) {
        inline else => |l| std.fmt.allocPrint(allocator, comptime m.in(l), args),
    };
}

/// Come `allocTr`, scegliendo fra singolare e plurale.
pub fn allocTrN(allocator: std.mem.Allocator, n: u64, comptime one: Msg, comptime other: Msg, args: anytype) std.mem.Allocator.Error![]u8 {
    return if (n == 1) allocTr(allocator, one, args) else allocTr(allocator, other, args);
}

pub fn bufTr(buf: []u8, comptime m: Msg, args: anytype) std.fmt.BufPrintError![]u8 {
    return switch (active) {
        inline else => |l| std.fmt.bufPrint(buf, comptime m.in(l), args),
    };
}

pub fn printTr(w: *std.Io.Writer, comptime m: Msg, args: anytype) std.Io.Writer.Error!void {
    return switch (active) {
        inline else => |l| w.print(comptime m.in(l), args),
    };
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
                },
                .en => .{
                    .reordered = "{[name]s}: {[cur]d}/{[tot]d}",
                    .pages = .{ .one = "{d} page", .other = "{d} pages" },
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
}
