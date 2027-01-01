<img src="icons/png/zuer-128.png" alt="" width="96" align="right">

# Zuer

A fast file viewer written in Zig. Open a file or a folder and see it right away:
documents, spreadsheets, images, video, audio, 3D models and archives.

Zuer runs on **Linux**, **Windows** and **macOS** (Apple Silicon and Intel). The current
release is **0.4.0**; see the [release notes](RELEASE.md).

The app's interface is in Italian, and so are the documents linked from this page.

## What it opens

- **Text and code**, including Markdown
- **Tables**: CSV, Excel (`.xlsx`), OpenDocument (`.ods`)
- **Documents**: PDF, Word (`.docx`), PowerPoint (`.pptx`), OpenDocument (`.odt`, `.odp`)
- **Images**: PNG, JPEG, WebP, GIF, SVG, HEIC, AVIF, TIFF, camera RAW and more
- **Video and audio**: MP4, MKV, WebM, MOV, AVI, MP3, FLAC, WAV, Ogg, MIDI and many more
- **3D models**: OBJ, STL, glTF/GLB, PLY
- **Archives**: ZIP, TAR (compressed or not), 7z, RAR, ISO and more. Zuer lists the
  contents, and opens single files from ZIP and TAR
- **YouTube**: search and watch, if [yt-dlp](https://github.com/yt-dlp/yt-dlp) is installed

Zuer recognizes common formats by their content, even when the extension is missing or
wrong. The full list, with the differences between systems, is in
[docs/formati.md](docs/formati.md).

## Download

Get a package from the [releases page](https://github.com/postadelmaga/Zuer/releases):

| System | File |
|---|---|
| macOS 13 or later, Apple chip (M1, M2…) | `zuer-<version>-macos-arm64.tar.gz` |
| macOS 13 or later, Intel | `zuer-<version>-macos-x86_64.tar.gz` |
| Windows 10/11 (x64) | `zuer-<version>-windows-x64-setup.exe` |
| Ubuntu 26.04 LTS (x64) | `zuer-<version>-ubuntu26.04-amd64.deb` |
| Other Linux distributions | [build from source](#building-on-linux) |

On Ubuntu, install it with `sudo apt install ./zuer-<version>-ubuntu26.04-amd64.deb`.

The packages are not signed with an Apple or Microsoft certificate, so your system warns
you the first time. To open Zuer on macOS:

- **macOS 15 or later**: open Zuer and dismiss the warning. Then go to System Settings →
  Privacy & Security and choose **Open Anyway**.
- **macOS 13 and 14**: right-click `Zuer.app`, then choose **Open**.

On Windows, if SmartScreen appears, choose **More info**, then **Run anyway**.

On Windows and macOS, Zuer appears under "Open with" and leaves your default apps alone.
On Linux, the first run of `install.sh` makes it the default for images, text, CSV,
Markdown, 3D models and ZIP files. Later runs leave your choices as they are.

## Usage

```sh
zuer-gui photo.jpg       # open a file in a window
zuer-gui ~/Pictures/     # open a folder and move from file to file
zuer table.csv           # view in the terminal (Linux only)
```

With no arguments, `zuer-gui` opens a start screen with your recent files. You can also
drop a file or a folder onto the window.

Press `h` to see all the keys. On macOS, use `⌘` instead of `Ctrl`.

| Key | Action |
|---|---|
| `↑` `↓` | previous or next file in the folder |
| `←` `→` | page in PDFs, ±5 seconds in video and audio, otherwise change file |
| `Home` `End` | start or end of the document, otherwise first or last file |
| `PgUp` `PgDn`, mouse wheel | scroll text |
| `+` `-` `0` | zoom; `0` switches between fit and actual size |
| `+` `-` `0` in video and audio | pitch up or down by a semitone; `0` resets it |
| `r` `f` | rotate, full screen |
| `Space` | play or pause video, audio and animated images |
| `v` | background of transparent images; audio only in videos; voxels in 3D models |
| `i` `t` | file information, light or dark theme |
| `e` `y` | file browser, YouTube search |
| `Ctrl+F` | find in text, code, Markdown, tables and PDFs (not in PDFs on macOS); `Enter` and `Shift+Enter` move between matches |
| `Ctrl+C` | copy the selected text, the image or PDF page as PNG, the YouTube link or the file path |
| `Ctrl+P` | print PDFs, images, text and Markdown |
| `Backspace` | go back after following a link in Markdown |
| `Esc` | close the open panel, leave full screen, then quit |

With the mouse:

- Click the file name at the top right to show the file in its folder.
- Click the page number of a PDF to jump to a page.
- Click links in Markdown to open web pages, local files and sections.
- Hold the right button and drag to move the window.

## Updates

*Available from the release after 0.4.0.*

Zuer checks GitHub for a new release about 10 seconds after it starts, at most once every
24 hours. When there is one, a small button appears next to the file name and a line on
the start screen. Nothing is installed until you ask.

- **Windows and macOS**: Zuer downloads the update, checks its signature, installs it and
  reopens the same file. If it can't replace itself, it links to the download page.
- **Linux**: Zuer links to the download page.

The check only downloads two small files from GitHub. Zuer doesn't send its version or
any identifier.

To turn it off, press `h` and click **Controllo aggiornamenti** ("Check for updates"), or
set `ZUER_NO_UPDATE_CHECK=1`. Packagers can build with `-Dupdate-check=false`.

## Building on Linux

You need **Zig 0.17**, `glslc` (from shaderc) and the
[Zicro](https://github.com/postadelmaga/zicro) framework in a folder named `Zicro` next to
this one. Use the Zicro commit written in [`.github/zicro.ref`](.github/zicro.ref).

```sh
zig build -Doptimize=ReleaseFast   # build
./install.sh                       # build and install into ~/.local/bin, with file associations
./install.sh --uninstall           # uninstall
```

More for developers, in Italian:

- [docs/sviluppo.md](docs/sviluppo.md): system dependencies, Windows and macOS builds,
  options and tools
- [docs/architettura.md](docs/architettura.md): how Zuer works inside
- [docs/roadmap.md](docs/roadmap.md): what comes next

## License

Copyright © 2026 Francesco Magazzù. Zuer is free software under the **GNU Affero General
Public License v3.0 or later** ([LICENSE](LICENSE)). Third-party components and their
licenses are listed in [docs/sviluppo.md](docs/sviluppo.md#componenti-di-terze-parti) for
the source code and in [RELEASE.md](RELEASE.md) for the packages.

`SPDX-License-Identifier: AGPL-3.0-or-later`
