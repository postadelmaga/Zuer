# Changelog

Full notes for the current release are in [RELEASE.md](RELEASE.md). The numbering restarted at
0.1.0 on 2026-11-12, after versions 1.0.0 to 1.1.5 were withdrawn, so 0.1.0 comes **after**
1.1.5.

The original notes, in Italian, are in the git history:
`git show 2d746b2:docs/rilasci/RELEASE-1.1.0.md`.

## 0.5.1 — 2027-01-02

**New**

- The interface is in English or Italian, following the system language. Every other language
  gets English.
- Right-click menu: copy, select all, find and the window commands.

**Better**

- Large JPEGs open with less memory on macOS and Windows.
- The Windows installer speaks English too.

**Fixed**

- On Windows, right colors for HEIC and AVIF images, HDR included.
- In the list of an archive, files whose name starts with "TOTALE" or "…" can be opened.

## 0.5.0 — 2027-01-01

**New**

- Start screen with recent files, when Zuer starts without a file.
- Find with `Ctrl+F` in text, code, Markdown, tables and PDFs (not in PDFs on macOS).
- Light and dark theme: follows the system, `t` switches.
- Animated GIF, WebP and APNG, with pause.
- Transparent images, with a choice of backgrounds (`v`).
- Links in Markdown, and `Backspace` to go back.
- `Ctrl+C` copies images and PDF pages as PNG; clicking the file name shows the file in its
  folder.
- Pitch control by semitones (`+` `-` `0` in audio and video).
- Opening single entries from 7z, RAR and other archives; PLY and `.gltf` models.
- File browser: filter, sorting and up to 100,000 entries.
- PDF page jump, and a badge when content is incomplete.
- Automatic updates: on Windows and macOS Zuer can install them, on Linux it tells you.

**Better**

- Images are converted to sRGB from their color profile, HEIC and AVIF included.
- Sharp images and PDFs at deep zoom; on Linux, zooming uses the GPU.
- Faster opening, PDF page changes and thumbnails; quicker response to the first key.
- `-f` reacts at once to file changes and follows log rotation.
- `install.sh` leaves your file associations alone when updating.

**Fixed**

- Many crashes, freezes and memory leaks, especially with damaged or hostile files.
- Files and folders with `#` in the name.
- On Linux, leaving a track no longer freezes the window when there is no audio output.

## 0.4.0 — 2026-11-17

Window shaped like the content, zoom that resizes the window, PDF scrolling, drag and drop,
new YouTube and file browser panels, and faster YouTube.

## 0.3.0 — 2026-11-14

- Printing with `Ctrl+P` or the icon at the top right: PDFs, images, text and Markdown.
- Markdown with real layout: headings, lists, tables, colored code.

## 0.1.2 — 2026-11-14

- The window opens at the right size, with the content ready.
- `i` shows file information.
- New keys: `Home`/`End`, `Shift`+`←`/`→` (30 seconds), `Ctrl+W` and `Ctrl+Q`. `Esc` closes one
  thing at a time. `+` and `-` follow the keyboard layout.

## 0.1.1 — 2026-11-13

- `.deb` package for Ubuntu 26.04.
- macOS: files with accented names open from Finder; video without hardware decoding works.
- Symbolic links appear in the file browser. An error no longer stays in place of a file that
  exists.

## 0.1.0 — 2026-11-12

- macOS: files open from Finder, from "Open with" and from the Dock.
- macOS: the key guide no longer flickers.

## 1.1.5

- macOS: packages really run from macOS 13. They required macOS 15 by mistake.

## 1.1.4

- Package for Intel Macs.
- More formats: RAW photos, JPEG 2000, 7z, RAR, `.doc` and RTF on macOS; WMV, ProRes, WMA, DTS
  and others on Windows and macOS; `.tar.zst` and `.tar.xz` everywhere.
- Hold the right button to move the window.
- YouTube: automatic quality and a queue. `h` shows the keys.

## 1.1.3

- `yt-dlp` is found outside the `PATH` too, and Zuer explains how to install it.
- Editing the text during a YouTube search no longer blocks the next ones.
- macOS: YouTube prefers formats decoded in hardware.

## 1.1.2

- macOS: typing in text fields works, and the window has no title bar, as on Linux.

## 1.1.1

- FFmpeg is built from source with only what Zuer uses: the Windows installer drops from 44 to
  9 MB.
- License notices are included in the packages.
- Fixed the macOS audio clock, seeking backwards in HLS, rounded corners and full screen for
  small videos.

## 1.1.0

- Windows and macOS reach the same features as Linux.
- PDF on Windows; WebP, SVG, ICO, HEIC and AVIF everywhere.
- Windows: WASAPI audio and hardware video decoding. macOS: AV1.
- Better audio and video sync, and less memory.

## 1.0.0

- First stable release, with packages for macOS and Windows.
- PDF, video, audio, 3D and office documents on macOS.
- Zuer starts without Vulkan: only 3D models are unavailable.
