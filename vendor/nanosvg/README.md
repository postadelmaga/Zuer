# nanosvg

SVG parser and rasterizer in two C headers, compiled into the image plugin by
`src/c/image_codecs.c`. Zuer uses it when `rsvg-convert` is missing (always on Windows and
macOS).

- Source: https://github.com/memononen/nanosvg, commit
  `5cefd9847949af6df13f65027fd43af5a7513633` (2025-11-21)
- Archive: `https://github.com/memononen/nanosvg/archive/5cefd9847949af6df13f65027fd43af5a7513633.tar.gz`,
  sha256 `01f0892f15c12e364063c07ef643f566372593f60e7010b33707a3804bf74aa1`
- Files: `src/nanosvg.h`, `src/nanosvgrast.h`, `LICENSE.txt` (zlib), unmodified
- Not supported by nanosvg: text (`<text>`), filters, masks, external CSS
