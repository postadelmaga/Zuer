#!/usr/bin/env bash
# Verifica sistematica di un ramo Zuer in una copia separata sotto zig-out/tmp,
# compilando contro Zicro al commit fissato in .github/zicro.ref (mai contro
# il ../Zicro locale sporco o più avanti).
#
# Uso:
#   scripts/verifica.sh [--rapida] [--senza-cache] [base]
#
# Opzioni:
#   --rapida       solo i controlli per commit (fmt, build, test) da `base` a HEAD.
#   --senza-cache  ignora/svuota la cache Zig persistente (zig-out/tmp/verifica-cache).
#   base           rif. git di partenza (default: origin/main).
#
# Modalità completa (senza --rapida): oltre ai controlli per commit, esegue in
# cima al ramo ReleaseSafe, cross-compilazione Windows e macOS, tutti gli script
# di prova senza desktop e scripts/gui-check.sh (Debug e ReleaseSafe).
# Le compilazioni girano strettamente in sequenza (una alla volta, 8 GB RAM).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ZICRO_SRC="$(cd "$REPO/.." && pwd)/Zicro"

RAPIDA=0
NO_CACHE=0
BASE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --rapida) RAPIDA=1; shift ;;
        --senza-cache) NO_CACHE=1; shift ;;
        -h|--help)
            sed -n '2,15p' "$0"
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
    if git -C "$REPO" rev-parse --verify origin/main >/dev/null 2>&1; then
        BASE="origin/main"
    else
        BASE="main"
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
# Percorso fisso del worktree + cache persistente sotto zig-out/tmp/verifica-cache:
# i percorsi assoluti di Zuer e Zicro restano stabili fra un'esecuzione e l'altra
# massimizzando il riuso della cache Zig (anche su ReleaseSafe e cross-build).
# Il worktree temporaneo viene sempre rimosso a fine esecuzione.
WORK="$REPO/zig-out/tmp/verifica-work"
if [[ -d "$WORK/Zuer" ]]; then
    git -C "$REPO" worktree remove --force "$WORK/Zuer" >/dev/null 2>&1 || true
fi
rm -rf "$WORK"
ZIG_CACHE="$REPO/zig-out/tmp/verifica-cache"
if (( NO_CACHE == 1 )); then
    rm -rf "$ZIG_CACHE"
fi
mkdir -p "$WORK/Zicro" "$ZIG_CACHE" "$WORK/logs"

