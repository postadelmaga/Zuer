# Roadmap

What is left to do, and known limits without an issue. The state of each job is in the
[issues](https://github.com/postadelmaga/Zuer/issues).

## Next

- **#90** automatic updates: the code is there. Still missing: real signing keys, and the first
  complete run on Windows and macOS.
- Other systems, which need the real machines: **#79** scaled decoding on macOS and Windows,
  **#23** WIC colors, **#24** ImageIO colors, **#5** TUI on Windows, **#67** decoding on an
  Android phone.
- Without an issue: Android file access, preview grid and media; the icon inside
  `zuer-gui.exe`; the adaptive Android icon.

## Known limits

Accepted defects. If you fix one, remove its line.

**Files and decoders**

- ImageMagick follows the machine's `policy.xml`: Zuer chooses the coders, not the limits.
- On Windows, archive entries with `:` or a reserved name (`aux.c`, `con.h`, `nul.txt`) are
  refused.
- Cleaning the extraction cache can remove a folder just before another window opens it. That
  window shows an error; opening the file again works.
- The first extraction of every process scans the whole cache (cost not measured).
- Reopening an `.stl` decodes the mesh again (cause not investigated).
- A plugin installed while Zuer is running is seen at the next start.
- With `-f`, a log over the memory cap loses its beginning. If you had scrolled up, the view
  jumps.
- `texture_tante.glb` in `hostile-check.sh` takes 54 of its 60 seconds in Debug, and can fail
  on a busy machine.

**Search**

- No search in PDFs on macOS: CoreGraphics doesn't offer it.

**Media**

- MPEG-TS with FFmpeg: a seek lands on the next keyframe.
- FFmpeg: a read error counts as the end of the file, so a network drop during a seek starts
  again from the beginning.
- FFmpeg with separate audio and video: audio that starts before the video loses those
  milliseconds.
- ALSA fallback: a call blocked in the driver can't be interrupted safely.

**Systems**

- On macOS and Android, an external process that opens `/dev/tty` can hang until its deadline.
- On Android, an encrypted PDF keeps its descriptor open until the garbage collector runs.
- The crash receiver (`server/zuer-crash.php`) can't tell a real crash from an invented one, so
  it is opt-in.

**Never tried for real**

- The Android app on a phone, after #58 and #59.
- On real Windows and macOS machines: in-app updates, PDF search (Windows), network paths,
  copying images, "show in folder", system theme detection.
- libmpv before 0.38, and camera RAW through ImageMagick's `dng:` coder.

See [hardware-tests.md](hardware-tests.md) for the tests on physical machines.

## Don't change without a reason

These parts were checked in depth and are good models: `scheduler.zig`; the SPSC queue with
`wake.zig`; `icc.zig`; the ABI fingerprint and plugin loading; external process arguments
(always an argv, never a shell).
