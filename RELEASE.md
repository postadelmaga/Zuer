# Zuer 0.5.1

## What's new since 0.5.0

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

On Windows and macOS, Zuer 0.5.0 offers this update by itself within a day. From 0.4.0 or
earlier, download the package below.

## Packages

| System | File |
|---|---|
| macOS 13 or later, Apple Silicon | `zuer-0.5.1-macos-arm64.tar.gz` |
| macOS 13 or later, Intel | `zuer-0.5.1-macos-x86_64.tar.gz` |
| Windows 10/11, x64 | `zuer-0.5.1-windows-x64-setup.exe` |
| Ubuntu 26.04 LTS, x64 | `zuer-0.5.1-ubuntu26.04-amd64.deb` |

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

Run `sudo apt install ./zuer-0.5.1-ubuntu26.04-amd64.deb`. It works only on Ubuntu 26.04. To
uninstall, run `sudo apt remove zuer`.

### Checking the download

In the folder with the files:

- Linux: `sha256sum -c SHA256SUMS --ignore-missing`
- macOS: `shasum -a 256 -c SHA256SUMS`
- Windows: compare with `Get-FileHash .\zuer-0.5.1-windows-x64-setup.exe`

### Cache and licenses

Zuer keeps a cache in `~/.cache/zuer` (`%LOCALAPPDATA%\zuer` on Windows). You can delete it at
any time.

Zuer is licensed under AGPL-3.0-or-later. Its source is the `v0.5.1` tag. Every package
includes the license texts of the third-party components, also listed in
[THIRD-PARTY-NOTICES.txt](https://github.com/postadelmaga/Zuer/blob/v0.5.1/THIRD-PARTY-NOTICES.txt).
FFmpeg comes with its exact commit and build options in `FFmpeg-SOURCE.txt`.
