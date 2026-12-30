#!/usr/bin/env bash
# Verifica di un ramo Zuer in copia isolata (zig-out/tmp/verifica-work) contro
# Zicro al commit di .github/zicro.ref, riusando worktree e cache Zig
# (zig-out/tmp/verifica-cache) fra una corsa e l'altra.
#
# Uso:
#   scripts/verifica.sh [opzioni] [base]
#
# Opzioni:
#   --rapida       solo fmt, build e test sulla cima del ramo (~5 s a cache calda).
#   --cross        include la cross-compilazione Windows e macOS (Debug) e, se c'è
#                  un NDK, la libreria Android (la CI non la compila).
#   --per-commit   controlla fmt, build e test su ogni commit in base..HEAD.
#   --rilascio     aggiunge ReleaseSafe, cross ReleaseFast, gui-check ReleaseSafe,
#                  hostile-check e video-check forzati (prima di un tag).
#   --senza-cache  rimuove worktree e cache persistenti prima di iniziare.
#   base           rif. git di confronto per il diff (default: main).
#
# Modalità predefinita (prima di push/merge, ~1–2 min a cache calda):
#   - fmt, build, test sulla cima del ramo contro .github/zicro.ref;
#   - compilazione di feature-probe e dei benchmark (`zig build bench`);
#   - edge-check, image-check, office-check, pdf-check;
#   - gui-check (Debug, con SafeAllocator);
#   - hostile-check solo se il diff tocca decoder/archivi;
#   - video-check solo se il diff tocca video/audio/YouTube.
#   (Windows/macOS girano con --cross/--rilascio e nel job `cross` della CI.)
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ZICRO_SRC="$(cd "$REPO/.." && pwd)/Zicro"

RAPIDA=0
CROSS=0
PER_COMMIT=0
RILASCIO=0
NO_CACHE=0
BASE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --rapida)      RAPIDA=1; shift ;;
        --cross)       CROSS=1; shift ;;
        --per-commit)  PER_COMMIT=1; shift ;;
        --rilascio)    RILASCIO=1; CROSS=1; shift ;;
        --senza-cache) NO_CACHE=1; shift ;;
        -h|--help)
            sed -n '2,24p' "$0"
            exit 0
            ;;
        -*)
            echo "verifica: opzione sconosciuta: $1" >&2
            exit 2
            ;;
        *)
            if [[ -n "$BASE" ]]; then
                echo "verifica: troppi argomenti (base già impostata a '$BASE')" >&2
                exit 2
            fi
            BASE="$1"
            shift
            ;;
    esac
done

if [[ -z "$BASE" ]]; then
    if git -C "$REPO" rev-parse --verify main >/dev/null 2>&1; then
        BASE="main"
    elif git -C "$REPO" rev-parse --verify origin/main >/dev/null 2>&1; then
        BASE="origin/main"
    else
        BASE="HEAD~1"
    fi
fi

if ! git -C "$REPO" rev-parse --verify "$BASE" >/dev/null 2>&1; then
    echo "verifica: riferimento base non trovato: $BASE" >&2
    exit 1
fi

ZICRO_REF="$(tr -d '[:space:]' < "$REPO/.github/zicro.ref")"
if [[ ! "$ZICRO_REF" =~ ^[0-9a-f]{40}$ ]]; then
    echo "verifica: .github/zicro.ref non valido: '$ZICRO_REF'" >&2
    exit 1
fi
if [[ ! -d "$ZICRO_SRC/.git" ]] && [[ ! -f "$ZICRO_SRC/.git" ]]; then
    echo "verifica: repository fratello Zicro non trovato in $ZICRO_SRC" >&2
    exit 1
fi
if ! git -C "$ZICRO_SRC" cat-file -e "${ZICRO_REF}^{commit}" 2>/dev/null; then
    echo "verifica: commit Zicro $ZICRO_REF assente in $ZICRO_SRC" >&2
    exit 1
