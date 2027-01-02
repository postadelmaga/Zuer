#!/usr/bin/env bash
# Prove automatiche della finestra grafica di Zuer in sway headless.
#
# Uso:
#   scripts/gui-check.sh [percorso/zuer-gui] [filtro]
#
# Se `filtro` è passato (es. `scripts/gui-check.sh "" anim`), esegue solo i casi
# il cui nome lo contiene (pochi secondi durante lo sviluppo). Passare `""` come
# primo argomento usa il binario di default (`zig-out/bin/zuer-gui`).
#
# Requisiti: sway, wayland-scanner, cc, pkg-config (wayland-client, xkbcommon),
# python3, dbus-daemon, bsdtar; grim (facoltativo, solo per screenshot in caso di errore).
# Nessuna finestra sul desktop dell'utente, nessun audio, nessuna modifica agli
# appunti o al file manager reali (xdg-open, wl-copy e D-Bus sono isolati).
set -euo pipefail
# Lingua fissa, qualunque sia quella del sistema; le prove passano anche con ZUER_LANG=en.
export ZUER_LANG="${ZUER_LANG:-it}"
export ZUER_NO_UPDATE_CHECK=1

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-}"
FILTER="${2:-}"
if [[ -z "$BIN" ]]; then
    BIN="$REPO/zig-out/bin/zuer-gui"
fi
if [[ ! -x "$BIN" ]]; then
    echo "gui-check: binario non trovato o non eseguibile: $BIN" >&2
    exit 1
fi
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"

for tool in sway wayland-scanner cc pkg-config python3 dbus-daemon bsdtar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "gui-check: strumento mancante: $tool" >&2
        exit 1
    fi
done

mkdir -p "$REPO/zig-out/tmp"
export TMPDIR="${TMPDIR:-$REPO/zig-out/tmp}"
mkdir -p "$TMPDIR"
# Cartella corta sotto TMPDIR: sway crea `sway-ipc.<uid>.<pid>.sock` in
# XDG_RUNTIME_DIR, e sun_path di Unix ha un limite di 107 byte (critico quando
# gui-check.sh gira dentro un worktree annidato di verifica.sh).
WORK="$(mktemp -d "$TMPDIR/gc.XXXX")"
FAIL_SHOTS="$REPO/zig-out/tmp/gui-check-fail"

SWAY_PID=""
DBUS_PID=""
MOCK_DBUS_PID=""
PORTAL_PID=""
PW_PID=""
KBM_PID=""
VP_PID=""
ZUER_PID=""

cleanup() {
    set +e
    for pid in "$ZUER_PID" "$KBM_PID" "$VP_PID" "$PW_PID" "$PORTAL_PID" "$MOCK_DBUS_PID" "$DBUS_PID" "$SWAY_PID"; do
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    exec 3>&- 2>/dev/null || true
    exec 4>&- 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# ── 1. Compila l'harness Wayland (tastiera e puntatore virtuali) ──────────────
mkdir -p "$WORK/bin" "$WORK/fakebin" "$WORK/run" "$WORK/home" "$WORK/cache" "$WORK/fixtures" "$WORK/logs"
chmod 700 "$WORK/run"

HARNESS="$REPO/scripts/gui-harness"
wayland-scanner client-header "$HARNESS/vk.xml" "$WORK/bin/vk.h"
wayland-scanner private-code "$HARNESS/vk.xml" "$WORK/bin/vk.c"
wayland-scanner client-header "$HARNESS/vp.xml" "$WORK/bin/vp.h"
wayland-scanner private-code "$HARNESS/vp.xml" "$WORK/bin/vp.c"
WL_CFLAGS="$(pkg-config --cflags wayland-client xkbcommon)"
WL_LIBS="$(pkg-config --libs wayland-client xkbcommon)"
cc -O2 -I"$WORK/bin" $WL_CFLAGS "$HARNESS/kbm.c" "$WORK/bin/vk.c" -o "$WORK/bin/kbm" $WL_LIBS
cc -O2 -I"$WORK/bin" $WL_CFLAGS "$HARNESS/vp.c" "$WORK/bin/vp.c" -o "$WORK/bin/vp" $WL_LIBS -lm

# ── 2. Fake xdg-open e fake wl-copy isolati ──────────────────────────────────
cat > "$WORK/fakebin/xdg-open" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/xdg.log"
exit 0
EOF
chmod +x "$WORK/fakebin/xdg-open"

cat > "$WORK/fakebin/wl-copy" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mime="text/plain"
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -t|--type) mime="\$2"; shift 2 ;;
        --type=*)  mime="\${1#--type=}"; shift ;;
        *) shift ;;
    esac
done
# Breve ritardo intenzionale per catturare eventuali uscite premature prima della
# fine della copia asincrona (regressione di 14ecddf: clipboard.waitCopies).
tmp="$WORK/clip.bin.tmp.\$\$"
cat > "\$tmp"
sleep 0.12
printf '%s\n' "\$mime" > "$WORK/clip.mime"
mv "\$tmp" "$WORK/clip.bin"
EOF
chmod +x "$WORK/fakebin/wl-copy"

# ── 3. Genera le fixture deterministiche con solo stdlib Python ──────────────
python3 - "$WORK/fixtures" <<'PY'
import os, struct, sys, time, zipfile, zlib

root = sys.argv[1]

def make_png(w, h, rgba_fn):
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        for x in range(w):
            raw.extend(rgba_fn(x, y))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 1)) + chunk(b"IEND", b"")

# Testo lungo (scrollbar verticale garantita)
with open(os.path.join(root, "long.txt"), "w", encoding="utf-8") as f:
    for i in range(1, 260):
        f.write(f"Riga {i:03d}: parola chiave zzz e testo di prova per selezione e scorrimento.\n")

# File con lunghezza del percorso reale esattamente potenza di 2 (128 o 256 byte):
# così un free senza sentinella su realPathFileAlloc salta sempre bucket (5f03c3b).
real_root = os.path.realpath(root)
target_len = 128 if len(real_root) + 12 <= 128 else 256
pad_n = max(1, target_len - len(real_root) - 1 - len("rev_.txt"))
rev_name = f"rev_{'a' * pad_n}.txt"
rev_path = os.path.join(root, rev_name)
with open(rev_path, "w", encoding="utf-8") as f:
    f.write("file di prova per Mostra nella cartella\n")
with open(os.path.join(root, "rev_path.txt"), "w", encoding="utf-8") as f:
    f.write(rev_path)

