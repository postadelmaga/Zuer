# Building and developing Zuer

To learn how Zuer works inside, see [architecture.md](architecture.md).

## Requirements

- **Zig 0.17** and **glslc** (shaderc)
- **[Zicro](https://github.com/postadelmaga/zicro)**, which includes the window layer zrame,
  in the sibling folder `../Zicro`. CI builds it at the commit in `.github/zicro.ref`
- On **Linux**: Vulkan loader, FFmpeg (pkg-config), `wayland-client`, EGL/GL, GBM (Mesa),
  PipeWire, harfbuzz

These are optional and looked up at run time on Linux:

| Component | Without it |
|---|---|
| `libmpv.so.2` | video uses FFmpeg, without the dmabuf plane |
| `libpoppler-glib` or `pdftoppm` | PDFs don't open; with only `pdftoppm` they can't be searched |
| ImageMagick | no rare image formats (HEIC, AVIF, TIFF, RAW…) |
| `bsdtar` | no 7z, rar, iso and similar |
| `yt-dlp` | no YouTube |
| `wl-copy` (on X11, `xclip` for images) | no copying to the clipboard |
| `xdg-desktop-portal` with Print, or `lp` | no printing |

## Linux

```sh
zig build                          # Debug, for development
zig build -Doptimize=ReleaseFast   # zig-out/bin/{zuer, zuer-gui}, plugins in zig-out/lib
./install.sh                       # install into ~/.local/bin with file associations (ReleaseSafe)
./install.sh --fast                # same, in Debug: a few seconds
./install.sh --uninstall           # remove everything
scripts/build-deb.sh               # .deb package
```

`install.sh` makes Zuer the default app only on the first installation. On KDE it also adds
Meta+Z and a quick preview entry in Dolphin. Plugins are looked up only next to the
executable (`<exe>/decoders`, `<exe>`, `<exe>/../lib`), never in the current folder.

## Windows (from Linux)

```sh
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseFast
scripts/build-ffmpeg.sh windows    # FFmpeg DLLs, in MSYS2 UCRT64 → zig-out/ffmpeg-windows
ZUER_FFMPEG_DIR=zig-out/ffmpeg-windows scripts/build-windows-installer.sh  # → Zuer-Setup.exe
scripts/build-windows-installer.sh --no-ffmpeg                             # no video or audio
```

- Always use **ReleaseFast**: in Debug, CPU composition is 3–4 times slower.
- The installer (NSIS, needs `makensis`) is per-user and needs no administrator rights.
- Zuer also runs under Wine, except for the blur behind the window.

## macOS

Run `scripts/build-ffmpeg.sh` and `scripts/build-macos-bundle.sh` on a Mac or in CI. The
target is always `aarch64-macos.13.0` or `x86_64-macos.13.0`: without a version, Zig builds
for macOS 15.

On Windows and macOS, FFmpeg is built from source with only the demuxers and decoders Zuer
uses, at the same commit as the headers in `vendor/ffmpeg`. `scripts/ffmpeg-check.sh` tries
every format.

## Android

`scripts/build-android-apk.sh` (SDK and NDK, no Gradle). For now it only builds: see the
[roadmap](roadmap.md).

## Build options

| Option | Default | Effect |
|---|---|---|
| `-Dvulkan` | yes | 3D rendering; the loader is opened at run time |
| `-Dffmpeg` | yes | FFmpeg player |
| `-Dmpv` | yes, Linux only | mpv engine |
| `-Dyt-demo` | no | YouTube grid with fake data (`ZUER_YT_DEMO=1`), to try it offline |
| `-Dupdate-check` | yes | update check; packagers can turn it off |
| `-Dupdate-test-key`, `-url`, `-version`, `-hooks` | none | updater test builds only; the release workflow rejects them |

## Environment variables

| Variable | Effect |
|---|---|
| `ZUER_LANG=it\|en` | interface language (default: the system's, English if it is neither) |
| `ZUER_GPU=<index\|name>` | choose the GPU |
| `ZUER_WORKERS=<n>` | scheduler workers (default: logical cores − 1) |
| `ZUER_THUMB_JOBS=<n>` | thumbnail jobs (default 2) |
| `ZUER_MAX_MB=<n>` | largest file (default: half the available memory) |
| `ZUER_PREFETCH_MAX_MB=<n>` | RAM per entry in the neighbor cache (default 64) |
| `ZUER_SOUNDFONT=<file>` | SoundFont for MIDI |
| `ZUER_YTDLP=<file>` | `yt-dlp` to use |
| `ZUER_NO_MPV=1` | video with FFmpeg only |
| `ZUER_MPV_OPTS=k=v,…` | mpv options (`ao=null` for silent tests) |
| `ZUER_VIDEO_PLANE=0` | no dmabuf plane for video |
| `ZUER_IMAGE_GPU=0` | no GPU for 2D images; `=1` forces it below the size threshold too |
| `ZUER_IMAGE_SCALED=0` | disable scaled image decoding on macOS and Windows (force full-resolution decode) |
| `ZUER_VULKAN_LOADER=<file>` | Vulkan loader to use; `none` simulates a system without one |
| `ZUER_OPAQUE=1` | opaque window, useful under Wine |
| `ZUER_TRACE=1` | diagnostics on stderr: video engine, redraws, dropped frames, A/V sync |
| `ZUER_TEST_STATE=1` | a `[state]` line on stderr at every change, for `gui-check.sh` |
| `ZUER_NO_UPDATE_CHECK=1` | no update check |
| `ZUER_NO_CRASH_REPORT=1` | no crash reports |
| `ZUER_CRASH_URL`, `ZUER_CRASH_NO_BROWSER=1` | send crashes to your own address; never open the browser |

**Crashes.** The log goes to `~/.cache/zuer/crash.log`. At the next start, Zuer opens a
pre-filled GitHub issue in the browser, and the user decides whether to send it. Nothing is
sent automatically unless `ZUER_CRASH_URL` is set.

## Tools

```sh
zig build test                           # unit tests
zig build gui                            # only zuer-gui
zuer --json file                         # decode with the GUI's code and print the result
zig build decode-test -- file            # decode a file
zig build raster-debug -- file           # text to PPM (stdout)
zig build print-debug -- file out.pdf    # the PDF that Ctrl+P would print
zig build gpu-selftest                   # a cube without a window: tests the mesh pipeline
zig build player-test -- video           # frames from the FFmpeg engine
zig build bench                          # install bench-decode and bench-thumbnails
zig build bench-decode -- fg bg...       # latency of a decode with others in the background
scripts/bench-thumbnails.sh dir 5 none seq w1 w2 w3 w4   # thumbnails without a window
```

Test scripts, all in `scripts/`:

| Script | What it tests |
|---|---|
| `verifica.sh [--rapida\|--cross\|--per-commit\|--rilascio] [base]` | the last commit, in an isolated copy, against `.github/zicro.ref`. `--rapida` only builds and tests, `--cross` adds Windows, macOS and Android builds, `--rilascio` is for a tag |
| `gui-check.sh [bin] [filter]` | window regressions in headless sway; also runs in CI |
| `gui-bench.sh [bin] [size] [scenario]` | GUI timings in headless sway (`latenza`, `testo`, `immagine`, `markdown`, `tabella`, `riposo`) |
| `edge-check.sh` | edge-case files; also runs in CI |
| `i18n-scan.py` | Italian texts left outside the translations; also runs in CI |
| `hostile-check.sh` | hostile files: within 60 s and 4 GB, no crash |
| `image-check.sh`, `office-check.sh`, `pdf-check.sh`, `ffmpeg-check.sh` | one correct result per format; they need `zig build feature-probe` |
| `video-check.sh`, `net-check.sh` | video and dropped streams, in headless sway |
| `video-sync-check.sh`, `video-bench-gui.sh`, `gpu-reset-check.sh` | video and GPU in the GUI. They open windows: run them inside a dedicated sway, or on the desktop with `ZUER_ALLOW_DESKTOP_DISPLAY=1` |
| `vulkan-fallback-check.sh` | Zuer without Vulkan |
| `update-test-server.py` | local server with faults (`ok`, `bad-sig`, `drop`, `slow`, `silent`) for the updater |
| `update-keygen.sh <folder>` | not a test: creates a signing key pair, see [below](#update-signing-keys) |

## Working on an issue

This applies to everyone, people and agents. Check in three steps:

1. **While developing**: `zig fmt --check src build.zig`, `zig build && zig build test`. For
   window changes, also `scripts/gui-check.sh "" <filter>` on the case at hand.
2. **Before pushing or merging to `main`**: one run of `scripts/verifica.sh` (1–2 minutes with
   a warm cache). It tests the last **commit**, not uncommitted changes. Add `--cross` to
   cover Windows, macOS and the Android library, which CI doesn't build.
3. **Before a tag**: `scripts/verifica.sh --rilascio`.

Rules:

- One branch per group of issues, small commits with the issue number. Every window fix adds a
  case to `scripts/gui-check.sh`.
- Write unit tests for concurrency, parsers, hostile input, persistence, security, OOM and
  subtle invariants. Don't write them for UI geometry, trivial string formatting or static
  tables, and never split out a file just to test it. Register new test files in
  `src/tests_core.zig` or `src/decoders/tests_plugins.zig`.
- Reproduce a bug before fixing it, then test the fix. For a race between threads, force the
  order with a temporary delay, not with hundreds of runs.
- Test the GUI only in headless sway (`WLR_BACKENDS=headless`, `WLR_RENDERER=pixman`), without
  sound (`PIPEWIRE_RUNTIME_DIR=/nonexistent`, `ZUER_MPV_OPTS=ao=null`), and with `xdg-open`,
  `wl-copy` and D-Bus isolated. Never touch the developer's desktop, clipboard or browser.
  Every test checks that the process is alive, exits with 0 and logs no `panic`.
- Look at screenshots before citing them.
- Keep work files in `zig-out/tmp`, never in `/tmp`. Never use `git stash`. Kill only
  processes you started, by PID. Run one heavy build at a time (8 GB of RAM).
- Don't add a shortcut if one with the same meaning exists.
- Reports say what was **not** tested. Push, tag and change issues only with the maintainer's
  consent.

## Translations

The language is chosen once at startup: `ZUER_LANG`, then the system languages in order, then
English. Zicro's `locale.zig` only asks the system; texts and rules are here.

- **Window texts** are fields of `Strings` in `src/i18n.zig`, filled in `i18n_it.zig` and
  `i18n_en.zig`. Use `i18n.tr().field`, or `i18n.bufPrint` / `allocPrint` when the text has
  values. Values have names (`{[n]d}`), so each language can order them as it needs. A text
  missing in one language doesn't compile.
- **Plugins, `decoder.zig`, the updater, TUI and Android** write both texts in place:
  `decoder.pluginError(a, .{ .it = "…", .en = "…" }, .{…})`, `tr`, `allocTr`. The host sends the
  language to the plugins in `HostServices.lang`.
- Translate whole sentences, never pieces to join. Numbers and dates go through
  `info_format.zig`. Use the `Plural` forms for counts.
- Code never compares a translated text, and no translated text goes into a saved file.
- Logs on stderr, panics and compile errors stay in Italian.

To add a language: a value in `Lang` and its tag in `supported_tags` (`src/i18n_core.zig`), a
new `i18n_xx.zig`, then follow the compile errors. The Windows installer has its own texts in
`installer/zuer.nsi`.

## Making a release

1. On `main`, update `.version` in `build.zig.zon`, `android:versionName` in
   `android/AndroidManifest.xml` and [RELEASE.md](../RELEASE.md). Move the old notes, in
   short, to [CHANGELOG.md](../CHANGELOG.md). If Zicro changed, push it first and put its
   commit in `.github/zicro.ref`.
2. Run `scripts/verifica.sh --rilascio` and the Zicro tests.
3. Try it without publishing:
   `gh workflow run release.yml --ref main -f tag=main -f dry_run=true`.
   Add `-f salta_mac_intel=true` to skip the Intel Mac.
4. Put an annotated tag on the tested commit: `git tag -a v<version> -m "…"`, then
   `git push origin v<version>`. The workflow builds, signs and publishes.
5. To redo it on the same tag: `gh workflow run release.yml --ref v<version> -f tag=v<version>`. The signing key
   is available only to runs started from a `v*` tag.

### Update signing keys

`manifest.json` is signed with Ed25519. `src/updater_keys.zig` holds two public keys: the
active one and a backup; Zuer accepts either. While the active key is all zeros, a release
fails, and with both at zero Zuer doesn't check for updates.

**First setup**

1. Run `scripts/update-keygen.sh <private-folder>`. It writes `updater-private.pem` and
   prints the public key. Never commit the `.pem`.
2. On GitHub, create the `release-signing` environment, limited to `v*` tags, and store the
   contents of the `.pem` in the secret `UPDATER_SIGNING_KEY`.
3. Put the public key in `active_hex`. Create a second pair for `backup_hex` and keep its
   private key offline.

**Planned rotation**

1. Publish a release, signed with the old key, that has the new public key in `backup_hex`.
2. In the next release, move the new key to `active_hex`, update the secret and choose a new
   backup.

**If the active private key is compromised**

1. Delete the secret on GitHub.
2. Move the backup key to `active_hex`, sign with its private key and choose a new backup.
   Installed versions accept it and update to a build that no longer trusts the old key.
   Until they update, they still trust it.
3. If there is no usable backup, publish a new key and ask users to update by hand.

## Third-party components

`vendor/` holds stb (public domain / MIT), TinySoundFont (MIT), nanosvg (zlib) and the FFmpeg
headers and import libraries (LGPL). libwebp (BSD-3-Clause) is a Zig dependency built from
source. The Windows and macOS packages also include LGPL FFmpeg with dav1d (BSD-2-Clause),
PDFium on Windows (BSD-3-Clause, pinned in `scripts/fetch-pdfium.sh`) and MoltenVK on macOS
(Apache-2.0), each with its license next to it. License texts are in
[THIRD-PARTY-NOTICES.txt](../THIRD-PARTY-NOTICES.txt).
