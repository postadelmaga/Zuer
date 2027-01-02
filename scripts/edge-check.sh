#!/usr/bin/env bash
# File limite in apertura (§ audit): vuoti, troncati, estensione sbagliata, casuali,
# permessi, link rotti, cartelle, FIFO, molto grandi. Ogni caso deve dare un esito
# (contenuto o errore esplicito) entro 30 s, senza crash. Lanciato da `/`: i plugin
# si trovano accanto all'eseguibile, mai nella cartella corrente.
# Parte GUI (se `sway` è installato): gira solo in uno sway headless avviato
# dallo script (mai nella sessione desktop dell'utente). Verifica che una FIFO
# col nome di un video non finisca aperta (prima mpv ci restava appeso). Muto.
#
#   scripts/edge-check.sh
set -uo pipefail
# Lingua fissa: le prove confrontano testi.
export ZUER_LANG=it
export ZUER_NO_UPDATE_CHECK=1
ROOT=$(cd "$(dirname "$0")/.." && pwd)
Z=$ROOT/zig-out/bin/zuer
W=$(mktemp -d); gp=; sp=
trap '[ -n "$gp" ] && kill -9 $gp 2>/dev/null; [ -n "$sp" ] && kill $sp 2>/dev/null; chmod -R u+rwx "$W"; rm -rf "$W"' EXIT
cd "$W"
: > empty.txt; : > empty.png
printf '\x89PNG\r\n\x1a\n\0\0\0\rIHDR' > trunc.png
printf 'ciao\n' > wrongext.png
head -c 200000 /dev/urandom > random.bin
printf 'a,b\n1,2\n"x,3\n' > bad.csv
printf '\xff\xfe\x00\xd8 \xc3\x28\n' > badutf8.txt
printf 'PK\003\004garbage' > fake.zip; cp fake.zip fake.xlsx
printf 'v 0 0 0\nf 1 2 99\n' > bad.obj
printf 'glTF\x02\0\0\0\xff\xff\xff\x7f' > bad.glb
printf '%%PDF-1.4\ngarbage' > bad.pdf
python3 -c "open('long.txt','w').write(('x'*200000+'\n')*3)"
python3 -c "
l=b'riga di testo per riempire il file 0123456789\n'; open('big.txt','wb').write(l*(300*1024*1024//len(l)))"
mkdir dir; ln -s nonexist broken; mkfifo fifo.txt; mkfifo fifo.mp4
touch noperm.txt; chmod 000 noperm.txt
fail=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FALLITO: $1"; fail=1; fi; }
for f in empty.txt empty.png trunc.png wrongext.png random.bin bad.csv badutf8.txt fake.zip fake.xlsx bad.obj bad.glb bad.pdf long.txt big.txt dir broken fifo.txt fifo.mp4 noperm.txt "$W/nonexist"; do
    t0=$(date +%s%N)
    (cd / && timeout 30 "$Z" --json "$W/$f" > "$W/out" 2> "$W/err"); rc=$?
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    kind=$(head -c 200 "$W/out" | grep -oE '"type":"[a-z]+"' | head -1)
    check "$f: esito ${kind:-nessuno} in $ms ms (rc=$rc)" "[ $rc = 0 ] && [ -n '$kind' ]"
done
# Ogni invocazione con un tetto: un caso che si appende non deve appendere lo script.
json() { (cd / && timeout 30 "$Z" --json "$W/$1"); }
check "empty.txt è testo vuoto, non un errore" "json empty.txt | grep -q '\"type\":\"text\"'"
check "fifo.txt rifiutata come file non regolare" "json fifo.txt | grep -q 'Non è un file regolare'"
check "plugin trovati lanciando da /" "json bad.csv | grep -q '\"type\":\"csv\"'"
# La lingua: dal sistema, da ZUER_LANG, e fino ai plugin (l'errore viene da decoder_glb).
echo "non è un modello" > testo.glb
lang() { (cd / && env -u ZUER_LANG -u LC_ALL -u LC_MESSAGES -u LANGUAGE "$@" timeout 30 "$Z" --json "$W/testo.glb"); }
check "LANG=it_IT → plugin in italiano" "lang LANG=it_IT.UTF-8 | grep -q 'non valido'"
check "LANG=en_US → plugin in inglese" "lang LANG=en_US.UTF-8 | grep -q 'Invalid'"
check "LANG=de_DE → ripiego inglese" "lang LANG=de_DE.UTF-8 | grep -q 'Invalid'"
check "ZUER_LANG=it vince sul sistema" "lang LANG=en_US.UTF-8 ZUER_LANG=it | grep -q 'non valido'"
if command -v sway >/dev/null; then
    mkdir -p "$W/sway-run" && chmod 700 "$W/sway-run"
    printf 'output HEADLESS-1 mode 1000x700\ndefault_border none\n' > "$W/sway.conf"
    env -u WAYLAND_DISPLAY -u DISPLAY -u SWAYSOCK XDG_RUNTIME_DIR="$W/sway-run" \
        WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
        sway -c "$W/sway.conf" > "$W/sway.log" 2>&1 &
    sp=$!
    sway_disp=
    for _ in $(seq 80); do
        sway_disp=$(ls "$W/sway-run" 2>/dev/null | grep -E '^wayland-[0-9]+$' | head -1 || true)
        [ -n "$sway_disp" ] && break
        sleep 0.05
    done
    if [ -n "$sway_disp" ]; then
        mkdir -p "$W/home" "$W/cache"
        env -u DISPLAY -u SWAYSOCK HOME="$W/home" XDG_CACHE_HOME="$W/cache" \
            DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent \
            XDG_RUNTIME_DIR="$W/sway-run" WAYLAND_DISPLAY="$sway_disp" \
            PIPEWIRE_RUNTIME_DIR=/nonexistent PULSE_SERVER=/nonexistent ZUER_MPV_OPTS=ao=null \
            "$ROOT/zig-out/bin/zuer-gui" "$W/fifo.mp4" > "$W/gui.log" 2>&1 &
        gp=$!; sleep 3
        held=$(ls -l /proc/$gp/fd 2>/dev/null | grep -c 'fifo.mp4')
        # SIGKILL: con un player appeso la GUI non uscirebbe al TERM (è il difetto cercato).
        kill -9 $gp 2>/dev/null; wait $gp 2>/dev/null; gp=
        check "GUI (sway headless): la FIFO .mp4 non viene aperta (fd tenuti: $held)" "[ $held = 0 ]"
    else
        echo "(impossibile avviare sway headless: parte GUI saltata)"
    fi
    kill $sp 2>/dev/null; wait $sp 2>/dev/null; sp=
else
    echo "(sway assente: parte GUI saltata)"
fi
exit $fail
