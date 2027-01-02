//! Radice unica dei test unitari del nucleo (`zig build test`).
//! Raccoglie tutti i moduli senza dipendenze C dedicate in un solo eseguibile
//! di test, evitando decine di compilazioni e link separati.

test {
    _ = @import("aspect_fit.zig");
    _ = @import("bsdtar_extract.zig");
    _ = @import("capped_allocator.zig");
    _ = @import("compose.zig");
    _ = @import("dbus.zig");
    _ = @import("decoder.zig");
    _ = @import("decoder_abi.zig");
    _ = @import("decoders/exif.zig");
    _ = @import("decoders/fit.zig");
    _ = @import("decoders/icc.zig");
    _ = @import("decoders/pdf_doc_cache.zig");
    _ = @import("detect.zig");
    _ = @import("dir_match.zig");
    _ = @import("diskcache.zig");
    _ = @import("doc_search.zig");
    _ = @import("extract_cache.zig");
    _ = @import("follow.zig");
    _ = @import("formats.zig");
    _ = @import("fragment.zig");
    _ = @import("highlight.zig");
    _ = @import("hires.zig");
    _ = @import("hud.zig");
    _ = @import("hwdec_caps.zig");
    _ = @import("i18n.zig");
    _ = @import("image_gpu.zig");
    _ = @import("info_format.zig");
    _ = @import("md_layout.zig");
    _ = @import("md_link.zig");
    _ = @import("md_parse.zig");
    _ = @import("meshcache.zig");
    _ = @import("pdf_writer.zig");
    _ = @import("pitch_shift.zig");
    _ = @import("png_encode.zig");
    _ = @import("print_pdf.zig");
    _ = @import("proc.zig");
    _ = @import("recent.zig");
    _ = @import("renderer/mesh_math.zig");
    _ = @import("reveal.zig");
    _ = @import("scheduler.zig");
    _ = @import("table_render.zig");
    _ = @import("text_render.zig");
    _ = @import("text_sanitize.zig");
    _ = @import("theme_pref.zig");
    _ = @import("thumbs.zig");
    _ = @import("ui_theme.zig");
    _ = @import("unicode_path.zig");
    _ = @import("updater.zig");
    _ = @import("updater_apply.zig");
    _ = @import("updater_net.zig");
    _ = @import("utf8_lossy.zig");
    _ = @import("vtcache.zig");
    _ = @import("vtex.zig");
    _ = @import("wake.zig");
    _ = @import("yt_queue.zig");
    _ = @import("yt_state.zig");
    _ = @import("yt_vtt.zig");
    _ = @import("ytdlp.zig");
}