cleanup() {
    set +e
    if [[ -d "$WORK/Zuer" ]]; then
        git -C "$REPO" worktree remove --force "$WORK/Zuer" >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# Esporta Zicro al commit di .github/zicro.ref in sola lettura (zero modifiche a ../Zicro).
git -C "$ZICRO_SRC" archive "$ZICRO_REF" | tar -x -C "$WORK/Zicro"

# Raccogli l'elenco dei commit da base..HEAD (se vuoto, verifica comunque HEAD).
mapfile -t COMMITS < <(git -C "$REPO" rev-list --reverse "${BASE}..HEAD")
if (( ${#COMMITS[@]} == 0 )); then
    COMMITS=("$(git -C "$REPO" rev-parse HEAD)")
fi
HEAD_COMMIT="${COMMITS[${#COMMITS[@]}-1]}"

# Crea il worktree isolato sul primo commit.
git -C "$REPO" worktree add --detach "$WORK/Zuer" "${COMMITS[0]}" >/dev/null 2>&1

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
    local log="$WORK/logs/step_${STEP_IDX}.log"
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
        echo "  --- ultime 25 righe del log ($label) ---" >&2
        tail -n 25 "$log" | sed 's/^/  | /' >&2
    fi
    [[ "$status" == "OK" ]]
}

# Esegue un comando chiudendo tutti gli fd ereditati > 2 (evita falsi errori su video-check).
run_clean_fds() {
    python3 -c 'import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:], close_fds=True))' "$@"
}

echo "verifica: ramo=$(git -C "$REPO" rev-parse --abbrev-ref HEAD) base=$BASE (${#COMMITS[@]} commit) zicro=${ZICRO_REF:0:7}"

# ── 1. Controlli per commit ──────────────────────────────────────────────────
for commit in "${COMMITS[@]}"; do
    short="$(git -C "$REPO" rev-parse --short "$commit")"
    subj="$(git -C "$REPO" show -s --format=%s "$commit" | cut -c1-28)"
    git -C "$WORK/Zuer" checkout --detach --quiet "$commit"
    # Aggiorna Zicro se un commit storico avesse cambiato .github/zicro.ref
    c_zicro="$(tr -d '[:space:]' < "$WORK/Zuer/.github/zicro.ref")"
    if [[ "$c_zicro" != "$ZICRO_REF" ]]; then
        rm -rf "$WORK/Zicro" && mkdir -p "$WORK/Zicro"
        git -C "$ZICRO_SRC" archive "$c_zicro" | tar -x -C "$WORK/Zicro"
        ZICRO_REF="$c_zicro"
    fi

    run_step "${short} fmt (${subj})" zig fmt --check src build.zig || true
    run_step "${short} build" zig build --cache-dir "$ZIG_CACHE" || true
    run_step "${short} test" zig build test --cache-dir "$ZIG_CACHE" || true
done

# ── 2. Controlli completi sulla cima del ramo ────────────────────────────────
if (( RAPIDA == 0 )); then
    git -C "$WORK/Zuer" checkout --detach --quiet "$HEAD_COMMIT"
    HEAD_SHORT="$(git -C "$REPO" rev-parse --short "$HEAD_COMMIT")"

    # Debug feature-probe per image-check.sh (riusa la cache appena popolata)
    run_step "${HEAD_SHORT} build feature-probe" zig build feature-probe --cache-dir "$ZIG_CACHE" || true

    # Build ReleaseSafe completa (exe + plugin per gui-check.sh su ReleaseSafe)
    run_step "${HEAD_SHORT} build ReleaseSafe" \
        zig build -Doptimize=ReleaseSafe --cache-dir "$ZIG_CACHE" --prefix "$WORK/rs" || true

    # Cross-compilazioni Windows e macOS (una alla volta)
    run_step "${HEAD_SHORT} cross x86_64-windows" \
        zig build -Dtarget=x86_64-windows -Doptimize=ReleaseFast --cache-dir "$ZIG_CACHE" --prefix "$WORK/win" || true
    run_step "${HEAD_SHORT} cross aarch64-macos.13.0" \
        zig build -Dtarget=aarch64-macos.13.0 -Doptimize=ReleaseFast --cache-dir "$ZIG_CACHE" --prefix "$WORK/mac" || true

    # Script di controllo senza desktop (su Debug costruito in zig-out/)
    PROBE="$WORK/Zuer/zig-out/bin/feature-probe"
    mkdir -p "$WORK/test-docs"
    python3 "$WORK/Zuer/scripts/make-test-docs.py" "$WORK/test-docs" >/dev/null
    run_step "${HEAD_SHORT} edge-check" env -u WAYLAND_DISPLAY -u DISPLAY scripts/edge-check.sh || true
    run_step "${HEAD_SHORT} image-check" scripts/image-check.sh "$PROBE" || true
    run_step "${HEAD_SHORT} office-check" scripts/office-check.sh "$PROBE" || true
    run_step "${HEAD_SHORT} pdf-check" scripts/pdf-check.sh "$PROBE" "$WORK/test-docs" || true
    run_step "${HEAD_SHORT} hostile-check" scripts/hostile-check.sh || true
    run_step "${HEAD_SHORT} video-check" run_clean_fds scripts/video-check.sh || true

    # Prove finestra in sway headless su Debug e ReleaseSafe
    if [[ -x "$WORK/Zuer/scripts/gui-check.sh" ]]; then
        run_step "${HEAD_SHORT} gui-check (Debug)" scripts/gui-check.sh "$WORK/Zuer/zig-out/bin/zuer-gui" || true
        if [[ -x "$WORK/rs/bin/zuer-gui" ]]; then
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
