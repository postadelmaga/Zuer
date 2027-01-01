# Zuer 0.4.0

## What's new since 0.3.0

- **The window takes the shape of the content.** Videos, images and PDF pages keep their
  proportions while you resize, without black bars. Text, tables and 3D models stay free.
- **Zoom resizes the window.** On an image, the wheel or `+`/`-` grows and shrinks the window
  around it. At the edge of the screen, zooming continues inside.
- **PDFs read by scrolling.** In full screen the page fills the width of the screen, and the
  wheel moves on to the next page. Zoom is now `Ctrl` + wheel.
- **Drag and drop.** Drop a file or a folder on the window to open it.
- **New YouTube and file browser panels**, with a queue counter, quality selector, two-line
  titles and file details.
- **Faster YouTube.** The first frame arrives in about 3.5 s instead of 15, subtitles in about
  0.6 s.
- **macOS**: moving between files with the arrows no longer plays the system alert.

Not tested on real machines: drag and drop on Windows and macOS, and the macOS alert fix.

## Packages

| System | File |
|---|---|
| macOS 13 or later, Apple Silicon | `zuer-0.4.0-macos-arm64.tar.gz` |
| macOS 13 or later, Intel | `zuer-0.4.0-macos-x86_64.tar.gz` |
| Windows 10/11, x64 | `zuer-0.4.0-windows-x64-setup.exe` |
| Ubuntu 26.04 LTS, x64 | `zuer-0.4.0-ubuntu26.04-amd64.deb` |

For other Linux distributions, build from
[source](https://github.com/postadelmaga/Zuer#building-on-linux).

The packages are **not signed** with an Apple or Microsoft certificate, so the system warns
you the first time.

### macOS

Extract the archive and drag `Zuer.app` to Applications. To find the right package, open Apple
menu → About This Mac: "Chip Apple M…" means arm64, "Processor Intel" means x86_64. To open it
the first time:

- **macOS 15 or later**: open Zuer and choose **Done** in the warning. Go to System Settings →
  Privacy & Security, choose **Open Anyway** next to the message about Zuer, and confirm.
- **macOS 13 and 14**: right-click `Zuer.app`, then choose **Open** twice.
- From the Terminal, on any version:
  `xattr -dr com.apple.quarantine /Applications/Zuer.app`

To uninstall, delete `Zuer.app`.

### Windows

Run the installer. It installs for the current user, without administrator rights, and doesn't
change your default apps. If SmartScreen appears, choose **More info**, then **Run anyway**.

HEIC and AVIF images need free extensions from the Microsoft Store; Zuer tells you which one is
missing. Without a Vulkan driver, only 3D models don't open.

To uninstall, go to Settings → Installed apps.

### Ubuntu

Run `sudo apt install ./zuer-0.4.0-ubuntu26.04-amd64.deb`. It works only on Ubuntu 26.04. To
uninstall, run `sudo apt remove zuer`.

### Checking the download

In the folder with the files:

- Linux: `sha256sum -c SHA256SUMS --ignore-missing`
- macOS: `shasum -a 256 -c SHA256SUMS`
- Windows: compare with `Get-FileHash .\zuer-0.4.0-windows-x64-setup.exe`

### Cache and licenses

Zuer keeps a cache in `~/.cache/zuer` (`%LOCALAPPDATA%\zuer` on Windows). You can delete it at
any time.

Zuer is licensed under AGPL-3.0-or-later. Its source is the `v0.4.0` tag. Every package
includes the license texts of the third-party components, also listed in
[THIRD-PARTY-NOTICES.txt](https://github.com/postadelmaga/Zuer/blob/v0.4.0/THIRD-PARTY-NOTICES.txt).
FFmpeg comes with its exact commit and build options in `FFmpeg-SOURCE.txt`.