# Immagine PNG 1200x800 con alpha (abbastanza grande da far durare encodePng qualche decina di ms)
row_even = bytes([0] + [200, 120, 80, 255, 80, 180, 220, 160] * 600)
row_odd = bytes([0] + [90, 210, 140, 200, 230, 90, 110, 255] * 600)
raw_big = (row_even + row_odd) * 400
def chunk_raw(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
ihdr_big = struct.pack(">IIBBBBB", 1200, 800, 8, 6, 0, 0, 0)
with open(os.path.join(root, "img.png"), "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk_raw(b"IHDR", ihdr_big) + chunk_raw(b"IDAT", zlib.compress(raw_big, 1)) + chunk_raw(b"IEND", b""))

# PDF a 60 pagine: "zeta" solo a pag. 20, "zebra" solo a pag. 40
def make_pdf(path, num_pages, page_texts):
    objs = []
    # 1: Catalog, 2: Pages, 3: Font Helvetica
    objs.append(b"<< /Type /Catalog /Pages 2 0 R >>")
    kids = " ".join(f"{4 + i * 2} 0 R" for i in range(num_pages)).encode()
    objs.append(b"<< /Type /Pages /Kids [" + kids + b"] /Count " + str(num_pages).encode() + b" >>")
    objs.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
    for p in range(1, num_pages + 1):
        txt = page_texts.get(p, f"Pagina {p} documento di prova")
        stream = f"BT /F1 18 Tf 72 720 Td ({txt}) Tj ET\n".encode()
        page_id = 4 + (p - 1) * 2
        cont_id = page_id + 1
        objs.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {cont_id} 0 R >>".encode()
        )
        objs.append(f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream")
    out = bytearray(b"%PDF-1.4\n")
    offs = [0]
    for idx, obj in enumerate(objs, 1):
        offs.append(len(out))
        out.extend(f"{idx} 0 obj\n".encode() + obj + b"\nendobj\n")
    xref = len(out)
    out.extend(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode())
    for off in offs[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode())
    out.extend(f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    with open(path, "wb") as f:
        f.write(out)

make_pdf(os.path.join(root, "pdf60.pdf"), 60, {20: "Questa pagina contiene zeta soltanto", 40: "Qui compare zebra unica volta"})

# Cartella link Markdown
ldir = os.path.join(root, "links")
os.makedirs(os.path.join(ldir, "sub"), exist_ok=True)
with open(os.path.join(ldir, "a.md"), "w", encoding="utf-8") as f:
    f.write("# Indice\n\n[vai al file c](c.txt)\n\n[vai alla sezione due](altro.md#sezione-due)\n")
with open(os.path.join(ldir, "b.txt"), "w", encoding="utf-8") as f:
    f.write("contenuto b\n")
with open(os.path.join(ldir, "c.txt"), "w", encoding="utf-8") as f:
    f.write("contenuto c\n")
with open(os.path.join(ldir, "d.txt"), "w", encoding="utf-8") as f:
    f.write("contenuto d\n")
with open(os.path.join(ldir, "altro.md"), "w", encoding="utf-8") as f:
    f.write("# Altro documento\n\n")
    for i in range(1, 95):
        f.write(f"Paragrafo {i:02d} per spingere la sezione in basso nel documento.\n\n")
    f.write("## Sezione Due\n\nArrivato alla sezione due!\n")
    for i in range(1, 40):
        f.write(f"Coda {i:02d} sotto la sezione due.\n\n")

# 20 PNG per test esploratore filtro + miniature
pdir = os.path.join(root, "png20")
os.makedirs(pdir, exist_ok=True)
for i in range(20):
    c = (i * 12) % 256
    with open(os.path.join(pdir, f"img_{i:02d}.png"), "wb") as f:
        f.write(make_png(48, 36, lambda x, y, c=c: (c, (x * 5) % 256, 200, 255)))

# 3 sottocartelle con date diverse per test ordinamento per data
ddir = os.path.join(root, "dirs")
os.makedirs(ddir, exist_ok=True)
for name, ts in [("dir_a", 1650000000), ("dir_c", 1710000000), ("dir_b", 1760000000)]:
    p = os.path.join(ddir, name)
    os.makedirs(p, exist_ok=True)
    os.utime(p, (ts, ts))
with open(os.path.join(ddir, "z_file.txt"), "w", encoding="utf-8") as f:
    f.write("file nella cartella dirs\n")

# Workbook .xlsx minimale a 2 fogli ("Uno" e "Due") entrambi con "ciao"
def make_xlsx(path):
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
            '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            '<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
            '</Types>')
        z.writestr("_rels/.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
            '</Relationships>')
        z.writestr("xl/workbook.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets>'
            '<sheet name="Uno" sheetId="1" r:id="rId1"/>'
            '<sheet name="Due" sheetId="2" r:id="rId2"/>'
            '</sheets></workbook>')
        z.writestr("xl/_rels/workbook.xml.rels",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
            '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>'
            '</Relationships>')
        z.writestr("xl/worksheets/sheet1.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
            '<row r="1"><c r="A1" t="inlineStr"><is><t>Colonna</t></is></c><c r="B1" t="inlineStr"><is><t>Valore</t></is></c></row>'
            '<row r="2"><c r="A2" t="inlineStr"><is><t>ciao</t></is></c><c r="B2" t="inlineStr"><is><t>primo</t></is></c></row>'
            '</sheetData></worksheet>')
        z.writestr("xl/worksheets/sheet2.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
            '<row r="1"><c r="A1" t="inlineStr"><is><t>Colonna</t></is></c><c r="B1" t="inlineStr"><is><t>Valore</t></is></c></row>'
            '<row r="2"><c r="A2" t="inlineStr"><is><t>ciao</t></is></c><c r="B2" t="inlineStr"><is><t>secondo</t></is></c></row>'
            '<row r="3"><c r="A3" t="inlineStr"><is><t>ciao ancora</t></is></c><c r="B3" t="inlineStr"><is><t>terzo</t></is></c></row>'
            '</sheetData></worksheet>')

make_xlsx(os.path.join(root, "wb.xlsx"))

# Archivio .tar.xz per #75: voci con jolly, -, spazi/accenti/# (generato con stdlib Python)
import lzma, tarfile, io as _io
with lzma.open(os.path.join(root, "pack.tar.xz"), "wb") as xzf:
    with tarfile.open(fileobj=xzf, mode="w") as tf:
        for name, body in [
            ("a[1]*.txt", b"CONTENUTO_ESATTO_JOLLY\n"),
            ("a1x.txt", b"CONTENUTO_ALTRO_FILE\n"),
            ("-dash.txt", b"CONTENUTO_TRATTINO\n"),
            ("caffè #1.txt", b"CONTENUTO_ACCENTO_HASH\n"),
        ]:
            ti = tarfile.TarInfo(name)
            ti.size = len(body)
            ti.mode = 0o644
            tf.addfile(ti, _io.BytesIO(body))

# GIF animata 4x4 a 2 frame (50 ms, loop infinito, trasparenza) per #72
gif_anim = bytearray()
gif_anim.extend(b"GIF89a")
gif_anim.extend(bytes([4, 0, 4, 0, 0x91, 0, 0]))
gif_anim.extend(bytes([255, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0, 255])) # 0=R,1=G,2=trans,3=B
gif_anim.extend(bytes([0x21, 0xFF, 11]) + b"NETSCAPE2.0" + bytes([3, 1, 0, 0, 0]))
# LZW 4x4 tutto idx 0 (16 pixel): min_code=2 (clear=4,eoi=5): 4,0,0,0... semplice con 1x1x16 -> usiamo 2x1 per LZW corto e certo!
gif_anim = bytearray(b"GIF89a" + bytes([
    2, 0, 1, 0, 0x91, 0, 0,
    255, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0, 255,
    0x21, 0xFF, 11,
]) + b"NETSCAPE2.0" + bytes([
    3, 1, 0, 0, 0, # loop infinito
    0x21, 0xF9, 4, 0x08, 5, 0, 0, 0, # frame 0: 50ms, dispose=background
    0x2C, 0, 0, 0, 0, 2, 0, 1, 0, 0, 2, 2, 0x44, 0x0A, 0,
    0x21, 0xF9, 4, 0x05, 5, 0, 2, 0, # frame 1: 50ms, trans=2
    0x2C, 0, 0, 0, 0, 2, 0, 1, 0, 0, 2, 2, 0xD4, 0x0A, 0,
    0x3B,
]))
with open(os.path.join(root, "anim.gif"), "wb") as f:
    f.write(gif_anim)

# PNG 4200x640 (> 4096 px su un lato, 2.7 MP -> veloce anche in Debug) per #73
row_big = bytes([0]) + (bytes([40, 130, 210, 255]) * 4200)
ihdr_4200 = struct.pack(">IIBBBBB", 4200, 640, 8, 6, 0, 0, 0)
co = zlib.compressobj(1)
idat_4200 = bytearray()
for _ in range(640):
    idat_4200.extend(co.compress(row_big))
idat_4200.extend(co.flush())
with open(os.path.join(root, "big4200.png"), "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk_raw(b"IHDR", ihdr_4200) + chunk_raw(b"IDAT", bytes(idat_4200)) + chunk_raw(b"IEND", b""))

# Fixture per #91 (PipeWire senza uscite): WAV stereo 48kHz 2s + MIDI + SoundFont SF2 minimale
import math
pw_aud = os.path.join(root, "pw_audio")
pw_mid = os.path.join(root, "pw_midi")
os.makedirs(pw_aud, exist_ok=True)
os.makedirs(pw_mid, exist_ok=True)

# 01_tone.wav: 2 s, 48 kHz, stereo PCM 16-bit
sr, dur_s = 48000, 2
n_fr = sr * dur_s
pcm = bytearray()
for i in range(n_fr):
    v = int(6000 * math.sin(2.0 * math.pi * 440.0 * i / sr))
    pcm.extend(struct.pack("<hh", v, v))
wav_hdr = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(pcm), b"WAVE", b"fmt ", 16, 1, 2, sr, sr * 4, 4, 16, b"data", len(pcm))
with open(os.path.join(pw_aud, "01_tone.wav"), "wb") as f:
    f.write(wav_hdr + pcm)
with open(os.path.join(pw_aud, "02_text.txt"), "w", encoding="utf-8") as f:
    f.write("passato da audio a testo\n")

# 01_song.mid: Type 0, 480 tpq, nota C4 per 3 secondi
trk = bytes([
    0x00, 0x90, 60, 100,        # t=0: Note On C4 vel 100
    0x96, 0x00, 0x80, 60, 0,    # t=2816 tick (~3 s a 120 bpm): Note Off C4
    0x00, 0xFF, 0x2F, 0x00,     # End of Track
])
mid = struct.pack(">4sIHHH4sI", b"MThd", 6, 0, 1, 480, b"MTrk", len(trk)) + trk
with open(os.path.join(pw_mid, "01_song.mid"), "wb") as f:
    f.write(mid)
with open(os.path.join(pw_mid, "02_text.txt"), "w", encoding="utf-8") as f:
    f.write("passato da midi a testo\n")

# tiny.sf2: SoundFont 2.01 minimale (1 preset 0:0, 1 strumento, 1 campione 64 frame)
def riff_chunk(tag, data):
    pad = b"\x00" if len(data) & 1 else b""
    return tag + struct.pack("<I", len(data)) + data + pad
def riff_list(tag, body):
    return riff_chunk(b"LIST", tag + body)

info_list = riff_list(b"INFO", riff_chunk(b"ifil", struct.pack("<HH", 2, 1)) + riff_chunk(b"INAM", b"tiny\x00\x00"))
smpl_pcm = b"".join(struct.pack("<h", int(8000 * math.sin(2.0 * math.pi * i / 32))) for i in range(64)) + b"\x00" * 92
sdta_list = riff_list(b"sdta", riff_chunk(b"smpl", smpl_pcm))
phdr = struct.pack("<20sHHHIII", b"Piano\x00".ljust(20, b"\x00"), 0, 0, 0, 0, 0, 0) + struct.pack("<20sHHHIII", b"EOP\x00".ljust(20, b"\x00"), 0, 0, 1, 0, 0, 0)
pbag = struct.pack("<HH", 0, 0) + struct.pack("<HH", 1, 0)
pmod = b"\x00" * 10
pgen = struct.pack("<HH", 41, 0) + struct.pack("<HH", 0, 0) # genOper 41 = instrument 0
inst = struct.pack("<20sH", b"Sine\x00".ljust(20, b"\x00"), 0) + struct.pack("<20sH", b"EOI\x00".ljust(20, b"\x00"), 1)
ibag = struct.pack("<HH", 0, 0) + struct.pack("<HH", 1, 0)
imod = b"\x00" * 10
igen = struct.pack("<HH", 53, 0) + struct.pack("<HH", 0, 0) # genOper 53 = sampleID 0
shdr = struct.pack("<20sIIIIIBbHH", b"S0\x00".ljust(20, b"\x00"), 0, 64, 0, 64, 48000, 60, 0, 0, 1) + struct.pack("<20sIIIIIBbHH", b"EOS\x00".ljust(20, b"\x00"), 0, 0, 0, 0, 0, 0, 0, 0, 0)
pdta_list = riff_list(b"pdta",
    riff_chunk(b"phdr", phdr) + riff_chunk(b"pbag", pbag) + riff_chunk(b"pmod", pmod) + riff_chunk(b"pgen", pgen) +
    riff_chunk(b"inst", inst) + riff_chunk(b"ibag", ibag) + riff_chunk(b"imod", imod) + riff_chunk(b"igen", igen) +
    riff_chunk(b"shdr", shdr))
with open(os.path.join(pw_mid, "tiny.sf2"), "wb") as f:
    f.write(riff_chunk(b"RIFF", b"sfbk" + info_list + sdta_list + pdta_list))
PY

# ── 4. Avvia dbus-daemon isolato + mock FileManager1 ─────────────────────────
# Configurazione propria senza cartelle di servizi: con quella di sistema il bus
# avviava da sé il vero xdg-desktop-portal (e ksecretd) alla prima richiesta di
# stampa o di tema, e quei processi restavano in piedi sul desktop dopo le prove.
cat > "$WORK/dbus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=$WORK/bus</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
dbus-daemon --config-file="$WORK/dbus.conf" --fork --print-address --print-pid > "$WORK/dbus.info"
DBUS_ADDR="$(sed -n '1p' "$WORK/dbus.info")"
DBUS_PID="$(sed -n '2p' "$WORK/dbus.info")"
export DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR"

python3 "$HARNESS/mock_dbus_fm.py" "$WORK/dbus.log" "$WORK/dbus.ready" >"$WORK/logs/dbus_mock.log" 2>&1 &
MOCK_DBUS_PID=$!
for _ in $(seq 1 60); do
    [[ -f "$WORK/dbus.ready" ]] && break
    sleep 0.05
done
if [[ ! -f "$WORK/dbus.ready" ]]; then
    echo "gui-check: mock D-Bus non partito" >&2
    cat "$WORK/logs/dbus_mock.log" >&2
    exit 1
fi

# ── 5. Avvia sway headless isolato (1000x700, finestra tiled fissa a 0,0) ────
cat > "$WORK/sway.conf" <<'EOF'
output HEADLESS-1 resolution 1000x700
default_border none
default_floating_border none
gaps inner 0
gaps outer 0
EOF

export XDG_RUNTIME_DIR="$WORK/r"
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
export WLR_BACKENDS=headless
export WLR_RENDERER=pixman
export WLR_LIBINPUT_NO_DEVICES=1
export XDG_CONFIG_HOME="$WORK/home/.config"
export XDG_DATA_HOME="$WORK/home/.local/share"
export XDG_CACHE_HOME="$WORK/cache"
export HOME="$WORK/home"
export PIPEWIRE_RUNTIME_DIR=/nonexistent
export PULSE_SERVER=/nonexistent
export ZUER_MPV_OPTS=ao=null
export PATH="$WORK/fakebin:$PATH"
unset WAYLAND_DISPLAY DISPLAY SWAYSOCK

sway -c "$WORK/sway.conf" >"$WORK/logs/sway.log" 2>&1 &
SWAY_PID=$!
WAYLAND_SOCK=""
for _ in $(seq 1 100); do
    if ! kill -0 "$SWAY_PID" 2>/dev/null; then
        echo "gui-check: sway headless è terminato subito" >&2
        cat "$WORK/logs/sway.log" >&2
        exit 1
    fi
    if [[ -S "$XDG_RUNTIME_DIR/wayland-1" ]]; then
        WAYLAND_SOCK="wayland-1"
        break
    fi
    if [[ -S "$XDG_RUNTIME_DIR/wayland-0" ]]; then
        WAYLAND_SOCK="wayland-0"
        break
    fi
    sleep 0.05
done
sleep 0.15
if [[ -z "$WAYLAND_SOCK" ]] || ! kill -0 "$SWAY_PID" 2>/dev/null; then
    echo "gui-check: sway headless non partito" >&2
    cat "$WORK/logs/sway.log" >&2
    exit 1
fi
export WAYLAND_DISPLAY="$WAYLAND_SOCK"

# Avvia tastiera e puntatore virtuali persistenti su FIFO
mkfifo "$WORK/kbm.fifo" "$WORK/vp.fifo"
exec 3<>"$WORK/kbm.fifo"
exec 4<>"$WORK/vp.fifo"
"$WORK/bin/kbm" <"$WORK/kbm.fifo" >"$WORK/logs/kbm.log" 2>&1 &
KBM_PID=$!
"$WORK/bin/vp" <"$WORK/vp.fifo" >"$WORK/logs/vp.log" 2>&1 &
VP_PID=$!
sleep 0.15

# ── 6. Helper di guida e verifica stato ──────────────────────────────────────
CUR_LOG=""
CUR_NAME=""
PASS=0
FAIL=0
START_ALL="$(date +%s)"

kb() {
    printf '%s\n' "$1" >&3
}

ptr() {
    printf '%s\n' "$1" >&4
}

# Mappa carattere ASCII minuscolo/numero -> codice tasto evdev US
char_to_code() {
    case "$1" in
        a) echo 30 ;; b) echo 48 ;; c) echo 46 ;; d) echo 32 ;; e) echo 18 ;;
        f) echo 33 ;; g) echo 34 ;; h) echo 35 ;; i) echo 23 ;; j) echo 36 ;;
        k) echo 37 ;; l) echo 38 ;; m) echo 50 ;; n) echo 49 ;; o) echo 24 ;;
        p) echo 25 ;; q) echo 16 ;; r) echo 19 ;; s) echo 31 ;; t) echo 20 ;;
        u) echo 22 ;; v) echo 47 ;; w) echo 17 ;; x) echo 45 ;; y) echo 21 ;;
        z) echo 44 ;; /) echo 53 ;; *) return 1 ;;
    esac
}

