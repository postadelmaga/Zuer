#!/usr/bin/env bash
# Prove del decoder immagini con file veri (tests/images: le immagini di esempio di
# ImageMagick convertite in ogni formato, più casi costruiti apposta) e con file
# corrotti o enormi generati al volo. Gira uguale su Linux, macOS e Windows (Git Bash):
# usa feature-probe, cioè lo stesso registro dei plugin di zuer-gui.
#
#   scripts/image-check.sh <feature-probe> [cartella-immagini]
#
# Esce 1 al primo gruppo di prove fallito; stampa ogni esito.
set -uo pipefail
# Lingua fissa: le prove confrontano testi.
export ZUER_LANG=it
PROBE="$1"
IMG="${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../tests/images" && pwd)}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
case "$(uname -s)" in
  Darwin) OS=macos ;;
  MINGW*|MSYS*|CYGWIN*) OS=windows ;;
  *) OS=linux ;;
esac
DARLING=0
if [[ $OS == macos && -d /Volumes/SystemRoot ]]; then DARLING=1; fi
W() { if [[ $OS == windows ]]; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
PY=python3; command -v python3 >/dev/null || PY=python
FAIL=0
run() { "$PROBE" "$@" 2>&1 | tr -d '\r'; return "${PIPESTATUS[0]}"; }
must() { run "$@" || FAIL=1; }
# Codec di sistema che può mancare (HEIC/AVIF su Windows senza le estensioni dello
# Store): avviso, non errore — ma l'errore dev'essere pulito, non un crash.
optional() {
  local f=$1; shift
  if ! run doc "$(W "$f")"; then
    echo "::warning::$(basename "$f"): codec di sistema assente su $OS"
    run fail "$(W "$f")" "Errore caricamento immagine" || FAIL=1
  fi
}

echo "── formati ($OS)"
for f in rose.png rose.jpg rose16.png logo.png logo.gif logo.bmp logo.tga logo.psd logo.ppm \
         logo.webp alpha.webp anim.webp logo.ico png-entry.ico icon8.ico logo.svg logo.svgz logo.tiff; do
  must doc "$(W "$IMG/$f")"
done
if [[ $OS == windows ]]; then optional "$IMG/logo.avif"; optional "$IMG/rose.heic"
else must doc "$(W "$IMG/logo.avif")"; must doc "$(W "$IMG/rose.heic")"; fi

echo "── contenuto: colori, trasparenza, orientamento EXIF"
must has-alpha "$(W "$IMG/alpha.png")" 1
must rgba "$(W "$IMG/alpha.png")" 0.04 0.05 0 0 0 0 0         # trasparente reale (a=0)
must rgba "$(W "$IMG/alpha.png")" 0.5 0.5 0 0 255 255 0
must has-alpha "$(W "$IMG/alpha.webp")" 1
must rgba "$(W "$IMG/alpha.webp")" 0.04 0.05 0 0 0 0 0
must rgba "$(W "$IMG/alpha.webp")" 0.5 0.5 0 0 255 255 0
must has-alpha "$(W "$IMG/logo.svg")" 1
must rgba "$(W "$IMG/logo.svg")" 0.99 0.02 0 0 0 0 0          # SVG senza sfondo bianco forzato
must rgba "$(W "$IMG/logo.svg")" 0.05 0.3 0 0 255 255 48
must has-alpha "$(W "$IMG/logo.svgz")" 1
must rgba "$(W "$IMG/logo.svgz")" 0.99 0.02 0 0 0 0 0
must rgba "$(W "$IMG/logo.svgz")" 0.05 0.3 0 0 255 255 48
must has-alpha "$(W "$IMG/rose.jpg")" 0
must has-alpha "$(W "$IMG/logo.png")" 0
# Verifica anche nanosvg (senza rsvg-convert nel PATH): niente sfondo bianco forzato.
if [[ $OS != windows ]]; then
  run_no_rsvg() { PATH=/nonexistent "$PROBE" "$@" 2>&1 | tr -d '\r'; return "${PIPESTATUS[0]}"; }
  run_no_rsvg has-alpha "$(W "$IMG/logo.svg")" 1 || FAIL=1
  run_no_rsvg rgba "$(W "$IMG/logo.svg")" 0.99 0.02 0 0 0 0 0 || FAIL=1
  run_no_rsvg rgba "$(W "$IMG/logo.svg")" 0.05 0.3 0 0 255 255 48 || FAIL=1
fi
must pixel "$(W "$IMG/anim.webp")" 0.5 0.5 255 0 0          # primo fotogramma
must pixel "$(W "$IMG/png-entry.ico")" 0.5 0.5 0 0 255      # vince la voce PNG 64x64
must pixel "$(W "$IMG/icon8.ico")" 0.2 0.5 255 0 0          # DIB a palette
must pixel "$(W "$IMG/icon8.ico")" 0.8 0.5 255 255 255
# Sorgente 200x100: metà sinistra rossa, destra blu.
must pixel "$(W "$IMG/orient6.jpg")" 0.5 0.2 255 0 0        # 90° orario: rosso in alto
must pixel "$(W "$IMG/orient6.jpg")" 0.5 0.8 0 0 255
must pixel "$(W "$IMG/orient8.jpg")" 0.5 0.2 0 0 255        # 90° antiorario: blu in alto
must pixel "$(W "$IMG/orient3.jpg")" 0.2 0.5 0 0 255        # 180°: blu a sinistra
# Profilo ICC incorporato (un ProPhoto scritto da zero: primari ROMM, bianco D50,
# gamma 1,8; metà sinistra 70,140,190, destra 60,150,60): i colori vanno convertiti
# in sRGB, come fanno lcms e gli altri visualizzatori (valori attesi da lcms). Coi
# valori grezzi il rosso sbaglierebbe di 60-70; convertiti due volte (se un codec
# di sistema convertisse già) il verde di 30. Per questo la tolleranza è ±12, non
# ±48 (i file con perdita scartano da lcms al più di 7).
for f in prophoto.tiff prophoto-float.tiff prophoto.png prophoto.jpg prophoto.webp; do
  # Sotto Darling CoreGraphics/Onyx2D non applica i profili ICC ai TIFF: lì si
  # controlla solo l'apertura. Su macOS vero ImageIO disegna in kCGColorSpaceSRGB
  # e deve rispettare i valori sRGB (±12) come Linux e Windows (#24).
  if [[ $DARLING == 1 && $f == *.tiff ]]; then must doc "$(W "$IMG/$f")"; continue; fi
  must pixel "$(W "$IMG/$f")" 0.25 0.5 0 169 208 12
  must pixel "$(W "$IMG/$f")" 0.75 0.5 0 180 45 12
done
# HEIC e AVIF (4:2:0, con perdita): lo stesso ProPhoto come profilo, e un Display
# P3 dichiarato coi codici CICP (nclx 12/13/6) invece che con un profilo, metà
# sinistra 90,200,60, destra 60,160,230 (attesi da lcms con un profilo P3
# equivalente; coi valori grezzi il rosso sbaglierebbe di 60-90). Su macOS vero
# ImageIO converte in kCGColorSpaceSRGB; su Windows senza le estensioni dello
# Store restano opzionali, salvo ZUER_HEIF_REQUIRED=1 (il runner che le ha).
heif_check() {
  local f=$1; shift
  case $OS in
    macos) if [[ $DARLING == 1 ]]; then must doc "$(W "$IMG/$f")"; return; fi ;;
    windows) if [[ ${ZUER_HEIF_REQUIRED:-0} != 1 ]] && ! run doc "$(W "$IMG/$f")" >/dev/null; then optional "$IMG/$f"; return; fi ;;
  esac
  while (($#)); do must pixel "$(W "$IMG/$f")" "$1" "$2" "$3" "$4" "$5" 12; shift 5; done
}
# Il codec di Windows legge i file a 8 bit in un pezzo solo con la matrice BT.709 anche se
# dichiarano BT.601: qualche livello di differenza, che il profilo ProPhoto allarga (verde
# 166 invece di 180). Le foto a tessere, come quelle degli iPhone, escono giuste. Il valore a
# metà strada accetta sia quel risultato sia quello corretto, se Microsoft lo sistema.
PROPHOTO_G=180
[[ $OS == windows ]] && PROPHOTO_G=173
for f in prophoto.heic prophoto.avif; do heif_check $f 0.25 0.5 0 169 208 0.75 0.5 0 $PROPHOTO_G 47; done
for f in p3.heic p3.avif; do heif_check $f 0.25 0.5 0 203 7 0.75 0.5 0 163 236; done
# Colori tenui, mai ai limiti: in p3.* una conversione fatta due volte non si vede, perché i
# canali sono già a 0 o al massimo.
heif_check p3-soft.avif 0.25 0.5 158 108 86 0.75 0.5 87 142 108
# HDR 10 bit (BT.2020 PQ e HLG): mappatura dei toni BT.2390 / BT.2408 (203 nit).
# Senza mappatura pq.avif resterebbe grigio slavato (148,148,148 a sinistra) e
# hlg.avif a 191,191,191 invece del bianco diffuso 229. Su macOS ImageIO usa la
# propria curva di tone mapping Apple: lì si controlla l'apertura.
if [[ $OS == macos ]]; then
  must doc "$(W "$IMG/pq.avif")"
  must doc "$(W "$IMG/hlg.avif")"
  must doc "$(W "$IMG/hlg-color.avif")"
else
  heif_check pq.avif 0.25 0.5 229 229 229 0.75 0.5 220 94 33
  heif_check hlg.avif 0.25 0.5 229 229 229 0.75 0.5 137 137 137
  heif_check hlg-color.avif 0.25 0.5 255 55 90 0.75 0.5 72 89 220
fi
# PSD (risorsa 1039, decodificato da stb ovunque): lo stesso ProPhoto. PNG col
# chunk cICP (Display P3, 12/13/0), che vale più di un eventuale iCCP. JPEG in
# scala di grigi con profilo GRAY a curva lineare: 32 → 99, 128 → 188 (lcms);
# coi valori grezzi resterebbero 32 e 128.
must pixel "$(W "$IMG/prophoto.psd")" 0.25 0.5 0 169 208 12
must pixel "$(W "$IMG/prophoto.psd")" 0.75 0.5 0 180 45 12
must pixel "$(W "$IMG/p3-cicp.png")" 0.25 0.5 0 203 7 12
must pixel "$(W "$IMG/p3-cicp.png")" 0.75 0.5 0 163 236 12
must pixel "$(W "$IMG/gray-linear.jpg")" 0.25 0.5 99 99 99 12
must pixel "$(W "$IMG/gray-linear.jpg")" 0.75 0.5 188 188 188 12
# Spazi colore non-RGB (CMYK e CIELab): ImageMagick con pam:- deve convertirli in
# sRGB (mai leggere CMYK come RGBA o Lab come RGB grezzo). Su Windows WIC gestisce
# CMYK ma non i TIFF CIELab.
# ImageIO (macOS) e WIC (Windows) usano i profili di sistema e non la formula semplice:
# i colori giusti lì sono altri, misurati sui runner.
if [[ $OS == macos ]]; then
  must pixel "$(W "$IMG/cmyk.tiff")" 0.25 0.5 216 35 42 24
  must pixel "$(W "$IMG/cmyk.tiff")" 0.75 0.5 41 45 120 24
  must pixel "$(W "$IMG/lab.tiff")" 0.25 0.5 250 0 7 24
  must pixel "$(W "$IMG/lab.tiff")" 0.75 0.5 91 0 255 24
elif [[ $OS == windows ]]; then
  must pixel "$(W "$IMG/cmyk.tiff")" 0.25 0.5 228 50 43 24
  must pixel "$(W "$IMG/cmyk.tiff")" 0.75 0.5 66 40 116 24
else
  must pixel "$(W "$IMG/cmyk.tiff")" 0.25 0.5 255 0 0 24
  must pixel "$(W "$IMG/cmyk.tiff")" 0.75 0.5 0 0 255 24
  must pixel "$(W "$IMG/lab.tiff")" 0.25 0.5 255 0 0 24
  must pixel "$(W "$IMG/lab.tiff")" 0.75 0.5 0 0 255 24
fi
OUT="$(run doc "$(W "$IMG/orient6.jpg")")"; echo "$OUT"
grep -q 'immagine 80x160' <<<"$OUT" || { echo "FALLITO: orient6.jpg non ruotata (attese 80x160 da 200x100)"; FAIL=1; }

echo "── file corrotti, vuoti, enormi"
"$PY" - "$(W "$IMG")" "$(W "$TMP")" <<'EOF'
import os, struct, sys, zlib
img, tmp = sys.argv[1], sys.argv[2]
def cut(src, n, dst):
    b = open(os.path.join(img, src), 'rb').read(); open(os.path.join(tmp, dst), 'wb').write(b[:n])
cut('logo.png', 300, 'troncato.png')
cut('rose.jpg', 400, 'troncato.jpg')
cut('logo.webp', 200, 'troncato.webp')
cut('logo.tiff', 500, 'troncato.tiff')
open(os.path.join(tmp, 'vuoto.png'), 'wb').close()
open(os.path.join(tmp, 'spazzatura.jpg'), 'wb').write(os.urandom(4096))
open(os.path.join(tmp, 'rotto.svg'), 'w').write('<svg xmlns="http://www.w3.org/2000/svg"><rect')
def png(path, w, h):
    # Righe tutte uguali (strisce verticali): il PNG compresso resta piccolo anche a
    # 13000 px, e l'immagine non è di un colore solo.
    row = b'\x00' + (b'\x00\x00\x00' * 50 + b'\xff\xff\xff' * 50) * (w // 100) + b'\x80\x80\x80' * (w % 100)
    z = zlib.compressobj(9); data = b''.join(z.compress(row) for _ in range(h)) + z.flush()
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    open(path, 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                           + chunk(b'IDAT', data) + chunk(b'IEND', b''))
png(os.path.join(tmp, 'grande.png'), 9000, 9000)      # 81 Mpx: si apre
png(os.path.join(tmp, 'enorme.png'), 13000, 12000)    # 156 Mpx: oltre il tetto
EOF
for f in troncato.webp troncato.tiff vuoto.png spazzatura.jpg; do
  must fail "$(W "$TMP/$f")" "Errore"
done
# Esito accettabile in entrambi i modi, purché senza crash: JPEG e PNG troncati si
# mostrano fino a dove arrivano (stb per i JPEG; ImageIO su macOS anche per i PNG),
# come nei browser; un SVG rotto lo rende ImageMagick su Linux e dà errore altrove.
for f in troncato.jpg troncato.png rotto.svg; do
  OUT="$(run doc "$(W "$TMP/$f")")"; RC=$?; echo "$OUT"
  grep -qE '^(ok|FALLITO): ' <<<"$OUT" && [[ $RC -le 1 ]] || { echo "FALLITO: $f ha fatto cadere il processo (rc=$RC)"; FAIL=1; }
done
must fail "$(W "$TMP/enorme.png")" "troppo grande"
must doc "$(W "$TMP/grande.png")"

echo "── JPEG grandi (> 4096 px): riduzione, orientamento, colore, troncamento, limite 150 MP"
"$PY" - "$(W "$IMG")" "$(W "$TMP")" <<'EOF'
import os, struct, sys

img_dir, tmp_dir = sys.argv[1], sys.argv[2]

QT_LUMA = bytes([1] + [16] * 63)
QT_CHROMA = bytes([1] + [16] * 63)
DC_LUMA_BITS = bytes([0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0])
DC_LUMA_VALS = bytes([0,1,2,3,4,5,6,7,8,9,10,11])
DC_CHROMA_BITS = bytes([0,3,1,1,1,1,1,1,1,1,1,0,0,0,0,0])
DC_CHROMA_VALS = bytes([0,1,2,3,4,5,6,7,8,9,10,11])
AC_LUMA_BITS = bytes([0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,125])
AC_LUMA_VALS = bytes([
    0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,
    0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,
    0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
    0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,
    0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,
    0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
    0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,
    0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,
    0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
    0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
    0xf9,0xfa
])
AC_CHROMA_BITS = bytes([0,2,1,2,4,4,3,4,7,5,4,4,0,1,2,119])
AC_CHROMA_VALS = bytes([
    0x00,0x01,0x02,0x03,0x11,0x04,0x05,0x21,0x31,0x06,0x12,0x41,0x51,0x07,0x61,0x71,
    0x13,0x22,0x32,0x81,0x08,0x14,0x42,0x91,0xa1,0xb1,0xc1,0x09,0x23,0x33,0x52,0xf0,
    0x15,0x62,0x72,0xd1,0x0a,0x16,0x24,0x34,0xe1,0x25,0xf1,0x17,0x18,0x19,0x1a,0x26,
    0x27,0x28,0x29,0x2a,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,
    0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,
    0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x82,0x83,0x84,0x85,0x86,0x87,
    0x88,0x89,0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,
    0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,
    0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,
    0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
    0xf9,0xfa
])

def build_codes(bits, vals):
    codes, code, idx = {}, 0, 0
    for length in range(1, 17):
        for _ in range(bits[length - 1]):
            codes[vals[idx]] = (code, length)
            code += 1
            idx += 1
        code <<= 1
    return codes

DC_L = build_codes(DC_LUMA_BITS, DC_LUMA_VALS)
DC_C = build_codes(DC_CHROMA_BITS, DC_CHROMA_VALS)
AC_L = build_codes(AC_LUMA_BITS, AC_LUMA_VALS)
AC_C = build_codes(AC_CHROMA_BITS, AC_CHROMA_VALS)

def seg(marker, payload):
    return b'\xff' + bytes([marker]) + struct.pack('>H', len(payload) + 2) + payload

def rgb_to_ycbcr(r, g, b):
    y  = max(0, min(255, round(0.299 * r + 0.587 * g + 0.114 * b)))
    cb = max(0, min(255, round(128 - 0.168736 * r - 0.331264 * g + 0.5 * b)))
    cr = max(0, min(255, round(128 + 0.5 * r - 0.418688 * g - 0.081312 * b)))
    return (y, cb, cr)

def exif_orient_seg(orient):
    body = b'Exif\x00\x00MM' + struct.pack('>HIHHHIHHI', 42, 8, 1, 0x0112, 3, 1, orient, 0, 0)
    return seg(0xE1, body)

def extract_icc_segs(jpg_path):
    b = open(jpg_path, 'rb').read()
    segs, i = bytearray(), 2
    while i + 4 <= len(b) and b[i] == 0xFF:
        m = b[i + 1]
        if m in (0xDA, 0xD9):
            break
        n = struct.unpack('>H', b[i + 2:i + 4])[0]
        if m == 0xE2 and b[i + 4:i + 16] == b'ICC_PROFILE\x00':
            segs += b[i:i + 2 + n]
        i += 2 + n
    assert segs, "ICC_PROFILE assente in prophoto.jpg"
    return bytes(segs)

def dc_bits(diff, tbl):
    if diff == 0:
        return [tbl[0]]
    cat = abs(diff).bit_length()
    val = diff if diff > 0 else ((1 << cat) - 1 + diff)
    return [tbl[cat], (val, cat)]

def build_jpeg_quadrants(w, h, colors_rgb, extra_segs=b''):
    mw, mh = w // 16, h // 16
    colors = [rgb_to_ycbcr(*c) for c in colors_rgb]

    def encode_row(left, right):
        out, buf, nbits = bytearray(), 0, 0
        def emit(val, length):
            nonlocal buf, nbits
            buf = (buf << length) | val
            nbits += length
            while nbits >= 8:
                nbits -= 8
                byte = (buf >> nbits) & 0xFF
                out.append(byte)
                if byte == 0xFF:
                    out.append(0x00)
            buf &= (1 << nbits) - 1 if nbits else 0

        ldc = tuple((c - 128) * 8 for c in left)
        rdc = tuple((c - 128) * 8 for c in right)
        prev = [0, 0, 0]
        half = mw // 2
        for dy in (ldc[0] - prev[0], 0, 0, 0):
            for v, l in dc_bits(dy, DC_L): emit(v, l)
            emit(*AC_L[0])
        prev[0] = ldc[0]
        for ci, cv in enumerate((ldc[1], ldc[2]), 1):
            for v, l in dc_bits(cv - prev[ci], DC_C): emit(v, l)
            emit(*AC_C[0])
            prev[ci] = cv
        for _ in range(half - 1):
            emit(0x28A28A00, 32)
        for dy in (rdc[0] - prev[0], 0, 0, 0):
            for v, l in dc_bits(dy, DC_L): emit(v, l)
            emit(*AC_L[0])
        prev[0] = rdc[0]
        for ci, cv in enumerate((rdc[1], rdc[2]), 1):
            for v, l in dc_bits(cv - prev[ci], DC_C): emit(v, l)
            emit(*AC_C[0])
            prev[ci] = cv
        for _ in range(mw - half - 1):
            emit(0x28A28A00, 32)
        if nbits:
            byte = ((buf << (8 - nbits)) | ((1 << (8 - nbits)) - 1)) & 0xFF
            out.append(byte)
            if byte == 0xFF:
                out.append(0x00)
        return bytes(out)

    top_row = encode_row(colors[0], colors[1])
    bot_row = encode_row(colors[2], colors[3])
    half_h = mh // 2
    scan = []
    for ry in range(mh):
        scan.append(top_row if ry < half_h else bot_row)
        if ry + 1 < mh:
            scan.append(b'\xff' + bytes([0xD0 + (ry % 8)]))

    data = bytearray(b'\xff\xd8')
    data += seg(0xE0, b'JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00')
    data += extra_segs
    data += seg(0xDB, b'\x00' + QT_LUMA)
    data += seg(0xDB, b'\x01' + QT_CHROMA)
    data += seg(0xC0, struct.pack('>BHHB', 8, h, w, 3) + bytes([1,0x22,0, 2,0x11,1, 3,0x11,1]))
    data += seg(0xC4, b'\x00' + DC_LUMA_BITS + DC_LUMA_VALS)
    data += seg(0xC4, b'\x10' + AC_LUMA_BITS + AC_LUMA_VALS)
    data += seg(0xC4, b'\x01' + DC_CHROMA_BITS + DC_CHROMA_VALS)
    data += seg(0xC4, b'\x11' + AC_CHROMA_BITS + AC_CHROMA_VALS)
    data += seg(0xDD, struct.pack('>H', mw))
    data += seg(0xDA, bytes([3, 1,0x00, 2,0x11, 3,0x11, 0,63,0]))
    data += b''.join(scan)
    data += b'\xff\xd9'
    return bytes(data)

quad_colors = [(220, 30, 30), (30, 200, 40), (30, 50, 220), (230, 210, 30)]
base_jpg = build_jpeg_quadrants(8192, 4096, quad_colors)
open(os.path.join(tmp_dir, 'grande4k.jpg'), 'wb').write(base_jpg)
open(os.path.join(tmp_dir, 'grande4k-o6.jpg'), 'wb').write(
    build_jpeg_quadrants(8192, 4096, quad_colors, exif_orient_seg(6))
)
open(os.path.join(tmp_dir, 'grande4k-o8.jpg'), 'wb').write(
    build_jpeg_quadrants(8192, 4096, quad_colors, exif_orient_seg(8))
)
icc_segs = extract_icc_segs(os.path.join(img_dir, 'prophoto.jpg'))
open(os.path.join(tmp_dir, 'grande4k-prophoto.jpg'), 'wb').write(
    build_jpeg_quadrants(8192, 4096, [(70, 140, 190), (60, 150, 60), (70, 140, 190), (60, 150, 60)], icc_segs)
)
open(os.path.join(tmp_dir, 'grande4k-troncato.jpg'), 'wb').write(base_jpg[:len(base_jpg) // 2])

# Scala di grigi (un solo componente, blocchi 8x8): metà sinistra 64, destra 160.
def build_jpeg_gray(w, h, left, right):
    half = w // 16
    ldc, rdc = (left - 128) * 8, (right - 128) * 8
    def block(diff):
        return ''.join(format(v, '0%db' % l) for v, l in dc_bits(diff, DC_L) + [AC_L[0]])
    bits = block(ldc) + block(0) * (half - 1) + block(rdc - ldc) + block(0) * (w // 8 - half - 1)
    bits += '1' * (-len(bits) % 8)
    row = int(bits, 2).to_bytes(len(bits) // 8, 'big').replace(b'\xff', b'\xff\x00')
    data = b'\xff\xd8' + seg(0xE0, b'JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00')
    data += seg(0xDB, b'\x00' + QT_LUMA)
    data += seg(0xC0, struct.pack('>BHHB', 8, h, w, 1) + bytes([1, 0x11, 0]))
    data += seg(0xC4, b'\x00' + DC_LUMA_BITS + DC_LUMA_VALS)
    data += seg(0xC4, b'\x10' + AC_LUMA_BITS + AC_LUMA_VALS)
    data += seg(0xDD, struct.pack('>H', w // 8))
    data += seg(0xDA, bytes([1, 1, 0x00, 0, 63, 0]))
    rows = h // 8
    for y in range(rows):
        data += row + (b'\xff' + bytes([0xD0 + y % 8]) if y + 1 < rows else b'\xff\xd9')
    return data
open(os.path.join(tmp_dir, 'grande4k-grigio.jpg'), 'wb').write(build_jpeg_gray(8192, 4096, 64, 160))

# JPEG da 156 MP (13000x12000 > 150 MP): solo intestazione + pochi byte di scan.
huge = bytearray(b'\xff\xd8')
huge += seg(0xE0, b'JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00')
huge += seg(0xDB, b'\x00' + QT_LUMA)
huge += seg(0xC0, struct.pack('>BHHB', 8, 12000, 13000, 3) + bytes([1,0x22,0, 2,0x11,1, 3,0x11,1]))
huge += seg(0xC4, b'\x00' + DC_LUMA_BITS + DC_LUMA_VALS)
huge += seg(0xC4, b'\x10' + AC_LUMA_BITS + AC_LUMA_VALS)
huge += seg(0xC4, b'\x01' + DC_CHROMA_BITS + DC_CHROMA_VALS)
huge += seg(0xC4, b'\x11' + AC_CHROMA_BITS + AC_CHROMA_VALS)
huge += seg(0xDA, bytes([3, 1,0x00, 2,0x11, 3,0x11, 0,63,0]))
huge += b'\x28\xa2\x8a\x00\xff\xd9'
open(os.path.join(tmp_dir, 'enorme.jpg'), 'wb').write(huge)
EOF

run_gui() { ZUER_GUI=1 "$PROBE" "$@" 2>&1 | tr -d '\r'; return "${PIPESTATUS[0]}"; }
must_gui() { run_gui "$@" || FAIL=1; }
check_bench() {
  local f=$1 mode=$2 want=$3
  local out; out="$(run decode-bench "$(W "$f")" "$mode" 1)"; local rc=$?
  echo "$out"
  if [[ $rc != 0 ]] || ! grep -q "$want" <<<"$out"; then
    echo "FALLITO: $(basename "$f") ($mode): atteso '$want'"
    FAIL=1
  fi
}

# 8192x4096 a 4 angoli: dimensioni ridotte, originali e colori in full (4096) e coarse (512).
check_bench "$TMP/grande4k.jpg" full   "width=4096 height=2048 orig_width=8192 orig_height=4096"
check_bench "$TMP/grande4k.jpg" coarse "width=512 height=256 orig_width=8192 orig_height=4096"
must_gui pixel "$(W "$TMP/grande4k.jpg")" 0.15 0.15 220 30 30 24
must_gui pixel "$(W "$TMP/grande4k.jpg")" 0.85 0.15 30 200 40 24
must_gui pixel "$(W "$TMP/grande4k.jpg")" 0.15 0.85 30 50 220 24
must_gui pixel "$(W "$TMP/grande4k.jpg")" 0.85 0.85 230 210 30 24
# Anche con ZUER_IMAGE_SCALED=0 (percorso storico forzato) il risultato coincide.
OUT_NOSCALE="$(ZUER_IMAGE_SCALED=0 "$PROBE" decode-bench "$(W "$TMP/grande4k.jpg")" full 1 2>&1 | tr -d '\r')"
RC_NOSCALE=$?; echo "$OUT_NOSCALE"
[[ $RC_NOSCALE == 0 ]] && grep -q "width=4096 height=2048 orig_width=8192 orig_height=4096" <<<"$OUT_NOSCALE" || { echo "FALLITO: ZUER_IMAGE_SCALED=0"; FAIL=1; }

# Aprire tante foto non deve accumulare memoria: ogni immagine ridotta pesa 32 MB, quindi
# trattenerne una a giro darebbe quasi 300 MB in più fra il primo e il decimo.
OUT="$(run decode-bench "$(W "$TMP/grande4k.jpg")" full 10)"; echo "$OUT"
"$PY" -c '
import re, sys
kv = dict(re.findall(r"(\w+)=(\S+)", sys.argv[1]))
first, last = float(kv["peak_first_mb"]), float(kv["peak_mb"])
sys.exit(first <= 0 or last - first > 120)' "$OUT" || { echo "FALLITO: la memoria cresce a ogni immagine aperta (o non è stata misurata)"; FAIL=1; }

# Orientamento EXIF 6 (90° orario): dimensioni e originali scambiati, angoli ruotati una sola volta.
check_bench "$TMP/grande4k-o6.jpg" full   "width=2048 height=4096 orig_width=4096 orig_height=8192"
check_bench "$TMP/grande4k-o6.jpg" coarse "width=256 height=512 orig_width=4096 orig_height=8192"
must_gui pixel "$(W "$TMP/grande4k-o6.jpg")" 0.15 0.15 30 50 220 24
must_gui pixel "$(W "$TMP/grande4k-o6.jpg")" 0.85 0.15 220 30 30 24
must_gui pixel "$(W "$TMP/grande4k-o6.jpg")" 0.15 0.85 230 210 30 24
must_gui pixel "$(W "$TMP/grande4k-o6.jpg")" 0.85 0.85 30 200 40 24

# Orientamento EXIF 8 (90° antiorario).
check_bench "$TMP/grande4k-o8.jpg" full   "width=2048 height=4096 orig_width=4096 orig_height=8192"
check_bench "$TMP/grande4k-o8.jpg" coarse "width=256 height=512 orig_width=4096 orig_height=8192"
must_gui pixel "$(W "$TMP/grande4k-o8.jpg")" 0.15 0.15 30 200 40 24
must_gui pixel "$(W "$TMP/grande4k-o8.jpg")" 0.85 0.15 230 210 30 24
must_gui pixel "$(W "$TMP/grande4k-o8.jpg")" 0.15 0.85 220 30 30 24
must_gui pixel "$(W "$TMP/grande4k-o8.jpg")" 0.85 0.85 30 50 220 24

# Profilo ICC ProPhoto su JPEG > 4096 px (±12: una doppia conversione sballa il verde di ~30).
# Sotto Darling Onyx2D/CoreGraphics non applica i profili ICC nei CGImage (come per
# prophoto.tiff sopra): lì si verificano apertura, dimensioni e il ripiego ZUER_IMAGE_SCALED=0.
check_bench "$TMP/grande4k-prophoto.jpg" full "width=4096 height=2048 orig_width=8192 orig_height=4096"
if [[ $DARLING == 1 ]]; then
  must_gui doc "$(W "$TMP/grande4k-prophoto.jpg")"
  ZUER_GUI=1 ZUER_IMAGE_SCALED=0 "$PROBE" pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.25 0.5 0 169 208 12 2>&1 | tr -d '\r' || FAIL=1
  ZUER_GUI=1 ZUER_IMAGE_SCALED=0 "$PROBE" pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.75 0.5 0 180 45 12 2>&1 | tr -d '\r' || FAIL=1
else
  must_gui pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.25 0.5 0 169 208 12
  must_gui pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.75 0.5 0 180 45 12
  must pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.25 0.5 0 169 208 12
  must pixel "$(W "$TMP/grande4k-prophoto.jpg")" 0.75 0.5 0 180 45 12
fi

# Scala di grigi: stessi valori del file, senza la curva di un profilo grigio di sistema.
check_bench "$TMP/grande4k-grigio.jpg" full "width=4096 height=2048 orig_width=8192 orig_height=4096"
must_gui pixel "$(W "$TMP/grande4k-grigio.jpg")" 0.25 0.5 64 64 64 12
must_gui pixel "$(W "$TMP/grande4k-grigio.jpg")" 0.75 0.5 160 160 160 12
must pixel "$(W "$TMP/grande4k-grigio.jpg")" 0.25 0.5 64 64 64 12

# JPEG grande troncato a metà: si apre ancora fino a dove arriva (ripiego su stb se serve).
must_gui doc "$(W "$TMP/grande4k-troncato.jpg")"
must_gui pixel "$(W "$TMP/grande4k-troncato.jpg")" 0.15 0.15 220 30 30 48
must doc "$(W "$TMP/grande4k-troncato.jpg")"

# JPEG > 150 MP: errore "troppo grande" dall'header prima di decodificare.
must_gui fail "$(W "$TMP/enorme.jpg")" "troppo grande"
must fail "$(W "$TMP/enorme.jpg")" "troppo grande"

[[ $FAIL == 0 ]] && echo "image-check: tutto ok" || echo "image-check: FALLITO"
exit "$FAIL"
