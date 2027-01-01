# Test clips

| File | Origin |
|---|---|
| `theora-vorbis.ogv` | made with `ffmpeg -f lavfi -i testsrc2=size=160x120:rate=30 -f lavfi -i anullsrc=r=48000:cl=stereo -t 6 -c:v libtheora -q:v 1 -c:a libvorbis -q:a 0 -shortest` (silent) |

Used by `scripts/ffmpeg-check.sh`. It is stored here because FFmpeg has no Theora encoder of its
own, and Homebrew's FFmpeg lacks libtheora.