fi

mkdir -p "$REPO/zig-out/tmp"
export TMPDIR="$REPO/zig-out/tmp"
WORK="$REPO/zig-out/tmp/verifica-work"
ZIG_CACHE="$REPO/zig-out/tmp/verifica-cache"
LOGS="$(mktemp -d "$REPO/zig-out/tmp/vlogs.XXXX")"

if (( NO_CACHE == 1 )); then
    if [[ -d "$WORK/Zuer" ]]; then
        git -C "$REPO" worktree remove --force "$WORK/Zuer" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK" "$ZIG_CACHE"
fi
mkdir -p "$WORK" "$ZIG_CACHE"

cleanup() {
    set +e
    rm -rf "$LOGS" "$WORK/test-docs" "$WORK/rs" "$WORK/win" "$WORK/mac"
}
trap cleanup EXIT

# Esporta Zicro al commit di .github/zicro.ref solo se assente o cambiato:
# conservare mtime/inode mantiene calda la cache di Zig tra una corsa e l'altra.
CUR_ZICRO=""
[[ -f "$WORK/.zicro.ref" ]] && CUR_ZICRO="$(cat "$WORK/.zicro.ref")"
if [[ "$CUR_ZICRO" != "$ZICRO_REF" || ! -d "$WORK/Zicro/src" ]]; then
    rm -rf "$WORK/Zicro"
    mkdir -p "$WORK/Zicro"
    git -C "$ZICRO_SRC" archive "$ZICRO_REF" | tar -x -C "$WORK/Zicro"
    printf '%s\n' "$ZICRO_REF" > "$WORK/.zicro.ref"
fi

HEAD_COMMIT="$(git -C "$REPO" rev-parse HEAD)"
HEAD_SHORT="$(git -C "$REPO" rev-parse --short HEAD)"
CHANGED_FILES="$(git -C "$REPO" diff --name-only "${BASE}..HEAD" 2>/dev/null || true)"

