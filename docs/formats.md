# Supported formats

What Zuer opens, and with what, on each system. For a summary, see the
[README](../README.md#what-it-opens).

| Kind | Extensions | Notes |
|---|---|---|
| **Text and code** | `.txt`, `.md`, source files… | select and copy; laid-out Markdown |
| **Tables** | `.csv`, `.tsv`, `.xlsx`, `.xlsm`, `.ods` | fixed header; tabs for workbooks with several sheets |
| **Office documents** | `.docx`, `.pptx`, `.odt`, `.odp`; on macOS also `.doc`, `.rtf`, `.webarchive` | shown as text, with no external dependency (`textutil` for the macOS-only ones). `.xls` and `.ppt` are not supported |
| **PDF** | `.pdf` | Poppler on Linux, CoreGraphics on macOS, PDFium on Windows (included) |
| **Common images** | `.png`, `.jpg`, `.gif`, `.bmp`, `.webp`, `.svg`, `.svgz`, `.ico`, `.tga`, `.psd`, `.hdr`, `.ppm` | decoded in process everywhere; EXIF orientation and color profiles applied |
| **Other images** | `.tif`, `.avif`, `.heic`, `.jxl`, `.dds`, camera RAW (`.dng`, `.cr2`, `.cr3`, `.nef`, `.arw`, `.orf`, `.rw2`, `.raf`…); not on Windows: `.jp2`, `.exr` | ImageMagick on Linux, ImageIO on macOS, WIC on Windows. On Windows, AVIF, HEIC, JPEG XL and RAW need the free extensions from the Microsoft Store |
| **3D models** | `.obj`, `.stl`, `.ply`, `.glb`, `.gltf` | needs Vulkan; rotate with the mouse |
| **Video** | `.mp4`, `.mkv`, `.webm`, `.mov`, `.avi`, `.m4v`, `.wmv`, `.flv`, `.mpg`, `.vob`, `.m2ts`, `.3gp`, `.dv`… | mpv on Linux when installed, otherwise FFmpeg |
| **Audio** | `.mp3`, `.flac`, `.wav`, `.ogg`, `.opus`, `.m4a`, `.aac`, `.aiff`, `.caf`, `.wma`, `.ac3`, `.dts`, `.wv`, `.ape`, `.mpc`, `.tta`, `.mka`, `.mid` | oscilloscope; built-in synth for MIDI |
| **Archives** | `.zip`, `.jar`, `.cbz`, `.epub`, `.tar`, `.tar.gz`, `.tar.xz`, `.tar.bz2`, `.tar.zst`, `.7z`, `.rar`, `.iso`, `.cab`, `.cpio`, `.xar`, `.pkg`, `.rpm`, `.lha` | lists the contents and opens single entries. ZIP and TAR (also gzip, xz, zstd) are read in process; the rest needs `bsdtar`: part of macOS and Windows 10 or later, `libarchive-tools` on Linux |

Zuer also recognizes common formats **without an extension, or with the wrong one**, from the
first 8 KB of the file (`src/detect.zig`). Known formats without a decoder (ELF, PE, SQLite…)
and truncated headers give a clear error.

The complete list of extensions is the table in `src/formats.zig`.
