# Architecture

A map of Zuer and the rules that no single file can tell you. Details are in the comment at
the top of each source file. To build Zuer, see [development.md](development.md).

Two front ends share the same decoding and rendering:

```
 zuer (TUI)   tui.zig ── loader.zig ─┐
                                     ├─ decoder.zig ── plugins (decoders/*.zig → .so/.dll):
 zuer-gui     gui.zig ── nav.zig ────┘   registry,       text, csv, markdown, image, glb, mesh,
                                         dispatch,       archive, tar, media, pdf, office
                                         extraction

 GPU rendering:   gpu_renderer.zig (Vulkan) · image_gpu.zig (2D images) · renderer/ · voxel.zig · vtex.zig
 CPU rendering:   text_render.zig · table_render.zig · md_layout.zig · highlight.zig · glyph.zig · compose.zig
 per system:      terminal.zig · clipboard.zig · dynlib.zig · proc.zig · diskcache.zig
                  (window, input and audio: zicro/zrame)
```

## Rules that apply everywhere

- **Content is installed in one place.** Files, neighbor cache, YouTube streams, reopened
  videos and messages all go through `nav.zig`. A preparation step that may fail runs
  outside `shared.mutex` (`PreparedInstall`), then `commitInstallLocked` commits under the
  lock. Only the GPU upload of a mesh can fail at that point.
- **The last request wins.** Every navigation increments `nav.gen`; older work that finishes
  later installs nothing. A background thread that triggers a load checks `nav.gen` in the
  same critical section that queues it.
- **Work to do after a load** (a `#section` anchor, a scroll position) is published with the
  request (`PendingPostLoad`). It is applied only once that content has a layout
  (`text_doc_seq == load_seq`).
- **Read `shared.decoded` outside the lock only with a pin** (`decoded_pin_count`). Whoever
  replaces it puts the old value in `decoded_retired`, freed when the last pin is released.
  `static_pin_pool` does the same for image pixels and mipmaps.
- **The window thread never does long work.** Decoding, external processes and directory
  scans run elsewhere. One exception: opening a file lists its folder.
- **`path#fragment` has a single parser**, `DocTarget` in `fragment.zig` (PDF page, sheet,
  archive entry). A `#` in a file name stays part of the name.
- **Lock order**: `renderer_mutex` may be taken while holding `shared.mutex`, never the
  other way round.