if (( PER_COMMIT == 1 )); then
    mapfile -t COMMITS < <(git -C "$REPO" rev-list --reverse "${BASE}..HEAD")
    if (( ${#COMMITS[@]} == 0 )); then
        COMMITS=("$HEAD_COMMIT")
    fi
else
    COMMITS=("$HEAD_COMMIT")
fi

# Riusa il worktree persistente se già presente (evita di riscrivere tutti i file).
if [[ ! -e "$WORK/Zuer/.git" ]]; then
    rm -rf "$WORK/Zuer"
    git -C "$REPO" worktree add --detach "$WORK/Zuer" "${COMMITS[0]}" >/dev/null 2>&1
fi

declare -a RES_STEP=()
declare -a RES_STATUS=()
declare -a RES_TIME=()
ANY_FAIL=0
STEP_IDX=0
T_START_ALL="$(date +%s)"

run_step() {
    local label="$1"
    shift
    STEP_IDX=$(( STEP_IDX + 1 ))
    local log="$LOGS/step_${STEP_IDX}.log"
    local t0 t1 dt status
    t0="$(date +%s)"
    if ( cd "$WORK/Zuer" && "$@" ) >"$log" 2>&1; then
        status="OK"
    else
        status="FAIL"
        ANY_FAIL=1
    fi
    t1="$(date +%s)"
    dt=$(( t1 - t0 ))
    RES_STEP+=("$label")
    RES_STATUS+=("$status")
    RES_TIME+=("${dt}s")
    printf '[%-4s] %-52s (%3ds)\n' "$status" "$label" "$dt"
    if [[ "$status" == "FAIL" ]]; then
        # I controlli falliti possono stare molto prima della fine del log.
        grep -a "FALLITO" "$log" | sed 's/^/  ! /' >&2 || true
        echo "  --- ultime 25 righe del log ($label) ---" >&2
        tail -n 25 "$log" | sed 's/^/  | /' >&2
    fi
    [[ "$status" == "OK" ]]
}

skip_step() {
    local label="$1"
    local reason="$2"
    RES_STEP+=("$label")
    RES_STATUS+=("SKIP")
    RES_TIME+=("-")
    printf '[SKIP] %-52s (%s)\n' "$label" "$reason"
}

run_clean_fds() {
    python3 -c 'import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:], close_fds=True))' "$@"
}

diff_touches() {
    grep -qE "$1" <<<"$CHANGED_FILES"
}

MODE_DESC="standard"
(( RAPIDA == 1 )) && MODE_DESC="rapida"
(( RILASCIO == 1 )) && MODE_DESC="rilascio"
echo "verifica: ramo=$(git -C "$REPO" rev-parse --abbrev-ref HEAD) modo=$MODE_DESC base=$BASE zicro=${ZICRO_REF:0:7}"

# ── 1. fmt, build, test (sulla cima, o per ogni commit con --per-commit) ─────
for commit in "${COMMITS[@]}"; do
    short="$(git -C "$REPO" rev-parse --short "$commit")"
    subj="$(git -C "$REPO" show -s --format=%s "$commit" | cut -c1-28)"
    git -C "$WORK/Zuer" checkout --detach --quiet --force "$commit"
    c_zicro="$(tr -d '[:space:]' < "$WORK/Zuer/.github/zicro.ref")"
    if [[ "$c_zicro" != "$ZICRO_REF" ]]; then
        rm -rf "$WORK/Zicro" && mkdir -p "$WORK/Zicro"
        git -C "$ZICRO_SRC" archive "$c_zicro" | tar -x -C "$WORK/Zicro"
        printf '%s\n' "$c_zicro" > "$WORK/.zicro.ref"
        ZICRO_REF="$c_zicro"
    fi

    run_step "${short} fmt (${subj})" zig fmt --check src build.zig || true
    run_step "${short} build" zig build --cache-dir "$ZIG_CACHE" || true
    run_step "${short} test" zig build test --cache-dir "$ZIG_CACHE" || true
done

# ── 2. Controlli sulla cima del ramo ─────────────────────────────────────────
if (( RAPIDA == 0 )); then
    git -C "$WORK/Zuer" checkout --detach --quiet --force "$HEAD_COMMIT"

    run_step "${HEAD_SHORT} build feature-probe" zig build feature-probe --cache-dir "$ZIG_CACHE" || true
    # Il `zig build` normale non li compila.
    run_step "${HEAD_SHORT} build benchmark" zig build bench --cache-dir "$ZIG_CACHE" || true

    if (( RILASCIO == 1 )); then
        run_step "${HEAD_SHORT} build ReleaseSafe" \
            zig build -Doptimize=ReleaseSafe --cache-dir "$ZIG_CACHE" --prefix "$WORK/rs" || true
    fi

    if (( CROSS == 1 )); then
        CROSS_OPT="Debug"
        (( RILASCIO == 1 )) && CROSS_OPT="ReleaseFast"
        run_step "${HEAD_SHORT} cross x86_64-windows (${CROSS_OPT})" \
            zig build -Dtarget=x86_64-windows -Doptimize="$CROSS_OPT" --cache-dir "$ZIG_CACHE" --prefix "$WORK/win" || true
        run_step "${HEAD_SHORT} cross aarch64-macos.13.0 (${CROSS_OPT})" \
            zig build -Dtarget=aarch64-macos.13.0 -Doptimize="$CROSS_OPT" --cache-dir "$ZIG_CACHE" --prefix "$WORK/mac" || true
        # NDK: $ANDROID_NDK_HOME, o l'ultimo installato nell'SDK.
        NDK="${ANDROID_NDK_HOME:-$(ls -d "$HOME"/Android/Sdk/ndk/* 2>/dev/null | sort -V | tail -1 || true)}"
        if [[ -n "$NDK" && -d "$NDK" ]]; then
            run_step "${HEAD_SHORT} libreria Android (arm64-v8a)" \
                zig build android -Dndk="$NDK" -Dandroid-abi=arm64-v8a --cache-dir "$ZIG_CACHE" --prefix "$WORK/android" || true
        else
            skip_step "${HEAD_SHORT} libreria Android" "NDK non trovato: esporta ANDROID_NDK_HOME"
        fi
    else
        skip_step "${HEAD_SHORT} cross Windows/macOS" "usa --cross o --rilascio; gira già in CI"
    fi

    # Script di controllo rapidi (~30 s in totale)
    PROBE="$WORK/Zuer/zig-out/bin/feature-probe"
    mkdir -p "$WORK/test-docs"
    python3 "$WORK/Zuer/scripts/make-test-docs.py" "$WORK/test-docs" >/dev/null
    run_step "${HEAD_SHORT} edge-check" env -u WAYLAND_DISPLAY -u DISPLAY scripts/edge-check.sh || true
    run_step "${HEAD_SHORT} image-check" scripts/image-check.sh "$PROBE" || true
    run_step "${HEAD_SHORT} office-check" scripts/office-check.sh "$PROBE" || true
    run_step "${HEAD_SHORT} pdf-check" scripts/pdf-check.sh "$PROBE" "$WORK/test-docs" || true

    # Script pesanti: nel giro standard solo se il diff tocca davvero quell'area.
    if (( RILASCIO == 1 )) || diff_touches '^(src/(decoder|decoder_abi|extract_cache|bsdtar_extract|fragment|capped_allocator|detect)\.zig|src/decoders/|scripts/hostile-)'; then
        run_step "${HEAD_SHORT} hostile-check" scripts/hostile-check.sh || true
    else
        skip_step "${HEAD_SHORT} hostile-check" "nessun decoder/archivio toccato"
    fi

    if (( RILASCIO == 1 )) || diff_touches '^(src/(video|video_ui|video_decoder|engine_mpv|engine_ffmpeg|audio_player|pitch_shift|yt_.*|ytdlp)\.zig|src/decoders/(media|player|mpv_video)\.zig|scripts/video-)'; then
        run_step "${HEAD_SHORT} video-check" run_clean_fds scripts/video-check.sh || true
    else
        skip_step "${HEAD_SHORT} video-check" "nessun codice media/video toccato"
    fi

    # Prove finestra in sway headless: Debug (con SafeAllocator) sempre; ReleaseSafe con --rilascio.
    if [[ -x "$WORK/Zuer/scripts/gui-check.sh" ]]; then
        run_step "${HEAD_SHORT} gui-check (Debug)" scripts/gui-check.sh "$WORK/Zuer/zig-out/bin/zuer-gui" || true
        if (( RILASCIO == 1 )) && [[ -x "$WORK/rs/bin/zuer-gui" ]]; then
            run_step "${HEAD_SHORT} gui-check (ReleaseSafe)" scripts/gui-check.sh "$WORK/rs/bin/zuer-gui" || true
        fi
    fi
fi

# ── 3. Tabella riepilogativa finale ──────────────────────────────────────────
T_TOT=$(( $(date +%s) - T_START_ALL ))
echo ""
echo "=== RIEPILOGO VERIFICA (${T_TOT}s) ==="
printf '%-54s  %-6s  %s\n' "Passo" "Esito" "Tempo"
printf '%-54s  %-6s  %s\n' "------------------------------------------------------" "------" "-----"
for i in "${!RES_STEP[@]}"; do
    printf '%-54s  %-6s  %s\n' "${RES_STEP[$i]}" "${RES_STATUS[$i]}" "${RES_TIME[$i]}"
done
echo ""
if (( ANY_FAIL == 0 )); then
    echo "verifica: TUTTO OK (${T_TOT}s)"
    exit 0
else
    echo "verifica: FALLITA (${T_TOT}s)" >&2
    exit 1
fi