type_text() {
    local text="$1"
    local delay="${2:-0.02}"
    local i ch code
    for ((i = 0; i < ${#text}; i++)); do
        ch="${text:i:1}"
        code="$(char_to_code "$ch")"
        kb "k $code"
        sleep "$delay"
    done
}

ctrl_key() {
    printf 'd 29\nm 4\nk %s\nu 29\nm 0\n' "$1" >&3
    sleep 0.08
}

last_state_line() {
    grep '^\[state\] ' "$CUR_LOG" 2>/dev/null | tail -n 1 || true
}

# Attende una riga [state] che soddisfi l'espressione regolare (timeout in ms).
wait_state() {
    local regex="$1"
    local timeout_ms="${2:-6000}"
    local start_ms now_ms line
    start_ms="$(date +%s%3N)"
    while true; do
        if [[ -n "$ZUER_PID" ]] && ! kill -0 "$ZUER_PID" 2>/dev/null; then
            return 2
        fi
        line="$(last_state_line)"
        if [[ -n "$line" ]] && grep -qE "$regex" <<<"$line"; then
            return 0
        fi
        now_ms="$(date +%s%3N)"
        if (( now_ms - start_ms >= timeout_ms )); then
            return 1
        fi
        sleep 0.04
    done
}

# Estrae la coordinata X,Y di un rettangolo `hit=...;key=X,Y` dall'ultima riga [state].
get_hit_xy() {
    local key="$1"
    local line val
    line="$(last_state_line)"
    val="$(sed -nE "s/.*${key}=([0-9]+,[0-9]+).*/\1/p" <<<"$line")"
    if [[ -z "$val" ]]; then
        return 1
    fi
    printf '%s %s\n' "${val%,*}" "${val#*,}"
}

get_scroll_y() {
    local line
    line="$(last_state_line)"
    sed -nE 's/.*scroll=-?[0-9]+,(-?[0-9]+).*/\1/p' <<<"$line"
}

get_static_h() {
    local line
    line="$(last_state_line)"
    sed -nE 's/.*static=[0-9]+x([0-9]+).*/\1/p' <<<"$line"
}

get_pan_xy() {
    local line
    line="$(last_state_line)"
    sed -nE 's/.*pan=(-?[0-9]+,-?[0-9]+).*/\1/p' <<<"$line"
}

shot_on_fail() {
    if command -v grim >/dev/null 2>&1; then
        mkdir -p "$FAIL_SHOTS"
        grim "$FAIL_SHOTS/${CUR_NAME}.png" 2>/dev/null || true
        echo "    screenshot salvato: $FAIL_SHOTS/${CUR_NAME}.png" >&2
    fi
}

start_app() {
    CUR_NAME="$1"
    shift
    CUR_LOG="$WORK/logs/${CUR_NAME}.log"
    : > "$CUR_LOG"
    : > "$WORK/dbus.log"
    : > "$WORK/xdg.log"
    rm -f "$WORK/clip.bin" "$WORK/clip.mime"
    ZUER_TEST_STATE=1 "$BIN" "$@" >"$CUR_LOG" 2>&1 &
    ZUER_PID=$!
    # Attendi prima riga [state] con caricamento finito (load=0) e configure 1000px
    if ! wait_state 'load=0' 8000; then
        return 1
    fi
    sleep 0.12
    return 0
}

# Verifica che zuer-gui sia vivo, chiude con Esc (o più Esc se serve), controlla rc=0 e nessun panic.
finish_app() {
    local max_esc="${1:-3}"
    local rc=0
    if [[ -z "$ZUER_PID" ]]; then
        return 0
    fi
    if ! kill -0 "$ZUER_PID" 2>/dev/null; then
        wait "$ZUER_PID" 2>/dev/null || rc=$?
        ZUER_PID=""
        echo "    zuer-gui era già morto prima della chiusura (rc=$rc)" >&2
        return 1
    fi
    local i
    for ((i = 0; i < max_esc; i++)); do
        kb "k 1"
        for _ in $(seq 1 80); do
            if ! kill -0 "$ZUER_PID" 2>/dev/null; then
                break 2
            fi
            sleep 0.05
        done
    done
    if kill -0 "$ZUER_PID" 2>/dev/null; then
        kill "$ZUER_PID" 2>/dev/null || true
        wait "$ZUER_PID" 2>/dev/null || true
        ZUER_PID=""
        echo "    zuer-gui non si è chiuso con Esc" >&2
        return 1
    fi
    wait "$ZUER_PID" || rc=$?
    ZUER_PID=""
    if (( rc != 0 )); then
        echo "    codice di uscita non zero: rc=$rc" >&2
        return 1
    fi
    if grep -qiE 'panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)' "$CUR_LOG"; then
        echo "    rilevato panic/crash/leak nel log:" >&2
        grep -iE 'panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)' "$CUR_LOG" | head -n 5 >&2
        return 1
    fi
    return 0
}

# Esegue un caso di prova in isolamento e registra PASS/FAIL.
run_case() {
    local name="$1"
    local fn="$2"
    if [[ -n "$FILTER" && "$name" != *"$FILTER"* ]]; then
        return 0
    fi
    local t0 t1 dt
    t0="$(date +%s%3N)"
    CUR_NAME="$name"
    if "$fn"; then
        t1="$(date +%s%3N)"
        dt=$(( t1 - t0 ))
        printf '  [OK]   %-34s (%d ms)\n' "$name" "$dt"
        PASS=$(( PASS + 1 ))
    else
        shot_on_fail
        # Assicura che il processo sia terminato prima del caso successivo
        if [[ -n "$ZUER_PID" ]] && kill -0 "$ZUER_PID" 2>/dev/null; then
            kill "$ZUER_PID" 2>/dev/null || true
            wait "$ZUER_PID" 2>/dev/null || true
        fi
        ZUER_PID=""
        t1="$(date +%s%3N)"
        dt=$(( t1 - t0 ))
        printf '  [FAIL] %-34s (%d ms)\n' "$name" "$dt" >&2
        echo "    ultimo stato: $(last_state_line)" >&2
        tail -n 15 "$CUR_LOG" 2>/dev/null | sed 's/^/    | /' >&2
        FAIL=$(( FAIL + 1 ))
    fi
}

# ── 7. Casi di prova ─────────────────────────────────────────────────────────

# 1a. Trascinamento scrollbar rilasciato sopra la barra di ricerca (ab0d71b)
case_drag_release_search_bar() {
    start_app drag_release_search_bar "$WORK/fixtures/long.txt" || return 1
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:.*sbar=[0-9]+,[0-9]+' 4000 || return 1
    type_text "zzz" 0.02
    wait_state 'srch=1:0:1:' 4000 || return 1
    read -r sx sy < <(get_hit_xy sbar) || return 1

    # Aggancia lo scrollbar sul bordo destro (x=994), trascina giù, rilascia sulla barra
    ptr "m 994 30"
    sleep 0.08
    ptr "d"
    sleep 0.06
    ptr "m 994 260"
    sleep 0.10
    ptr "m $sx $sy"
    sleep 0.06
    ptr "u"
    wait_state 'sel=[01]:0:0' 2000 || return 1

    local y_after y_moved
    y_after="$(get_scroll_y)"
    ptr "m 500 560"
    sleep 0.15
    y_moved="$(get_scroll_y)"
    if [[ "$y_after" != "$y_moved" ]]; then
        echo "    lo scroll è rimasto agganciato dopo il rilascio su sbar: $y_after -> $y_moved" >&2
        return 1
    fi
    finish_app 3
}

# 1b. Trascinamento selezione rilasciato sull'etichetta nome file (14ecddf)
case_drag_release_filename() {
    start_app drag_release_filename "$WORK/fixtures/long.txt" || return 1
    ptr "m 500 300"
    wait_state 'lbl=[0-9]+,[0-9]+' 3000 || return 1
    read -r lx ly < <(get_hit_xy lbl) || return 1

    # Inizia selezione testo nel documento, rilascia sopra l'etichetta nome file
    ptr "m 200 220"
    sleep 0.06
    ptr "d"
    sleep 0.06
    ptr "m 360 260"
    sleep 0.06
    ptr "m $lx $ly"
    sleep 0.06
    ptr "u"
    wait_state 'sel=[01]:0:0' 2000 || return 1

    # Muovi ancora: la selezione non deve riprendere e nessun file manager deve aprirsi
    ptr "m 120 400"
    sleep 0.12
    if grep -q 'sel=[01]:1:' <<<"$(last_state_line)"; then
        echo "    la selezione è rimasta agganciata dopo il rilascio sull'etichetta" >&2
        return 1
    fi
    if [[ -s "$WORK/dbus.log" || -s "$WORK/xdg.log" ]]; then
        echo "    il rilascio di un drag ha attivato Mostra nella cartella" >&2
        return 1
    fi
    finish_app 2
}

# 1c. Trascinamento selezione rilasciato sul pulsante stampa (14ecddf)
case_drag_release_print() {
    start_app drag_release_print "$WORK/fixtures/long.txt" || return 1
    ptr "m 500 300"
    wait_state 'pb=[0-9]+,[0-9]+' 3000 || return 1
    read -r px py < <(get_hit_xy pb) || return 1

    ptr "m 200 220"
    sleep 0.06
    ptr "d"
    sleep 0.06
    ptr "m 360 260"
    sleep 0.06
    ptr "m $px $py"
    sleep 0.06
    ptr "u"
    wait_state 'sel=[01]:0:0' 2000 || return 1
    sleep 0.10
    if ! grep -q 'print=none' <<<"$(last_state_line)"; then
        echo "    il rilascio di un drag sul pulsante stampa ha aperto la stampa" >&2
        return 1
    fi
    finish_app 2
}

# 1d. Trascinamento pan PDF rilasciato su «N / Tot» (14ecddf)
case_drag_release_pdf_hud() {
    start_app drag_release_pdf_hud "$WORK/fixtures/pdf60.pdf" || return 1
    wait_state 'page=1/60' 5000 || return 1
    # Zooma con '=' (evdev 13, 2 passi -> 1.21x) per abilitare il pan col sinistro.
    kb "k 13"; sleep 0.05
    kb "k 13"
    wait_state 'zoom=(1\.[1-9]|[2-9]\.)' 3000 || { echo "    zoom sul PDF non riuscito" >&2; return 1; }
    # Attendi la scomparsa del micro-HUD zoom (1.8 s) e muovi il puntatore per
    # far ricomparire «1 / 60» mantenendo zoom > 1.
    local found_hud=0 i
    for i in $(seq 1 30); do
        ptr "m $((480 + (i % 5) * 8)) 350"
        if wait_state 'hud=[0-9]+,[0-9]+' 120; then
            found_hud=1
            break
        fi
    done
    if (( found_hud == 0 )); then
        echo "    HUD «1 / 60» non ricomparso dopo lo zoom" >&2
        return 1
    fi
    read -r hx hy < <(get_hit_xy hud) || return 1

    # Inizia pan al centro e rilascia sopra «1 / 60»
    ptr "m 500 350"
    sleep 0.06
    ptr "d"
    sleep 0.06
    ptr "m 420 300"
    sleep 0.06
    ptr "m $hx $hy"
    sleep 0.06
    ptr "u"
    sleep 0.12
    local pan_after pan_moved
    pan_after="$(get_pan_xy)"
    ptr "m 250 180"
    sleep 0.12
    pan_moved="$(get_pan_xy)"
    if [[ "$pan_after" != "$pan_moved" ]]; then
        echo "    il pan è rimasto agganciato dopo il rilascio su N/Tot: $pan_after -> $pan_moved" >&2
        return 1
    fi
    if ! grep -q 'pjump=0' <<<"$(last_state_line)"; then
        echo "    il rilascio di un drag su N/Tot ha aperto il salto pagina" >&2
        return 1
    fi
    finish_app 2
}

# 2. Clic sul nome del file due volte (cattura il crash 5f03c3b di reveal.zig)
case_click_filename_twice() {
    local rev_file
    rev_file="$(cat "$WORK/fixtures/rev_path.txt")"
    start_app click_filename_twice "$rev_file" || return 1
    ptr "m 500 300"
    wait_state 'lbl=[0-9]+,[0-9]+' 3000 || return 1
    read -r lx ly < <(get_hit_xy lbl) || return 1

    for _ in 1 2; do
        ptr "m $lx $ly"
        sleep 0.05
        ptr "d"
        sleep 0.04
        ptr "u"
        sleep 0.18
        if ! kill -0 "$ZUER_PID" 2>/dev/null; then
            echo "    zuer-gui è andato in crash al clic sul nome del file" >&2
            return 1
        fi
    done

    local calls=0
    if [[ -f "$WORK/dbus.log" ]]; then
        calls="$(wc -l < "$WORK/dbus.log" | tr -d ' ')"
    fi
    if (( calls < 2 )); then
        echo "    attese 2 chiamate ShowItems su D-Bus, ricevute $calls" >&2
        return 1
    fi
    finish_app 2
}

# 3a. Ctrl+C e subito Esc con immagine (cattura 14ecddf: clipboard.waitCopies)
case_copy_image_then_esc() {
    start_app copy_image_then_esc "$WORK/fixtures/img.png" || return 1
    wait_state 'static=1200x800' 5000 || return 1
    # Invia Ctrl+C e subito Esc nella stessa raffica senza pausa in mezzo!
    printf 'd 29\nm 4\nk 46\nu 29\nm 0\nk 1\n' >&3
    local rc=0
    for _ in $(seq 1 120); do
        if ! kill -0 "$ZUER_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    if kill -0 "$ZUER_PID" 2>/dev/null; then
        echo "    zuer-gui non si è chiuso dopo Ctrl+C + Esc" >&2
        return 1
    fi
    wait "$ZUER_PID" || rc=$?
    ZUER_PID=""
    if (( rc != 0 )); then
        echo "    rc=$rc dopo Ctrl+C + Esc su immagine" >&2
        return 1
    fi
    if grep -qiE 'panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)' "$CUR_LOG"; then
        echo "    panic/leak nel log" >&2
        return 1
    fi
    if [[ ! -s "$WORK/clip.bin" ]]; then
        echo "    clip.bin vuoto o assente: la copia PNG non è terminata prima dell'uscita" >&2
        return 1
    fi
    local mime magic
    mime="$(cat "$WORK/clip.mime" 2>/dev/null || true)"
    magic="$(od -An -tx1 -N4 "$WORK/clip.bin" | tr -d ' \n')"
    if [[ "$mime" != "image/png" || "$magic" != "89504e47" ]]; then
        echo "    appunti non PNG valido: mime='$mime' magic='$magic'" >&2
        return 1
    fi
    return 0
}

# 3a-bis. Menu del tasto destro: copia della selezione, seleziona tutto, cerca, chiusura;
# il destro trascinato sposta la finestra e non apre il menu.
right_click() { ptr "m $1 $2"; sleep 0.06; ptr "rd"; sleep 0.05; ptr "ru"; }
menu_click() {
    wait_state "cm$1=[0-9]+,[0-9]+" 2000 || { echo "    menu non aperto" >&2; return 1; }
    local mx my
    read -r mx my < <(get_hit_xy "cm$1") || return 1
    ptr "m $mx $my"; sleep 0.06; ptr "d"; sleep 0.04; ptr "u"
}
menu_gone() {
    for _ in $(seq 1 40); do grep -q 'cm0=' <<<"$(last_state_line)" || return 0; sleep 0.05; done
    echo "    il menu non si è chiuso" >&2; return 1
}
case_context_menu() {
    rm -f "$WORK/clip.bin"
    start_app context_menu "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt .*static=1000x' 4000 || return 1
    # Selezione col mouse, poi destro e «Copia»: la selezione resta e finisce negli appunti.
    ptr "m 200 220"; sleep 0.06; ptr "d"; sleep 0.06; ptr "m 360 260"; sleep 0.06; ptr "u"
    wait_state 'sel=1:0:' 2000 || return 1
    right_click 300 240
    menu_click 0 || return 1
    for _ in $(seq 1 40); do [[ -s "$WORK/clip.bin" ]] && break; sleep 0.05; done
    if ! grep -q 'Riga' "$WORK/clip.bin" 2>/dev/null || (( $(wc -l < "$WORK/clip.bin") > 5 )); then
        echo "    «Copia» non ha copiato la selezione" >&2; return 1
    fi
    wait_state 'sel=1:0:' 2000 || { echo "    «Copia» ha tolto la selezione" >&2; return 1; }
    # Clic fuori: chiude il menu senza toccare la selezione.
    right_click 300 240
    wait_state 'cm0=' 2000 || return 1
    ptr "m 700 600"; sleep 0.06; ptr "d"; sleep 0.04; ptr "u"
    menu_gone || return 1
    if ! grep -q 'sel=1:0:' <<<"$(last_state_line)"; then
        echo "    clic fuori dal menu: selezione persa" >&2; return 1
    fi
    # Nell'angolo il menu resta dentro la finestra; «Seleziona tutto» da tastiera, poi Esc.
    right_click 960 680
    wait_state 'cm0=' 2000 || return 1
    local mx my
    read -r mx my < <(get_hit_xy cm6) || return 1
    if (( mx >= 1000 || my >= 700 )); then echo "    menu fuori dalla finestra: $mx,$my" >&2; return 1; fi
    kb "k 108"; kb "k 108"; kb "k 28"
    rm -f "$WORK/clip.bin"; sleep 0.15
    ctrl_key 46
    for _ in $(seq 1 40); do [[ -s "$WORK/clip.bin" ]] && break; sleep 0.05; done
    grep -q 'Riga 259:' "$WORK/clip.bin" 2>/dev/null || { echo "    «Seleziona tutto» non ha selezionato tutto" >&2; return 1; }
    right_click 300 240
    wait_state 'cm0=' 2000 || return 1
    kb "k 1"
    menu_gone || return 1
    if ! kill -0 "$ZUER_PID" 2>/dev/null; then echo "    Esc sul menu ha chiuso la finestra" >&2; return 1; fi
    # Destro trascinato: sposta la finestra, niente menu.
    ptr "m 300 300"; sleep 0.06; ptr "rd"; sleep 0.06; ptr "m 340 330"; sleep 0.1; ptr "ru"; sleep 0.25
    if grep -q 'cm0=' <<<"$(last_state_line)"; then echo "    il trascinamento ha aperto il menu" >&2; return 1; fi
    # «Cerca» apre la barra.
    right_click 300 240
    menu_click 2 || return 1
    wait_state 'srch=1:' 2000 || { echo "    «Cerca» non ha aperto la barra" >&2; return 1; }
    kb "k 1"; sleep 0.2
    finish_app 2 || return 1

    # Su un'immagine: «Copia immagine», poi le voci della finestra («Chiudi» è l'ultima).
    rm -f "$WORK/clip.bin" "$WORK/clip.mime"
    start_app context_menu "$WORK/fixtures/img.png" || return 1
    wait_state 'static=1200x800' 5000 || return 1
    right_click 300 240
    menu_click 0 || return 1
    for _ in $(seq 1 80); do [[ -s "$WORK/clip.bin" ]] && break; sleep 0.05; done
    [[ "$(cat "$WORK/clip.mime" 2>/dev/null)" == image/png ]] || { echo "    «Copia immagine» non ha copiato un PNG" >&2; return 1; }
    right_click 300 240
    menu_click 4 || return 1
    for _ in $(seq 1 60); do kill -0 "$ZUER_PID" 2>/dev/null || break; sleep 0.05; done
    if kill -0 "$ZUER_PID" 2>/dev/null; then echo "    «Chiudi» non ha chiuso la finestra" >&2; return 1; fi
    local rc=0; wait "$ZUER_PID" || rc=$?
    ZUER_PID=""
    (( rc == 0 )) || { echo "    rc=$rc dopo «Chiudi»" >&2; return 1; }
}

# 3b. Ctrl+C e subito Esc con testo selezionato
case_copy_text_then_esc() {
    start_app copy_text_then_esc "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt .*static=1000x' 4000 || return 1
    ctrl_key 30 # Ctrl+A (seleziona tutto)
    wait_state 'sel=1:' 3000 || return 1
    ctrl_key 46 # Ctrl+C
    sleep 0.02
    kb "k 1"    # Esc subito!
    local rc=0
    for _ in $(seq 1 100); do
        if ! kill -0 "$ZUER_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    if kill -0 "$ZUER_PID" 2>/dev/null; then
        echo "    zuer-gui non si è chiuso dopo Ctrl+C + Esc su testo" >&2
        return 1
    fi
    wait "$ZUER_PID" || rc=$?
    ZUER_PID=""
    if (( rc != 0 )); then
        echo "    rc=$rc dopo Ctrl+C + Esc su testo" >&2
        return 1
    fi
    if grep -qiE 'panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)' "$CUR_LOG"; then
        echo "    panic/leak nel log" >&2
        return 1
    fi
    if ! grep -q 'Riga 001:' "$WORK/clip.bin" 2>/dev/null; then
        echo "    testo copiato non trovato in clip.bin" >&2
        return 1
    fi
    return 0
}

click_md_link() {
    local x="$1" y="$2" id="$3"
    # Porta prima fuori dal link (hov=-1), poi entra (hov=$id): così siamo certi
    # che il motion sia già arrivato a zuer-gui prima di inviare la pressione.
    ptr "m 500 400"
    wait_state 'hov=-1 ' 2000 || return 1
    # Sotto carico è capitato (1 giro su 7, causa non trovata) che l'hover non si
    # accendesse: si muove di un pixel, come un mouse vero, e lo si segnala.
    local i ok=0
    for i in 0 1 2 3; do
        ptr "m $((x + i)) $y"
        if wait_state "hov=${id} " 1500; then ok=1; break; fi
        echo "    avviso: hover sul link $id non acceso al movimento $((i + 1))" >&2
    done
    (( ok == 1 )) || return 1
    ptr "d"; sleep 0.04; ptr "u"
}

# 4. Link Markdown: frecce dopo link e dopo Backspace; salto a altro.md#sezione-due
case_md_links_and_anchor() {
    start_app md_links_and_anchor "$WORK/fixtures/links/a.md" || return 1
    wait_state 'load=0 file=a\.md .*static=1000x' 4000 || return 1

    # Clic su "[vai al file c](c.txt)" (link 0: y=80..93, x=130..200)
    click_md_link 165 86 0 || { echo "    hover su link c.txt non rilevato" >&2; return 1; }
    wait_state 'load=0 file=c\.txt ' 3000 || { echo "    clic su link c.txt non riuscito" >&2; return 1; }

    # Freccia giù da c.txt deve aprire d.txt (non b.txt!)
    kb "k 108"
    wait_state 'load=0 file=d\.txt ' 4000 || { echo "    freccia giù dopo link non ha aperto d.txt" >&2; return 1; }

    # Torniamo con Freccia su fino ad a.md (ordine: a.md, altro.md, b.txt, c.txt, d.txt)
    kb "k 103"; wait_state 'load=0 file=c\.txt ' 3000 || return 1
    kb "k 103"; wait_state 'load=0 file=b\.txt ' 3000 || return 1
    kb "k 103"; wait_state 'load=0 file=altro\.md ' 3000 || return 1
    kb "k 103"; wait_state 'load=0 file=a\.md .*static=1000x' 4000 || return 1

    # Clic su c.txt e poi Backspace -> torna su a.md
    click_md_link 150 86 0 || { echo "    secondo hover su link c.txt non rilevato" >&2; return 1; }
    wait_state 'load=0 file=c\.txt ' 3000 || { echo "    secondo clic su link c.txt non riuscito" >&2; return 1; }
    kb "k 14" # Backspace
    wait_state 'load=0 file=a\.md .*static=1000x' 4000 || { echo "    Backspace non è tornato ad a.md" >&2; return 1; }

    # Adesso clic su "[vai alla sezione due](altro.md#sezione-due)" (link 1: y=115..125, x=130..266)
    click_md_link 175 120 1 || { echo "    hover su link altro.md#sezione-due non rilevato" >&2; return 1; }
    wait_state 'load=0 file=altro\.md ' 3000 || { echo "    clic su link altro.md#sezione-due non riuscito" >&2; return 1; }
    # Deve essere sceso davvero alla sezione (scroll_y > 500)
    wait_state 'load=0 file=altro\.md .*scroll=0,([5-9][0-9]{2}|[1-9][0-9]{3,})' 4000 || {
        echo "    ancora #sezione-due non raggiunta (scroll_y=$(get_scroll_y))" >&2
        return 1
    }

    # Backspace torna ad a.md, poi Freccia giù deve aprire altro.md (il successivo di a.md!)
    kb "k 14"
    wait_state 'load=0 file=a\.md ' 3000 || return 1
    kb "k 108"
    wait_state 'load=0 file=altro\.md ' 3000 || { echo "    freccia giù dopo Backspace non ha aperto altro.md" >&2; return 1; }
    finish_app 2
}

# 5. PDF 60 pagine: "zebra" digitata a 0,2 s/lettera (zeta p.20 -> zebra p.40)
case_pdf_search_zebra_slow() {
    start_app pdf_search_zebra_slow "$WORK/fixtures/pdf60.pdf" || return 1
    wait_state 'load=0 file=pdf60\.pdf .*page=1/60' 5000 || return 1
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "zebra" 0.20
    # Deve terminare sulla pagina 40 con 1 risultato attivo (1/1)
    wait_state 'load=0 file=pdf60\.pdf .*page=40/60 .*srch=1:0:1:1:1' 10000 || {
        echo "    ricerca 'zebra' a 0.2s/lettera fallita" >&2
        return 1
    }
    finish_app 3
}

# 6. Esploratore: filtro senza risultati ("/" "zzz") e poi Esc -> miniature tornano
case_explorer_filter_thumbs() {
    start_app explorer_filter_thumbs "$WORK/fixtures/png20/img_00.png" || return 1
    kb "k 18" # e = apri esploratore
    wait_state 'fx=1:0:20:' 5000 || return 1
    kb "k 53" # / = filtro
    sleep 0.08
    type_text "zzz" 0.03
    wait_state 'fx=1:0:0:0:' 4000 || { echo "    il filtro 'zzz' non ha azzerato le card" >&2; return 1; }
    # Attendi che eventuali worker correnti si fermino
    sleep 0.40
    kb "k 1"  # Esc = chiude e svuota il filtro (resta nell'esploratore)
    # Le 20 card tornano e le miniature visibili devono ripartire (>= 4 pronte)
    wait_state 'fx=1:0:20:([4-9]|[1-9][0-9]):' 8000 || {
        echo "    le miniature non sono ripartite dopo Esc dal filtro vuoto" >&2
        return 1
    }
    finish_app 3
}

# 7. Esploratore: sottocartelle ordinate per data (dir_b > dir_c > dir_a)
case_explorer_sort_dirs_date() {
    start_app explorer_sort_dirs_date "$WORK/fixtures/dirs/z_file.txt" || return 1
    kb "k 18" # e = apri esploratore
    wait_state 'fx=1:0:4:.*:name:' 5000 || return 1
    # Pulsante Ordina in 1000x700: [904, 26, 72, 28] -> centro (940, 40).
    # Un clic passa da Nome -> Data (più recente prima: dir_b,dir_c,dir_a).
    ptr "m 940 40"
    sleep 0.05
    ptr "d"; sleep 0.04; ptr "u"
    wait_state 'fx=1:0:4:[0-9]+:date:dir_b,dir_c,dir_a ' 6000 || {
        echo "    le cartelle non sono in ordine di data decrescente (dir_b,dir_c,dir_a)" >&2
        return 1
    }
    finish_app 3
}

# 8. Workbook .xlsx: cambio foglio con barra di ricerca aperta
case_workbook_sheet_switch_search() {
    start_app workbook_sheet_switch_search "$WORK/fixtures/wb.xlsx" || return 1
    wait_state 'load=0 file=wb\.xlsx .*sheet=Uno ' 5000 || return 1
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "ciao" 0.02
    wait_state 'sheet=Uno .*srch=1:0:1:1:1' 5000 || {
        echo "    ricerca 'ciao' sul foglio Uno non trovata" >&2
        return 1
    }
    # Clic sulla linguetta "Due" nella barra in basso (y=685, x≈85)
    ptr "m 85 685"
    sleep 0.05
    ptr "d"; sleep 0.04; ptr "u"
    wait_state 'load=0 file=wb\.xlsx .*sheet=Due .*srch=1:0:1:2:1' 5000 || {
        echo "    cambio foglio su Due non ha mantenuto la barra aperta / rifatto la ricerca (attesi 2 risultati)" >&2
        return 1
    }
    finish_app 3
}

# 9. Archivio .tar.xz via bsdtar (#75): apre voce con caratteri jolly a[1]*.txt
case_archive_bsdtar_entry() {
    start_app archive_bsdtar_entry "$WORK/fixtures/pack.tar.xz" || return 1
    wait_state 'load=0 file=pack\.tar\.xz ' 5000 || return 1
    # La prima voce dell'archivio è a[1]*.txt: Invio la apre e verifica che il testo
    # mostrato (copiato con Ctrl+A + Ctrl+C) sia esattamente CONTENUTO_ESATTO_JOLLY.
    kb "k 28" # Invio
    wait_state 'seq=3 load=0 file=pack\.tar\.xz ' 5000 || return 1
    # Verifica aprendo la ricerca per "CONTENUTO_ESATTO_JOLLY" (1 risultato)
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "esatto" 0.02
    wait_state 'srch=1:0:1:1:1' 5000 || {
        echo "    la voce a[1]*.txt non contiene 'esatto' (jolly non escapati?)" >&2
        return 1
    }
    finish_app 3
}

# 10. Immagine animata (#72): avanzamento frame, Spazio pausa/riprendi, r/v/Ctrl+C
case_animated_image() {
    start_app animated_image "$WORK/fixtures/anim.gif" || return 1
    # Verifica che i fotogrammi avanzino oltre il 3° frame
    wait_state 'load=0 file=anim\.gif .*anim=([3-9]|[1-9][0-9]+):0 ' 4000 || {
        echo "    l'animazione GIF non sta avanzando" >&2
        return 1
    }
    # Deve avanzare anche a finestra ferma, quando più nient'altro la ridisegna
    # (nome del file già svanito).
    sleep 4
    local f_a f_b
    f_a="$(sed -nE 's/.*anim=([0-9]+):0.*/\1/p' <<<"$(last_state_line)")"
    sleep 1.5
    f_b="$(sed -nE 's/.*anim=([0-9]+):0.*/\1/p' <<<"$(last_state_line)")"
    if (( f_b < f_a + 3 )); then
        echo "    a finestra ferma l'animazione si è bloccata: $f_a -> $f_b in 1,5 s" >&2
        return 1
    fi
    # Spazio mette in pausa
    kb "k 57"
    wait_state 'anim=[0-9]+:1 ' 2000 || { echo "    Spazio non ha messo in pausa l'animazione" >&2; return 1; }
    local f_paused f_later
    f_paused="$(sed -nE 's/.*anim=([0-9]+):1.*/\1/p' <<<"$(last_state_line)")"
    sleep 0.25
    f_later="$(sed -nE 's/.*anim=([0-9]+):1.*/\1/p' <<<"$(last_state_line)")"
    if [[ "$f_paused" != "$f_later" ]]; then
        echo "    in pausa il fotogramma è avanzato: $f_paused -> $f_later" >&2
        return 1
    fi
    # Rotazione (r), sfondo trasparenza (v) e copia PNG del fotogramma corrente (Ctrl+C)
    kb "k 19" # r
    kb "k 47" # v
    ctrl_key 46 # Ctrl+C
    # Riprendi con Spazio e verifica che il fotogramma riparta
    kb "k 57"
    wait_state 'anim=[0-9]+:0 ' 2000 || return 1
    local target=$(( f_paused + 2 ))
    local ok_resume=0 i cur_f
    for i in $(seq 1 30); do
        cur_f="$(sed -nE 's/.*anim=([0-9]+):0.*/\1/p' <<<"$(last_state_line)")"
        if [[ -n "$cur_f" ]] && (( cur_f >= target )); then
            ok_resume=1
            break
        fi
        sleep 0.05
    done
    if (( ok_resume == 0 )); then
        echo "    dopo Spazio l'animazione non è ripartita (ferma a $cur_f)" >&2
        return 1
    fi
    finish_app 2
    # Verifica che Ctrl+C abbia davvero prodotto un PNG valido
    local magic
    magic="$(od -An -tx1 -N4 "$WORK/clip.bin" 2>/dev/null | tr -d ' \n' || true)"
    if [[ "$magic" != "89504e47" ]]; then
        echo "    Ctrl+C su immagine animata non ha copiato un PNG valido (magic='$magic')" >&2
        return 1
    fi
    return 0
}

# 11. Nitidezza allo zoom profondo (#73): PDF sale di DPI e torna al base; Ctrl+C su >4096 copia piena risoluzione
case_hires_zoom_and_copy() {
    # Parte A: PDF 1700x2200 -> zoom profondo -> hi-res (>= 3000 px) senza spostare pan -> '0' torna a 1700x2200
    start_app hires_pdf "$WORK/fixtures/pdf60.pdf" || return 1
    wait_state 'load=0 file=pdf60\.pdf .*page=1/60 .*static=1700x2200 ' 5000 || return 1
    local i
    for i in $(seq 1 18); do
        kb "k 13" # '=' -> zoom in (1.1^18 ≈ 5.56x)
    done
    wait_state 'zoom=([4-9]|[1-9][0-9])\.' 4000 || { echo "    zoom profondo su PDF non raggiunto" >&2; return 1; }
    wait_state 'pan=0,0 .*static=(3[0-9]{3}|[4-9][0-9]{3})x' 8000 || {
        echo "    ri-render hi-res PDF non scattato o pan spostato" >&2
        return 1
    }
    # Torna a vista adattata ('0', evdev 11): deve rilasciare la RAM hi-res e tornare a 1700x2200
    kb "k 11"
    wait_state 'zoom=1\.00 .*static=1700x2200 ' 4000 || {
        echo "    allo zoom-out il PDF non è tornato alla risoluzione base 1700x2200" >&2
        return 1
    }
    # Cambio pagina con l'alta risoluzione attiva e ritorno: la pagina in cache deve
    # avere le misure giuste («!» = buffer e misure non corrispondono: si vede deformata).
    for i in $(seq 1 18); do
        kb "k 13"
    done
    wait_state 'static=(3[0-9]{3}|[4-9][0-9]{3})x[0-9]+ ' 8000 || return 1
    kb "k 109" # PagGiù
    wait_state 'load=0 file=pdf60\.pdf .*page=2/60 .*static=1700x2200 ' 5000 || return 1
    kb "k 104" # PagSu
    wait_state 'load=0 file=pdf60\.pdf .*page=1/60 .*static=1700x2200 ' 5000 || {
        echo "    tornando sulla pagina ingrandita il buffer non ha le misure giuste" >&2
        return 1
    }
    finish_app 2 || return 1

    # Parte B: immagine 4200x640 (> 4096 px) -> apertura ridotta a 4096x624 -> Ctrl+C copia 4200x640 pieno!
    start_app hires_copy "$WORK/fixtures/big4200.png" || return 1
    wait_state 'load=0 file=big4200\.png .*static=4096x62[345] ' 6000 || {
        echo "    big4200.png non aperta ridotta a 4096x624" >&2
        return 1
    }
    ctrl_key 46 # Ctrl+C (avvia copia full-res 4200x640)
    # Attendi che il PNG sia scritto negli appunti (indipendente dal carico CPU;
    # l'uscita immediata con waitCopies è già coperta da copy_image_then_esc).
    local copied=0
    for _ in $(seq 1 160); do
        if [[ -s "$WORK/clip.bin" ]]; then
            copied=1
            break
        fi
        if ! kill -0 "$ZUER_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    finish_app 2 || return 1
    if (( copied == 0 )); then
        echo "    Ctrl+C su big4200.png non ha scritto clip.bin entro 8 s" >&2
        return 1
    fi
    local dims
    dims="$(python3 -c 'import struct; d=open("'"$WORK"'/clip.bin","rb").read(24); assert d[:8]==b"\x89PNG\r\n\x1a\n"; print("%dx%d" % struct.unpack(">II", d[16:24]))' 2>/dev/null || true)"
    if [[ "$dims" != "4200x640" ]]; then
        echo "    Ctrl+C su big4200.png ha copiato '$dims' invece di '4200x640'" >&2
        return 1
    fi
    return 0
}

# 12. Avvio senza argomenti -> schermata iniziale (#88)
case_home_empty_launch() {
    rm -f "$WORK/home/.cache/zuer/recenti"
    start_app home_empty_launch || return 1
    wait_state 'home=1:0:0 ' 4000 || {
        echo "    avvio senza argomenti non ha aperto la schermata iniziale vuota" >&2
        return 1
    }
    finish_app 1
}

# 13. Apertura di un recente da tastiera (Invio) e con il mouse (clic su h0) (#88)
case_home_open_recent_kb_and_mouse() {
    rm -f "$WORK/home/.cache/zuer/recenti"
    # Registra due file reali nei recenti aprendoli e chiudendoli normalmente.
    start_app home_seed_1 "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt ' 4000 || return 1
    finish_app 2 || return 1

    start_app home_seed_2 "$WORK/fixtures/wb.xlsx" || return 1
    wait_state 'load=0 file=wb\.xlsx ' 4000 || return 1
    finish_app 2 || return 1

    # Tastiera: avvio senza argomenti -> home con 2 recenti -> Invio apre wb.xlsx (il più recente).
    start_app home_open_kb || return 1
    wait_state 'home=1:0:2 ' 5000 || {
        echo "    schermata iniziale non mostra i 2 recenti attesi" >&2
        return 1
    }
    kb "k 28" # Invio
    wait_state 'load=0 file=wb\.xlsx .*home=0:' 5000 || {
        echo "    Invio sul recente non ha aperto wb.xlsx" >&2
        return 1
    }
    finish_app 2 || return 1

    # Mouse: avvio senza argomenti -> clic sul centro della prima card (h0) -> apre wb.xlsx.
    start_app home_open_mouse || return 1
    wait_state 'home=1:0:2 .*h0=[0-9]+,[0-9]+' 5000 || {
        echo "    coordinata h0 della prima card recente assente" >&2
        return 1
    }
    read -r hx hy < <(get_hit_xy h0) || return 1
    ptr "m $hx $hy"
    sleep 0.06
    ptr "d"; sleep 0.04; ptr "u"
    wait_state 'load=0 file=wb\.xlsx .*home=0:' 5000 || {
        echo "    clic su recente (h0=$hx,$hy) non ha aperto wb.xlsx" >&2
        return 1
    }
    finish_app 2 || return 1

    # Canc (Delete, evdev 111) toglie una voce dai recenti in RAM e su disco.
    start_app home_del_key || return 1
    wait_state 'home=1:0:2 ' 5000 || return 1
    kb "k 111" # Delete
    wait_state 'home=1:0:1 ' 4000 || {
        echo "    tasto Canc non ha rimosso il recente selezionato" >&2
        return 1
    }
    finish_app 1
}

# 14. Voce cancellata dal disco nascosta su home ma conservata nel file recenti (#88)
case_home_deleted_recent_hidden() {
    rm -f "$WORK/home/.cache/zuer/recenti"
    local ghost="$WORK/fixtures/temp_gone_recent.txt"
    printf 'file temporaneo che sparira dal disco\n' > "$ghost"

    start_app home_del_seed_1 "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt ' 4000 || return 1
    finish_app 2 || return 1

    start_app home_del_seed_2 "$ghost" || return 1
    wait_state 'load=0 file=temp_gone_recent\.txt ' 4000 || return 1
    finish_app 2 || return 1

    rm -f "$ghost"

    start_app home_del_check || return 1
    wait_state 'home=1:0:1 ' 5000 || {
        echo "    la voce cancellata dal disco compare ancora o non è rimasta l'altra voce" >&2
        return 1
    }
    # Verifica che il file salvato conservi comunque il percorso (disco non montato != rimosso).
    if ! grep -aFq "temp_gone_recent.txt" "$WORK/home/.cache/zuer/recenti"; then
        echo "    il controllo esistenza ha rimosso la voce dal file recenti su disco" >&2
        return 1
    fi
    finish_app 1
}

# 15. Esc da esploratore (`e`) e da YouTube (`y`) torna alla schermata iniziale (#88)
case_home_esc_from_overlays() {
    rm -f "$WORK/home/.cache/zuer/recenti"
    start_app home_esc_overlays || return 1
    wait_state 'home=1:0:0 ' 4000 || return 1

    kb "k 18" # e -> esploratore
    wait_state 'fx=1:.*home=0:' 4000 || {
        echo "    tasto 'e' dalla schermata iniziale non ha aperto l'esploratore" >&2
        return 1
    }
    kb "k 1" # Esc -> torna a home
    wait_state 'fx=0:.*home=1:0:' 4000 || {
        echo "    Esc dall'esploratore senza file aperto non è tornato alla schermata iniziale" >&2
        return 1
    }

    kb "k 21" # y -> YouTube (solo se compilato col video)
    if wait_state 'yt=1 ' 1500; then
        kb "k 1" # Esc -> torna a home
        wait_state 'home=1:0:.*yt=0 ' 4000 || {
            echo "    Esc da YouTube senza file aperto non è tornato alla schermata iniziale" >&2
            return 1
        }
    fi
    finish_app 1
}

# 16. Tasto `t`: cambia tema dal vivo preservando la selezione e persiste al riavvio (#86)
case_theme_toggle_and_persist() {
    rm -f "$WORK/home/.cache/zuer/tema"
    start_app theme_toggle_1 "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt .*theme=dark ' 4000 || {
        echo "    tema iniziale atteso dark" >&2
        return 1
    }
    # Seleziona tutto per verificare che il cambio tema conservi la selezione.
    ctrl_key 30 # Ctrl+A
    wait_state 'sel=1:0:0 ' 3000 || return 1

    kb "k 20" # t -> tema chiaro
    wait_state 'sel=1:0:0 .*theme=light ' 4000 || {
        echo "    tasto 't' non ha cambiato tema a light o ha perso la selezione" >&2
        return 1
    }
    finish_app 2 || return 1

    # Riavvio: deve partire già in tema chiaro.
    start_app theme_toggle_2 "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt .*theme=light ' 4000 || {
        echo "    tema light non persistito al riavvio" >&2
        return 1
    }
    # Secondo `t`: torna a scuro (coincide col sistema → cancella user=).
    kb "k 20"
    wait_state 'theme=dark ' 4000 || {
        echo "    secondo 't' non è tornato a dark" >&2
        return 1
    }
    finish_app 2 || return 1
    if grep -q '^user=' "$WORK/home/.cache/zuer/tema" 2>/dev/null; then
        echo "    dopo il ritorno al tema di sistema, user= è rimasto nel file tema" >&2
        return 1
    fi
    return 0
}

# 17. Tasto `t` dentro la barra di ricerca scrive la lettera e non cambia tema (#86)
case_theme_t_in_search_field() {
    rm -f "$WORK/home/.cache/zuer/tema"
    start_app theme_t_search "$WORK/fixtures/long.txt" || return 1
    wait_state 'load=0 file=long\.txt .*theme=dark ' 4000 || return 1
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    # "testo" contiene due 't' e compare su ogni riga di long.txt
    type_text "testo" 0.03
    wait_state 'srch=1:0:1:([1-9][0-9]*):1 .*theme=dark ' 4000 || {
        echo "    't' nella barra di ricerca ha cambiato tema o non è entrato nella query" >&2
        return 1
    }
    kb "k 1" # chiude barra di ricerca
    wait_state 'srch=0:' 2000 || return 1
    finish_app 1
}

# ── 8. Esecuzione ────────────────────────────────────────────────────────────
echo "gui-check: avvio suite su $BIN"
run_case "drag_release_search_bar"     case_drag_release_search_bar
run_case "drag_release_filename"       case_drag_release_filename
run_case "drag_release_print"          case_drag_release_print
run_case "drag_release_pdf_hud"        case_drag_release_pdf_hud
run_case "click_filename_twice"        case_click_filename_twice
run_case "copy_image_then_esc"         case_copy_image_then_esc
run_case "context_menu"                case_context_menu
run_case "copy_text_then_esc"          case_copy_text_then_esc
run_case "md_links_and_anchor"         case_md_links_and_anchor
run_case "pdf_search_zebra_slow"       case_pdf_search_zebra_slow
run_case "explorer_filter_thumbs"      case_explorer_filter_thumbs
run_case "explorer_sort_dirs_date"     case_explorer_sort_dirs_date
run_case "workbook_sheet_switch_search" case_workbook_sheet_switch_search
run_case "archive_bsdtar_entry"        case_archive_bsdtar_entry
run_case "animated_image"              case_animated_image
run_case "hires_zoom_and_copy"         case_hires_zoom_and_copy
# 18. Schermata iniziale: `f` va a schermo intero, Ctrl+P non stampa il nulla (#88)
case_home_keys() {
    rm -f "$WORK/home/.cache/zuer/recenti"
    start_app home_keys || return 1
    wait_state 'home=1:0:0 ' 4000 || return 1
    ctrl_key 25 # Ctrl+P
    sleep 0.4
    if ! grep -q 'print=none' <<<"$(last_state_line)"; then
        echo "    Ctrl+P sulla schermata iniziale propone di stampare" >&2
        return 1
    fi
    kb "k 33" # f -> schermo intero: il primo Esc esce da lì, il secondo chiude
    sleep 0.4
    kb "k 1"
    sleep 0.6
    if ! kill -0 "$ZUER_PID" 2>/dev/null; then
        echo "    'f' non è andato a schermo intero (il primo Esc ha chiuso)" >&2
        return 1
    fi
    finish_app 1
}

# 19. Il portale risponde «tema chiaro»: la finestra già aperta cambia tema e vetro (#86)
case_theme_from_system() {
    rm -f "$WORK/home/.cache/zuer/tema" "$WORK/portal.ready"
    python3 "$HARNESS/mock_dbus_fm.py" /dev/null "$WORK/portal.ready" 2 >"$WORK/logs/portal.log" 2>&1 &
    PORTAL_PID=$!
    local rc=0
    for _ in $(seq 1 60); do [[ -f "$WORK/portal.ready" ]] && break; sleep 0.05; done
    start_app theme_from_system "$WORK/fixtures/long.txt" || rc=1
    if (( rc == 0 )) && ! wait_state 'load=0 file=long\.txt .*theme=light glass=light ' 4000; then
        echo "    il tema chiaro del sistema non è arrivato a testo e vetro" >&2
        rc=1
    fi
    finish_app 1 || rc=1
    kill "$PORTAL_PID" 2>/dev/null; wait "$PORTAL_PID" 2>/dev/null || true
    PORTAL_PID=""
    rm -f "$WORK/home/.cache/zuer/tema"
    return $rc
}

# 20. PipeWire senza uscite: lasciare un audio o un MIDI non blocca la finestra (#91)
case_audio_pipewire_no_sink() {
    if ! command -v pipewire >/dev/null 2>&1; then
        echo "    [SKIP] pipewire non installato" >&2
        return 0
    fi
    local pw_dir="$WORK/pw_rt"
    rm -rf "$pw_dir"
    mkdir -p "$pw_dir"
    chmod 700 "$pw_dir"
    # Avvia pipewire da solo (nessun session manager, nessun bus D-Bus, nessuna uscita).
    env -u WAYLAND_DISPLAY -u DISPLAY \
        XDG_RUNTIME_DIR="$pw_dir" PIPEWIRE_RUNTIME_DIR="$pw_dir" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent" \
        pipewire >"$WORK/logs/pipewire.log" 2>&1 &
    PW_PID=$!
    local ready=0 i
    for i in $(seq 1 60); do
        if [[ -S "$pw_dir/pipewire-0" ]]; then
            ready=1
            break
        fi
        if ! kill -0 "$PW_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    if (( ready == 0 )); then
        echo "    pipewire privato non ha aperto il socket pipewire-0" >&2
        cat "$WORK/logs/pipewire.log" >&2 || true
        kill "$PW_PID" 2>/dev/null || true
        wait "$PW_PID" 2>/dev/null || true
        PW_PID=""
        return 1
    fi

    local rc=0
    local step_kind file_arg sf_env
    for step_kind in audio midi; do
        if [[ "$step_kind" == "audio" ]]; then
            file_arg="$WORK/fixtures/pw_audio/01_tone.wav"
            sf_env=""
        else
            file_arg="$WORK/fixtures/pw_midi/01_song.mid"
            sf_env="$WORK/fixtures/pw_midi/tiny.sf2"
        fi
        CUR_NAME="audio_pipewire_no_sink_${step_kind}"
        CUR_LOG="$WORK/logs/${CUR_NAME}.log"
        : > "$CUR_LOG"
        if [[ -n "$sf_env" ]]; then
            PIPEWIRE_RUNTIME_DIR="$pw_dir" DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent" \
                ZUER_SOUNDFONT="$sf_env" ZUER_TEST_STATE=1 \
                "$BIN" "$file_arg" >"$CUR_LOG" 2>&1 &
        else
            PIPEWIRE_RUNTIME_DIR="$pw_dir" DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent" \
                ZUER_TEST_STATE=1 \
                "$BIN" "$file_arg" >"$CUR_LOG" 2>&1 &
        fi
        ZUER_PID=$!
        # Le frecce durante il caricamento sono ignorate apposta: si aspetta che finisca.
        if ! wait_state "load=0 file=$(basename "$file_arg" | sed 's/\./\\./') " 10000; then
            echo "    $step_kind ancora in caricamento dopo 10 s" >&2
            rc=1
            break
        fi
        # Poi che il player apra PipeWire e riempia l'anello (cap = 1024 frame ≈ 21 ms).
        sleep 1.8
        if ! kill -0 "$ZUER_PID" 2>/dev/null; then
            echo "    zuer-gui terminato prematuramente su $step_kind" >&2
            rc=1
            break
        fi
        # Passa al file di testo accanto (Freccia giù): oltre 2 s = fallimento.
        local t0 t1 dt
        t0="$(date +%s%3N)"
        kb "k 108"
        if ! wait_state 'load=0 file=02_text\.txt ' 2000; then
            t1="$(date +%s%3N)"
            echo "    blocco superato 2 s passando da $step_kind a 02_text.txt ($(( t1 - t0 )) ms)" >&2
            rc=1
            break
        fi
        t1="$(date +%s%3N)"
        dt=$(( t1 - t0 ))
        if (( dt > 2000 )); then
            echo "    cambio da $step_kind troppo lento: ${dt} ms (> 2000 ms)" >&2
            rc=1
            break
        fi
        # Chiudi entro 2 s.
        t0="$(date +%s%3N)"
        kb "k 1"
        local closed=0
        for i in $(seq 1 40); do
            if ! kill -0 "$ZUER_PID" 2>/dev/null; then
                closed=1
                break
            fi
            sleep 0.05
        done
        if (( closed == 0 )); then
            echo "    chiusura dopo $step_kind bloccata oltre 2 s" >&2
            kill -9 "$ZUER_PID" 2>/dev/null || true
            wait "$ZUER_PID" 2>/dev/null || true
            ZUER_PID=""
            rc=1
            break
        fi
        local zrc=0
        wait "$ZUER_PID" || zrc=$?
        ZUER_PID=""
        if (( zrc != 0 )); then
            echo "    uscita non zero su $step_kind: rc=$zrc" >&2
            rc=1
            break
        fi
        if grep -qiE 'panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)' "$CUR_LOG"; then
            echo "    panic/crash/leak nel log su $step_kind" >&2
            rc=1
            break
        fi
    done

    if [[ -n "$ZUER_PID" ]] && kill -0 "$ZUER_PID" 2>/dev/null; then
        kill -9 "$ZUER_PID" 2>/dev/null || true
        wait "$ZUER_PID" 2>/dev/null || true
        ZUER_PID=""
    fi
    if [[ -n "$PW_PID" ]] && kill -0 "$PW_PID" 2>/dev/null; then
        kill "$PW_PID" 2>/dev/null || true
        wait "$PW_PID" 2>/dev/null || true
    fi
    PW_PID=""
    return $rc
}

# 21a. Follow (-f): aggiunta in fondo mantiene lo scroll agganciato al fondo (#82)
case_follow_append_bottom() {
    local fdir="$WORK/follow_bot"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/app.log"
    local i
    for i in $(seq 1 60); do printf 'riga iniziale %03d: log di prova\n' "$i"; done > "$flog"

    start_app follow_append_bottom -f "$flog" || return 1
    wait_state 'load=0 file=app\.log .*static=1000x[0-9]{4,}' 4000 || return 1
    local h0
    h0="$(get_static_h)"

    # Scorri fino in fondo (PagGiù ripetuto, evdev 109)
    for _ in 1 2 3 4 5; do kb "k 109"; sleep 0.06; done
    local target_y=$(( h0 - 700 ))
    local ok_bot=0
    for _ in $(seq 1 40); do
        local sy
        sy="$(get_scroll_y)"
        if [[ -n "$sy" ]] && (( sy >= target_y - 10 )); then ok_bot=1; break; fi
        sleep 0.05
    done
    if (( ok_bot == 0 )); then
        echo "    non raggiunto il fondo iniziale (scroll_y=$(get_scroll_y), target=$target_y)" >&2
        return 1
    fi

    # Accoda 20 righe
    for i in $(seq 61 80); do printf 'riga aggiunta %03d: coda nuova\n' "$i"; done >> "$flog"
    local h1="$h0"
    for _ in $(seq 1 60); do
        h1="$(get_static_h)"
        if [[ -n "$h1" ]] && (( h1 > h0 + 200 )); then break; fi
        sleep 0.05
    done
    if (( h1 <= h0 + 200 )); then
        echo "    altezza non cresciuta dopo append: h0=$h0 h1=$h1" >&2
        return 1
    fi
    local sy1
    sy1="$(get_scroll_y)"
    local want1=$(( h1 - 700 ))
    if (( sy1 < want1 - 12 )); then
        echo "    lo scroll non è rimasto in fondo: sy1=$sy1 atteso>=$(( want1 - 12 )) (h1=$h1)" >&2
        return 1
    fi
    finish_app 1
}

# 21b. Follow (-f): aggiunta mentre si è scorsi in su non muove la vista (#82)
case_follow_append_scrolled_up() {
    local fdir="$WORK/follow_up"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/app.log"
    local i
    for i in $(seq 1 80); do printf 'riga %03d: testo di prova stabile\n' "$i"; done > "$flog"

    start_app follow_append_scrolled_up -f "$flog" || return 1
    wait_state 'load=0 file=app\.log .*static=1000x[0-9]{4,}' 4000 || return 1
    # Scorri un po' giù ma resta lontano dal fondo e attendi la fine dell'inerzia
    kb "k 109"
    wait_state 'scroll=0,[1-9][0-9]+' 3000 || return 1
    local y0="" y_prev="" h0
    for _ in $(seq 1 20); do
        sleep 0.08
        y0="$(get_scroll_y)"
        if [[ -n "$y0" && "$y0" == "$y_prev" ]]; then break; fi
        y_prev="$y0"
    done
    h0="$(get_static_h)"

    for i in $(seq 81 100); do printf 'riga extra %03d: nuova coda\n' "$i"; done >> "$flog"
    local h1="$h0"
    for _ in $(seq 1 60); do
        h1="$(get_static_h)"
        if [[ -n "$h1" ]] && (( h1 > h0 + 200 )); then break; fi
        sleep 0.05
    done
    if (( h1 <= h0 + 200 )); then
        echo "    altezza non cresciuta dopo append: h0=$h0 h1=$h1" >&2
        return 1
    fi
    local y1
    y1="$(get_scroll_y)"
    if [[ "$y1" != "$y0" ]]; then
        echo "    la vista si è mossa durante l'append: scroll_y $y0 -> $y1" >&2
        return 1
    fi
    finish_app 1
}

# 21c. Follow (-f): selezione del testo preservata durante un'aggiunta in coda (#82)
case_follow_selection_preserved() {
    local fdir="$WORK/follow_sel"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/app.log"
    local i
    for i in $(seq 1 50); do printf 'RIGA_%03d contenuto selezionabile stabile\n' "$i"; done > "$flog"

    start_app follow_selection_preserved -f "$flog" || return 1
    wait_state 'load=0 file=app\.log .*static=1000x' 4000 || return 1
    local h0
    h0="$(get_static_h)"

    # Seleziona una porzione sulle prime righe
    ptr "m 80 40"
    sleep 0.05
    ptr "d"
    sleep 0.05
    ptr "m 380 90"
    sleep 0.05
    ptr "u"
    wait_state 'sel=1:0:0' 3000 || { echo "    selezione iniziale non attiva" >&2; return 1; }

    # Aggiungi righe in coda: la selezione deve restare attiva e copiabile!
    for i in $(seq 51 65); do printf 'RIGA_%03d aggiunta in coda\n' "$i"; done >> "$flog"
    local h1="$h0"
    for _ in $(seq 1 60); do
        h1="$(get_static_h)"
        if [[ -n "$h1" ]] && (( h1 > h0 + 150 )); then break; fi
        sleep 0.05
    done
    if (( h1 <= h0 + 150 )); then
        echo "    altezza non cresciuta dopo append: h0=$h0 h1=$h1" >&2
        return 1
    fi
    if ! grep -q 'sel=1:0:0' <<<"$(last_state_line)"; then
        echo "    la selezione è stata persa dopo l'append in coda" >&2
        return 1
    fi
    ctrl_key 46 # Ctrl+C
    sleep 0.15
    if ! grep -q 'RIGA_00' "$WORK/clip.bin" 2>/dev/null; then
        echo "    Ctrl+C dopo append non ha copiato il testo selezionato" >&2
        return 1
    fi
    finish_app 1
}

# 21d. Follow (-f): rotazione per rinomina (file nuovo più lungo del vecchio, #82)
case_follow_rotate_rename() {
    local fdir="$WORK/follow_rot"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/rot.log"
    local i
    for i in $(seq 1 8); do printf 'vecchia riga %02d vecchiotoken\n' "$i"; done > "$flog"

    start_app follow_rotate_rename -f "$flog" || return 1
    wait_state 'load=0 file=rot\.log .*static=1000x' 4000 || return 1

    # Cerca vecchiotoken: deve trovarne 8
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "vecchiotoken" 0.02
    wait_state 'srch=1:0:1:8:1' 4000 || { echo "    ricerca iniziale vecchiotoken fallita" >&2; return 1; }

    # Ruota per rinomina e crea un file NUOVO PIÙ LUNGO (20 righe) senza vecchiotoken
    mv "$flog" "$fdir/rot.log.1"
    for i in $(seq 1 20); do printf 'nuova riga post rotazione %02d nuovorotato\n' "$i"; done > "$flog"

    # Dopo la rotazione vecchiotoken deve scendere a 0 risultati!
    wait_state 'srch=1:0:1:0:0' 4000 || {
        echo "    rotazione per rinomina (file più lungo) non rilevata: vecchiotoken ancora presente" >&2
        return 1
    }
    finish_app 2
}

# 21e. Follow (-f): troncamento in place (#82)
case_follow_truncate() {
    local fdir="$WORK/follow_trunc"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/trunc.log"
    local i
    for i in $(seq 1 60); do printf 'riga lunga iniziale %03d prima del troncamento\n' "$i"; done > "$flog"

    start_app follow_truncate -f "$flog" || return 1
    wait_state 'load=0 file=trunc\.log .*static=1000x[0-9]{4,}' 4000 || return 1

    # Tronca in place a 3 righe
    printf 'dopo troncamento\nriga due\nriga tre\n' > "$flog"

    # Altezza deve scendere sotto 300 px
    local shrunk=0
    for _ in $(seq 1 60); do
        local h
        h="$(get_static_h)"
        if [[ -n "$h" ]] && (( h < 300 )); then shrunk=1; break; fi
        sleep 0.05
    done
    if (( shrunk == 0 )); then
        echo "    troncamento non rilevato: static_h=$(get_static_h)" >&2
        return 1
    fi
    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "troncamento" 0.02
    wait_state 'srch=1:0:1:1:1' 4000 || { echo "    testo dopo troncamento non trovato" >&2; return 1; }
    finish_app 2
}

run_case "home_empty_launch"           case_home_empty_launch
run_case "home_keys"                   case_home_keys
run_case "theme_from_system"           case_theme_from_system
run_case "home_open_recent_kb_and_mouse" case_home_open_recent_kb_and_mouse
run_case "home_deleted_recent_hidden"  case_home_deleted_recent_hidden
run_case "home_esc_from_overlays"      case_home_esc_from_overlays
run_case "theme_toggle_and_persist"    case_theme_toggle_and_persist
run_case "theme_t_in_search_field"     case_theme_t_in_search_field
# -f su un log con colori ANSI e CRLF: il testo mostrato è più corto del file, e la
# posizione da cui riprendere non è la sua lunghezza (le ultime righe si ripetevano).
# Poi si cambia file, il log cresce, e al ritorno non deve mancare né avanzare niente.
wait_static_h() { # <altezza esatta>
    local _i
    for _i in $(seq 1 60); do
        [[ "$(get_static_h)" == "$1" ]] && return 0
        sleep 0.05
    done
    echo "    altezza $(get_static_h), attesa $1" >&2
    return 1
}

case_follow_ansi_crlf() {
    local fdir="$WORK/follow_ansi"
    rm -rf "$fdir" && mkdir -p "$fdir"
    local flog="$fdir/a.log" i h0 lh=20
    printf 'altro file\n' > "$fdir/b.txt"
    for i in $(seq 1 60); do printf '\033[32mINFO\033[0m riga %03d\r\n' "$i"; done > "$flog"

    start_app follow_ansi_crlf -f "$flog" || return 1
    wait_state 'load=0 file=a\.log .*static=1000x' 4000 || return 1
    h0="$(get_static_h)"
    # Oltre il giro di sicurezza del thread (1 s): nessuna riga in più da sola.
    sleep 1.3
    wait_static_h "$h0" || return 1
    printf '\033[31mERRORE\033[0m uno\r\n' >> "$flog"
    wait_static_h $(( h0 + lh )) || return 1

    kb "k 108"
    wait_state 'load=0 file=b\.txt ' 4000 || return 1
    printf '\033[31mERRORE\033[0m due\r\n' >> "$flog"
    kb "k 103"
    wait_state 'load=0 file=a\.log ' 4000 || return 1
    wait_static_h $(( h0 + 2 * lh )) || return 1
    printf '\033[31mERRORE\033[0m tre\r\n' >> "$flog"
    wait_static_h $(( h0 + 3 * lh )) || return 1

    ctrl_key 33 # Ctrl+F
    wait_state 'srch=1:' 3000 || return 1
    type_text "errore" 0.02
    wait_state 'srch=1:0:1:3:' 4000 || { echo "    attese 3 occorrenze di «errore»" >&2; return 1; }
    finish_app 2
}

run_case "audio_pipewire_no_sink"      case_audio_pipewire_no_sink
run_case "follow_append_bottom"        case_follow_append_bottom
run_case "follow_append_scrolled_up"   case_follow_append_scrolled_up
run_case "follow_selection_preserved"  case_follow_selection_preserved
run_case "follow_rotate_rename"        case_follow_rotate_rename
run_case "follow_truncate"             case_follow_truncate
run_case "follow_ansi_crlf"            case_follow_ansi_crlf

TOTAL_S=$(( $(date +%s) - START_ALL ))
echo "gui-check: $PASS ok, $FAIL falliti (${TOTAL_S}s)"
(( FAIL == 0 ))