- **Texts the user sees are translated** (`i18n.zig`, `i18n_core.zig`). The language is fixed
  before any thread starts, so reading it needs no lock. Each plugin has its own copy, set by
  the host through `HostServices.lang`. See [Translations](development.md#translations).

## GUI modules

| File | Role |
|---|---|
| `gui.zig` | startup, window, input callbacks and signals |
| `gui_state.zig` | shared state, grouped by lock (`shared`, `nav`, `pf`); the open source is the `Shared.source` union |
| `nav.zig` | files in the folder, loading, neighbor prefetch, installation |
| `input.zig` | keyboard, wheel, mouse, selection, view commands |
| `render_worker.zig` | render loop, one method per kind of content. Presents without copying (`presentRgbaSwap`) and waits for the window to take the frame (`waitFrameTaken`). When idle on Linux it sleeps on `Wake`, with a 50 ms limit |
| `image_gpu.zig`, `render_image_gpu.zig` | 2D images on the GPU, see [below](#images-on-the-gpu) |
| `layout.zig` | from the kind of content to the window's shape, zoom and initial size |
| `compose.zig` | image zoom, rotation without copies, transparency backgrounds, `MipChain`; above 1 MP it splits rows over the scheduler |
| `anim_image.zig`, `anim_ctrl.zig` | streaming playback of GIF, WebP and APNG, 64 MiB cap |
| `hires.zig` | sharp rendering at deep zoom (PDFs, images over 4096 px), 128 MiB cap |
| `text_render.zig`, `table_render.zig` | retained layout, tables, tab bar; only the visible part is painted |
| `follow.zig`, `text_sanitize.zig` | `-f`: `inotify` on Linux, polling elsewhere; detects log rotation by inode |
| `md_parse.zig`, `md_layout.zig`, `highlight.zig`, `md_link.zig` | Markdown: blocks, layout for screen and print, code colors, links |
| `doc_search.zig`, `search_bar.zig` | search: pure engine; bar, worker and jump to a match |
| `hud.zig`, `overlay_ui.zig`, `help_popup.zig`, `info_popup.zig` | fading indicators, shared overlay parts, popups |
| `ui_theme.zig`, `theme_pref.zig`, `dbus.zig` | light and dark palettes, saved preference, system theme detection |
| `home.zig`, `recent.zig` | start screen and recent files (12 at most) |
| `file_explorer.zig`, `thumbs.zig`, `card_grid.zig` | file browser, thumbnails, responsive grid |
| `yt_state.zig`, `yt_backend.zig`, `yt_search.zig`, `yt_queue.zig`, `yt_vtt.zig`, `ytdlp.zig` | YouTube: state, `yt-dlp`, overlay, queue, subtitles |
| `clipboard.zig`, `png_encode.zig`, `reveal.zig` | clipboard, image copy (up to 64 MP), "show in folder" |
| `print.zig`, `print_pdf.zig` | printing |
| `updater*.zig`, `update_popup.zig` | automatic updates, see [below](#automatic-updates) |

The TUI (`main.zig`) is a zicro document: state in `state.zig`, view in `tui.zig`, decoding
on a thread in `loader.zig`. The GUI doesn't follow that model, by choice: its state holds
buffers and layouts too large to clone on every action, and `on_mouse` must know at once
whether an event is its own.

**Search.** Text, Markdown and tables are searched in one pass at `interactive` priority.
PDFs are searched one page at a time at `background` priority, from the current page on, and
the document is released between pages. Results are offsets into the content, so they survive
zooming and resizing. The limit is 100,000 matches.

**Links.** Only `http`, `https` and `mailto` reach the browser: on Windows, `ShellExecute`
would run an `.exe`. Local files open inside Zuer. The hovered link is stored as an index,
never as a pointer into the layout.

## Images on the GPU

On Linux/Wayland, opaque images and PDF pages are drawn by Vulkan while you zoom, pan or
rotate. The picture goes to a dmabuf plane under the window.

- The first frame always comes from the CPU. Vulkan starts on a background thread
  (`ImageGpuPrep`) at the first zoom, for windows of at least 1 MP or images of at least 4 MP.
- Uploading has two phases: `prepareUpload` outside `renderer_mutex`, then a short
  `commitUpload` under it. The texture cap is 128 MiB.
- Plane slots are shared out: 0 for meshes, 1–3 for images, 4–7 for mpv.
- `composeFrame` is the reference and the fallback. Zuer returns to it without a message
  when Vulkan or dmabuf is missing, on transparency, animations, an open PDF search, or an
  error. Failures here never turn off 3D.

## Automatic updates

A dedicated thread checks about 10 seconds after startup, at most once every 24 hours (one
hour after a failure). A cross-process lock avoids parallel checks. The last manifest is
kept on disk and verified again each time, so that every window can show the notice.

1. **Verify.** Ed25519 signature over the raw bytes of `manifest.json`, before parsing it.
   Then name, schema, a strictly newer stable version, system and architecture, and the
   exact expected file name.
2. **Download.** `curl`, HTTPS only, with byte and time limits. Then size and SHA-256.
3. **One window only.** Each window holds a shared lock for its installation. Installing
   needs the exclusive one, checked again just before replacing anything.
4. **Install.**
   - *Windows*: Zuer starts the installer with `/S /UPDATE=<pid>` while holding the file
     open against writes. The installer waits for Zuer to exit, checks disk space and that
     every file is writable, then replaces them and restarts Zuer. Zuer updates itself only
     if it runs from the folder in `HKCU\Software\Zuer\InstallDir`.
   - *macOS*: the new `Zuer.app` is extracted on the same volume and checked (`codesign`,
     bundle ID, version, architecture), then swapped atomically with `renamex_np`. If macOS
     denies permission ("App Management"), the old app stays and Zuer offers the web page.
   - *Linux*: notice only.

The open file is passed to the new version through `<cache>/aggiornamenti/reopen.txt`.
For signing keys, see [development.md](development.md#update-signing-keys).

## Plugins and formats

Decoders are libraries loaded on demand (`libdecoder_<name>.so`, `decoder_<name>.dll`). On
Android they are linked into the APK and go through the same `decoder.decode`.

- **`formats.zig`** is the only table of which plugin opens which extension. Plugin
  extensions, window shape and the packaging lists (`zig build formats-gen`) derive from it.
- **`decoder_abi.zig`** defines the result types (`Decoded`), their C layout and the version:
  `abi_contract` plus a fingerprint of the Zig version, so a mismatched plugin never loads.
  Images are 8-bit non-premultiplied RGBA, aligned to 4. `truncated` says why content is
  incomplete, and the GUI shows a badge.
- **`decoder.zig`** is the host: registry, choice by extension and by content
  (`detect.zig`), extraction from archives (`extract_cache.zig`, `bsdtar_extract.zig`). Every
  decode has a memory cap (`capped_allocator.zig`: 12 times the file, at least 1 GiB; less on
  Android).

**To add a decoder**: a file in `src/decoders/` with `plugin_name`, `pluginDecode` and
`comptime { decoder.exportPlugin(@This()); }`, a row in `formats.zig`, an entry in
`build.zig`. Optional exports:

| Export | Purpose |
|---|---|
| `pluginDecodeCoarse` | quick first version |
| `pluginDecodeHiRes` | re-render at high resolution |
| `plugin_content_prefix` | how many bytes of the file it needs (0 = just the path) |
| `pluginSetHost` | host services: scheduler, process registry |
| `pluginReleaseCache` | free RAM when the kind of file changes, or before `dlclose` |
| `pluginPdfSearchPage` | search in a PDF page: rotated rectangles in 0..1 (Poppler and PDFium, not macOS) |

The host's `io` doesn't work inside a plugin. Files and processes go through two modules:

- **`proc.zig`** is the only place on Unix that starts processes. Always an argv, never a
  shell, with a deadline, an output cap and cancellation. On timeout, or when Zuer exits, the
  whole group dies (a job object on Windows).
- **`diskcache.zig`** handles the per-system folder (`~/.cache/zuer`, `%LOCALAPPDATA%\zuer`),
  atomic writes and LRU caps. It is off on Android.

| Disk cache | Folder | Cap | Key |
|---|---|---|---|
| meshes (`meshcache.zig`) | `mesh/` | 1 GiB | real path; checked by mtime, size and checksum |
| textures (`decoders/texcache.zig`) | `tex/` | 256 MiB | hash of the encoded bytes |
| PDF pages (`decoders/pdf.zig`) | `pdf/` | 256 MiB | path, size, mtime, page, resolution |
| texture tiles (`vtcache.zig`) | `vt/` | 512 MiB | size and hash of the pixels |
| thumbnails (`thumbs.zig`) | `thumbs/` | 128 MiB | real folder, name, mtime, size |
| archive entries (`extract_cache.zig`) | `extract/` | 2 GiB | path and mtime of the archive |

**Open PDFs** (`decoders/pdf_doc_cache.zig`): the last two documents stay in RAM and close
after 15 idle seconds. With Poppler and CoreGraphics the lock covers only the table: whoever
uses a document borrows it exclusively, and a second thread opens its own copy. PDFium isn't
thread-safe, so it runs one call at a time. Leaving a PDF never waits for a render; `dlclose`
does.

## Media

For an audio or video file, the `media` plugin produces only the card (poster, duration,
tags). Playback is a **session**.

- **`video.zig`** opens, closes and advances the session; **`video_ui.zig`** draws controls,
  oscilloscope and subtitles.
- **`video_decoder.zig`** is the common interface: a lock-free SPSC queue (`wake.zig`),
  seeking, size, and an exhaustive union over the two engines. A seek doesn't empty the
  queue: it starts a new generation, and old frames are discarded.
- **mpv** (`engine_mpv.zig`, Linux, preferred) does everything: decoding, audio, clock, sync
  and network. The engine stays alive for the next video.
- **FFmpeg** (`engine_ffmpeg.zig`; Windows, macOS, or Linux without libmpv) decodes ahead on
  a thread. It owns the `AudioPlayer` and its clock, and hands the player over when `v`
  switches to audio only.
- **YouTube**: `yt-dlp` resolves the addresses, and each engine opens separate video and
  audio itself. A stream that drops reopens at the same point with new addresses.
- **MIDI** uses a built-in synth (TinySoundFont).
- **Pitch** is one value, `Shared.audio_pitch`, kept from file to file: `pitch_shift.zig` for
  our audio, `rubberband` or a lavfi chain in mpv, note transposition in MIDI.

## Concurrency

CPU work goes through **one shared scheduler** (`scheduler.zig`):

- Workers start when needed, up to `ZUER_WORKERS`, and exit after 2 idle seconds.
- There are four priorities, with anti-starvation: `critical` (composing the frame),
  `interactive` (the open file), `normal` (thumbnails), `background` (prefetch, PDF search).
- In `parallelFor` the caller works too, and workers give way to more urgent work.
- Plugins receive it as a C table (`HostServices`); without it they use their own threads.
- `beginForeground`/`endForeground` surround a decode the user asked for, so that background
  work steps aside.

Some parts have **their own threads** on purpose: window, render, loader, prefetch and
`follow.zig` (permanent loops); audio, MIDI and video (real time; call
`DeviceOut.interrupt()` before `join`); YouTube, clipboard and browser (they wait for external
processes); writing the mesh cache (in the pool it delayed the foreground file).

Scheduler tests force the order of races with hooks and locks, not with delays.

## File browser thumbnails

1. The scan reads only names, off the window thread, up to 100,000 entries. It raises the
   **generation**, so that work for the previous folder installs nothing.
2. Filtering and sorting change `FxState.visible`, a list of indices: thumbnails stay with
   the right file.
3. One job fills in sizes and dates, reads the disk cache and decodes what is missing,
   visible cards first. It can start a second job (`ZUER_THUMB_JOBS`, 2 by default).
4. While the user opens a file, only one job remains.

At most 96 thumbnails stay in RAM (about 24 MB). Files over 256 MB get none. Only one heavy
decode runs at a time (PDF, video, external tools, files over 8 MiB). A failed decode isn't
retried for 24 hours.

## Files opened by the system

On macOS the path arrives as an event, not in argv. Finder, "Open with" and drag and drop all
end in `file_explorer.openFromSystem`, on the window thread, and behave like
`zuer-gui <path>`. With several files, the last one stays open.

**Errors.** A message (missing file, permissions, failed decode) has `source` = `.message` and
never enters the neighbor cache: a file created later opens normally.

**Accents in another Unicode form** (`unicode_path.zig`). macOS sends decomposed names (NFD),
which a filesystem that compares bytes won't find. Only after `FileNotFound`,
`findEquivalent` lists the folder and takes the entry with the same NFD. If there is more than
one, it picks none (`AmbiguousName`). The tables come from `scripts/gen-unicode-nfd.py`.
