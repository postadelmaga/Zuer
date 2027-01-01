# Benchmarks

Reference measurements and ideas already tried, so that nobody repeats them. Compare numbers
only within the same table.

Machine: i5-6200U (2 cores, 4 threads), 7.8 GB of RAM, Linux 7.3, ReleaseSafe. Every run is a
new process with an empty `HOME`, scenarios alternate, and the values are medians. The machine
is noisy: one scenario can vary up to 4 times between rounds.

To repeat the GUI measurements, use `scripts/gui-bench.sh`.

## Thumbnails and decoding

70 real files (images, PDFs, video), cold cache, 5 rounds:

| | sequential | 1 job | 2 jobs | 3 jobs | 4 jobs |
|---|---|---|---|---|---|
| time | 5.0 s | 4.5 s | **2.1 s** | 2.3 s | 2.3 s |
| CPU | 4.8 s | 4.4 s | 4.1 s | 5.7 s | 5.8 s |
| peak RSS | 447 MB | 445 MB | 489 MB | 498 MB | 517 MB |
| opening a 2048² JPEG meanwhile (125 ms alone) | — | 124 ms | 186 ms | 170 ms | 261 ms |

This is why the default is 2 jobs: more jobs save no time, use 40% more CPU and slow down the
file being opened. Heavy files (over 8 MiB, PDFs) run one at a time on purpose.

Decoding a GLB with 3 others in the background, before and after the shared scheduler:
644 → 362 ms, with the same CPU use.

## GUI, 0.4.0 and after (November 2026)

Headless sway, 5 rounds, commits `dab62e1` and `fde4917`…`e50c3df`:

| Scenario | 0.4.0 | After |
|---|---|---|
| open a 2048² JPEG, first frame | 313 ms | **163 ms** |
| open a huge PNG | 2510 ms | **2040 ms** |
| open a 641 KB Markdown file | 174 ms | **104 ms** |
| cold GLB with 4 textures, prepare phase | 433 ms | **236 ms** |
| Markdown layout after a zoom | 157 ms | **109 ms** |
| next file: Markdown | 193 ms | **141 ms** |
| next file: image not prefetched | 301 ms | **232 ms** |
| thumbnails, warm cache (57 files) | 2547 ms | **38 ms** |

## Images on the GPU (December 2026)

Continuous zoom on a 4000×3000 PNG, headless sway with gles2, Intel HD 520, 5 rounds (#81):

| Window | Frames shown per second, CPU → GPU | Process CPU |
|---|---|---|
| 1000×700 | 57 → 60 | 140% → 2.5% |
| 1920×1080 | 57 → 60 | 252% → 2.7% |
| 3840×2160 | 15 → 56 | 258% → 5% |

Cost: about 105 MiB more at 1920×1080 and 180 MiB at 3840×2160 while the zoomed image is open.

## Tried and dropped

The gain was lost in the noise:

- A faster RGB to RGBA conversion: the loop takes about 6 ms, the rest is the allocator.
- `composeFrame` bilinear with two channels per multiplication: 14% slower, because the
  compiler already vectorizes the loop.
- Column tables computed once per frame: 2.5% slower.
