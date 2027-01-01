# Manual tests on physical hardware

CI tests Windows and macOS on **virtual machines**, without a real GPU, speakers or a user.
These tests cover what only a real machine can tell. If a result differs from the expected
one, write down what you saw and keep the log.

For every session, record: machine, CPU, GPU and driver version, system version, Zuer version
(`zuer-gui --version`) and date.

## What you need

- The Zuer package and the **test kit** from the same CI run (artifact `prove-windows-x64`,
  `prove-macos-arm64` or `prove-macos-x86_64`): `feature-probe`, the `*-check.sh` scripts,
  `images/`, `office/` and `make-test-docs.py`.
- Python 3 and command-line FFmpeg (to generate the clips). On Windows, also Git Bash.
- Test clips, generated locally:

  ```bash
  mkdir -p clip && cd clip
  # 4K H.264, 10-bit HEVC, AV1, VP9: 30 s, SILENT audio
  for c in "libx264 -pix_fmt yuv420p h264.mp4" "libx265 -pix_fmt yuv420p10le -tag:v hvc1 hevc10.mp4" \
           "libsvtav1 -preset 8 av1.mp4" "libvpx-vp9 -b:v 8M vp9.webm"; do
    set -- $c; out=${!#}
    ffmpeg -loglevel error -f lavfi -i testsrc2=size=3840x2160:rate=60 -f lavfi -i anullsrc=r=48000:cl=stereo \
      -t 30 -c:v $1 "${@:2:$#-2}" -c:a aac -shortest "$out"
  done
  # A/V sync: a white flash and a 1 kHz beep together, every second
  ffmpeg -loglevel error -f lavfi -i "color=black:s=1280x720:r=60,drawbox=enable='lt(mod(t,1),0.05)':c=white:t=fill" \
    -f lavfi -i "sine=f=1000:r=48000,volume=enable='gte(mod(t,1),0.05)':volume=0" \
    -t 60 -c:v libx264 -pix_fmt yuv420p -c:a aac av-sync.mp4
  ```

  `av-sync.mp4` makes **sound**: play it only in test 2.3, at low volume.

**Setup.** On Windows, install the package and copy `feature-probe.exe` into
`%LOCALAPPDATA%\Programs\Zuer`; delete it by hand after uninstalling. On macOS, copy
`Zuer.app` to a work folder and put `feature-probe` in its `Contents/MacOS/`. Below, `P` is
the path to `feature-probe`.

## 1. Hardware video decoding

| # | Test | Expected |
|---|---|---|
| 1.1 | `P video clip/h264.mp4` | `decodifica hardware: sì`, and `decodifica D3D11VA attiva` (Windows) or `VideoToolbox attiva` (macOS) in the log |
| 1.2 | the same with `hevc10.mp4`, `av1.mp4`, `vp9.webm` | hardware where the GPU has the codec; otherwise `decodifica software`, which also passes |
| 1.3 | `ZUER_TEST_HWFAIL_AFTER=30 P video clip/h264.mp4` | switches to software halfway, `pts continui` |
| 1.4 | in the GUI, play `h264.mp4` full screen for 30 s | no torn or stuck frames; CPU well below one core with hardware decoding (write it down) |
| 1.5 | in the GUI, seek 20 times with the arrows while playing | new picture within about 0.5 s, audio and video restart together |
| 1.6 | Windows laptop with two GPUs: repeat 1.1 with Zuer set to each GPU (Settings → Display → Graphics) | hardware decoding in both cases |

## 2. Audio

| # | Test | Expected |
|---|---|---|
| 2.1 | `P audio-devices` (Windows) | the real devices, `*` on the default one |
| 2.2 | `P audio clip/h264.mp4` (silent) | the clock advances; latency between 10 and 200 ms |
| 2.3 | play `av-sync.mp4` for 60 s at low volume | flash and beep together. To measure, film at 240 fps: within ±45 ms |
| 2.4 | change the default device while playing | audio moves within about 1 s, video doesn't stop |
| 2.5 | unplug USB headphones while playing | no crash; audio continues on the other device |
| 2.6 | Windows: `set ZICRO_AUDIO=waveout`, repeat 2.2 | works (fallback output) |
| 2.7 | suspend and resume the machine while playing | Zuer responds; playback continues or stays paused |

## 3. 3D (Vulkan, MoltenVK on macOS)

| # | Test | Expected |
|---|---|---|
| 3.1 | `P gpu` | the name of the real GPU (not `llvmpipe`, `lavapipe` or `Paravirtual`), cube drawn |
| 3.2 | open a real `.obj`, `.glb` or `.stl`, rotate and zoom for 30 s | smooth, no artifacts |
| 3.3 | Windows without a Vulkan driver: open a model | a message with the reason; the rest of Zuer works |
| 3.4 | laptop: unplug power or switch GPU with a model open | no crash; at most the model reloads |

## 4. PDF, images, office

From the kit folder (Git Bash on Windows):

```sh
python3 make-test-docs.py docs
bash pdf-check.sh "$P" docs
bash image-check.sh "$P" images
bash office-check.sh "$P" office
```

All must end with `tutto ok`. On Windows without the HEIF and AV1 Store extensions, HEIC and
AVIF give a **warning** that names the extension: install it and repeat.

By hand, in the GUI: a PDF with hundreds of pages, scrolled quickly with PgUp and PgDn; a HEIC
photo from an iPhone; a folder of phone photos, moving quickly with the arrows.

## 5. System integration

| # | Test | Expected |
|---|---|---|
| 5.1 | open `.pdf`, `.docx`, `.mp4`, `.heic` from the file manager ("Open with" → Zuer) | opens in Zuer |
| 5.2 | move the window between a 200% screen and a 100% one | sharp text on both, no jump in size |
| 5.3 | mixed folder: hold the down arrow for 60 s | no freeze, stable memory (write down start and end) |
| 5.4 | macOS: download with the browser, extract, first start | Gatekeeper blocks it once; it starts after following the steps in the [release notes](https://github.com/postadelmaga/Zuer/releases/latest) |
| 5.5 | Windows: download the installer with the browser | SmartScreen warns; installing and uninstalling are clean |
| 5.6 | update from an older version inside Zuer, with a file open | Zuer restarts in the new version on the same file. On macOS try both `/Applications` and `~/Applications`: if macOS denies permission, the old version stays and Zuer offers the web page |

## Results

Open an issue titled "Hardware tests: <machine>" with a table (`# / result / notes`), the machine details
and the logs of failed cases (`ZUER_TRACE=1` for the GUI).
