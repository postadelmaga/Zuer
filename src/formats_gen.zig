//! Generatore host-native delle liste di estensioni e tipi MIME per gli script
//! di packaging (`build-macos-bundle.sh`, `build-windows-installer.sh`,
//! `build-deb.sh`, `install.sh`), a partire dall'unica sorgente `src/formats.zig`.
//!
//! Compilato sempre per l'host (`b.graph.host` in `build.zig`), così gli script
//! di cross-build (Windows/macOS da Linux) lo invocano direttamente emettendo
//! le liste della piattaforma di destinazione:
//!   zig build formats-gen -- macos-exts [--no-media]
//!   zig build formats-gen -- windows-exts [--no-media]
//!   zig build formats-gen -- desktop-mimes
//!   zig build formats-gen -- xdg-default-mimes

const std = @import("std");
const formats = @import("formats.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.skip();

    const cmd = args.next() orelse {
        usage();
        return error.InvalidArguments;
    };
    var include_media = true;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--no-media")) {
            include_media = false;
        } else {
            usage();
            return error.InvalidArguments;
        }
    }

    var buf: [16384]u8 = undefined;
    var out_file = std.Io.File.stdout();
    var out_writer = out_file.writer(init.io, &buf);
    const w = &out_writer.interface;

    if (std.mem.eql(u8, cmd, "macos-exts")) {
        try formats.writePlatformExts(w, .macos, include_media);
    } else if (std.mem.eql(u8, cmd, "windows-exts")) {
        try formats.writePlatformExts(w, .windows, include_media);
    } else if (std.mem.eql(u8, cmd, "desktop-mimes")) {
        try formats.writeDesktopMimes(w);
        try w.writeByte('\n');
    } else if (std.mem.eql(u8, cmd, "xdg-default-mimes")) {
        try formats.writeXdgDefaultMimes(w);
        try w.writeByte('\n');
    } else {
        usage();
        return error.InvalidArguments;
    }
    try w.flush();
}

fn usage() void {
    std.debug.print(
        "uso: formats-gen <macos-exts|windows-exts|desktop-mimes|xdg-default-mimes> [--no-media]\n",
        .{},
    );
}
