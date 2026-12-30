//! Tool di sviluppo (step `raster-debug` in build.zig): rende un file col
//! layout ritenuto reale di `text_render` (`layoutDoc` + `paint*Viewport`) e ne
//! scrive il PPM (P6) su stdout, per verificare la resa senza aprire finestre (#69).
//! Uso: zig build raster-debug -- <file> [auto|text|md] [larghezza] [pointsize] [dark|light] [altezza] > out.ppm

const std = @import("std");
const decoder_mod = @import("decoder.zig");
const text_render = @import("text_render.zig");
const table_render = @import("table_render.zig");
const ui_theme = @import("ui_theme.zig");
const compose = @import("compose.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.skip();
    const in_path = args.next() orelse return error.MissingArg;
    const kind = args.next() orelse "auto";
    const width: usize = if (args.next()) |s| std.fmt.parseInt(usize, s, 10) catch 1100 else 1100;
    const pointsize: usize = if (args.next()) |s| std.fmt.parseInt(usize, s, 10) catch 15 else 15;
    const theme_arg = args.next() orelse "dark";
    const height_opt: ?u32 = if (args.next()) |s| std.fmt.parseInt(u32, s, 10) catch null else null;

    const th: *const ui_theme.Theme = if (std.mem.eql(u8, theme_arg, "light")) &ui_theme.light else &ui_theme.dark;
    const name = std.fs.path.basename(in_path);
    const opts = text_render.RenderOpts{ .width = width, .pointsize = pointsize, .theme = th };

    var decoded: decoder_mod.Decoded = if (std.mem.eql(u8, kind, "auto"))
        decoder_mod.decode(in_path, io, gpa)
    else blk: {
        const content = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, std.Io.Limit.limited(10 * 1024 * 1024));
        break :blk if (std.mem.eql(u8, kind, "md"))
            .{ .markdown = .{ .content = content } }
        else
            .{ .text = content };
    };
    defer decoded.deinit(gpa);
    defer decoder_mod.closePluginCache(gpa);
    if (decoded == .err) {
        std.debug.print("raster-debug: decode fallito: {s}\n", .{decoded.err});
        return error.DecodeFailed;
    }

    var cache: text_render.RasterCache = .{};
    defer cache.deinit(gpa);

    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var metrics: text_render.Metrics = undefined;
    var dl = try text_render.layoutDoc(gpa, &cache, &decoded, name, opts, null, &lines, &metrics);
    defer dl.deinit();

    const out_w: u32 = @intCast(if (dl.table != null and height_opt == null) dl.width else width);
    const out_h: u32 = height_opt orelse @intCast(dl.height);
    const rgba = try gpa.alignedAlloc(u8, .@"4", @as(usize, out_w) * out_h * 4);
    defer gpa.free(rgba);

    const geom = compose.textBlitGeom(out_w, out_h, @intCast(dl.width), @intCast(dl.height), 0, 0, out_w, dl.center_min_w);
    if (dl.md != null) {
        try text_render.paintMdViewport(&dl, rgba, out_w, out_h, geom.off_y, geom.x_src, geom.x_dst, th);
    } else if (dl.table) |*tl| {
        try table_render.paintViewport(tl, dl.raster, dl.width, dl.height, rgba, out_w, out_h, geom.off_y, geom.x_src, geom.x_dst, 0, th);
    } else {
        try text_render.paintDocViewport(&dl, decoded.textSlice() orelse "", rgba, out_w, out_h, geom.off_y, geom.x_src, geom.x_dst, th);
    }

    var stdout_buf: [65536]u8 = undefined;
    var stdout_file = std.Io.File.stdout();
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    const w = &stdout_writer.interface;

    try w.print("P6\n{d} {d}\n255\n", .{ out_w, out_h });
    var rgb_chunk: [2048 * 3]u8 = undefined;
    const n_px: usize = @as(usize, out_w) * out_h;
    var px_i: usize = 0;
    while (px_i < n_px) {
        const take: usize = @min(@as(usize, 2048), n_px - px_i);
        for (0..take) |k| {
            const o = (px_i + k) * 4;
            rgb_chunk[k * 3 + 0] = rgba[o + 0];
            rgb_chunk[k * 3 + 1] = rgba[o + 1];
            rgb_chunk[k * 3 + 2] = rgba[o + 2];
        }
        try w.writeAll(rgb_chunk[0 .. take * 3]);
        px_i += take;
    }
    try stdout_writer.flush();
}
