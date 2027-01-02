#!/usr/bin/env bash
# Misure delle prestazioni della GUI di Zuer in sway headless (WLR_RENDERER=pixman).
#
# Uso:
#   scripts/gui-bench.sh [bin] [risoluzione] [scenario]
#
# Argomenti:
#   bin          percorso di zuer-gui (vuoto = zig-out/bin/zuer-gui; usare ReleaseSafe!)
#   risoluzione  WxH dell'output headless (default: 1000x700; es. 1920x1080, 3840x2160)
#   scenario     latenza | testo | immagine | markdown | tabella | riposo | tutti (default: tutti)
#
# Requisiti: sway, wayland-scanner, cc, pkg-config (wayland-client, xkbcommon), python3.
# Isolato: HOME finta, niente D-Bus/PipeWire reali, xdg-open finto, lavoro in zig-out/tmp.
set -euo pipefail
# Lingua fissa: le prove confrontano testi.
export ZUER_LANG=it
export ZUER_NO_UPDATE_CHECK=1

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-}"
RES="${2:-1000x700}"
SCENARIO="${3:-tutti}"

if [[ -z "$BIN" ]]; then
    BIN="$REPO/zig-out/bin/zuer-gui"
fi
if [[ ! -x "$BIN" ]]; then
    echo "gui-bench: binario non trovato o non eseguibile: $BIN" >&2
    exit 1
fi
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"

if [[ ! "$RES" =~ ^[0-9]+x[0-9]+$ ]]; then
    echo "gui-bench: risoluzione non valida: $RES (atteso WxH, es. 1920x1080)" >&2
    exit 1
fi

case "$SCENARIO" in
    latenza|testo|immagine|markdown|tabella|riposo|tutti) ;;
    *)
        echo "gui-bench: scenario sconosciuto: $SCENARIO (latenza|testo|immagine|markdown|tabella|riposo|tutti)" >&2
        exit 1
        ;;
esac

for tool in sway wayland-scanner cc pkg-config python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "gui-bench: strumento mancante: $tool" >&2
        exit 1
    fi
done

mkdir -p "$REPO/zig-out/tmp"
export TMPDIR="${TMPDIR:-$REPO/zig-out/tmp}"
mkdir -p "$TMPDIR"
WORK="$(mktemp -d "$TMPDIR/gb.XXXX")"

SWAY_PID=""
KBM_PID=""

cleanup() {
    set +e
    for pid in "$KBM_PID" "$SWAY_PID"; do
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$WORK"
}
trap cleanup EXIT

# ── 1. Compila la tastiera virtuale Wayland ───────────────────────────────────
mkdir -p "$WORK/bin" "$WORK/fakebin" "$WORK/r" "$WORK/home" "$WORK/cache" "$WORK/fixtures" "$WORK/logs"
chmod 700 "$WORK/r"

HARNESS="$REPO/scripts/gui-harness"
wayland-scanner client-header "$HARNESS/vk.xml" "$WORK/bin/vk.h"
wayland-scanner private-code "$HARNESS/vk.xml" "$WORK/bin/vk.c"
WL_CFLAGS="$(pkg-config --cflags wayland-client xkbcommon)"
WL_LIBS="$(pkg-config --libs wayland-client xkbcommon)"
cc -O2 -I"$WORK/bin" $WL_CFLAGS "$HARNESS/kbm.c" "$WORK/bin/vk.c" -o "$WORK/bin/kbm" $WL_LIBS

# Fake xdg-open e wl-copy isolati
cat > "$WORK/fakebin/xdg-open" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$WORK/fakebin/wl-copy" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
exit 0
EOF
chmod +x "$WORK/fakebin/xdg-open" "$WORK/fakebin/wl-copy"

# ── 2. Genera le fixture deterministiche richieste dallo scenario ─────────────
python3 - "$WORK/fixtures" "$SCENARIO" <<'PY'
import os, struct, sys, zlib

root, scen = sys.argv[1], sys.argv[2]
need_txt = scen in ("tutti", "latenza", "testo", "riposo")
need_img = scen in ("tutti", "immagine")
need_md  = scen in ("tutti", "markdown")
need_csv = scen in ("tutti", "tabella")

if need_txt:
    with open(os.path.join(root, "long6000.txt"), "w", encoding="utf-8") as f:
        for i in range(1, 6001):
            f.write(
                f"Riga {i:04d}: misura prestazioni compositore CPU di Zuer, "
                f"scorrimento continuo con caratteri accentati àèéìòù e cifre {i * 17:06d}.\n"
            )

if need_img:
    # PNG 4000x3000 RGB opaco con pattern realistico (64 righe distinte ripetute: ~0,25 s)
    w, h = 4000, 3000
    tile_h = 64
    rows = []
    for y in range(tile_h):
        row = bytearray(1 + w * 3)
        row[0] = 0
        pos = 1
        yv = (y * 4) & 255
        for x in range(w):
            row[pos]     = (x + yv) & 255
            row[pos + 1] = ((x >> 2) ^ (y * 3)) & 255
            row[pos + 2] = ((x * 3 + y * 5) >> 1) & 255
            pos += 3
        rows.append(bytes(row))
    co = zlib.compressobj(1)
    idat = bytearray()
    for y in range(h):
        idat.extend(co.compress(rows[y % tile_h]))
    idat.extend(co.flush())
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    with open(os.path.join(root, "img4000x3000.png"), "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", bytes(idat)) + chunk(b"IEND", b""))

if need_md:
    with open(os.path.join(root, "doc.md"), "w", encoding="utf-8") as f:
        f.write("# Documento di misura Markdown\n\n")
        for s in range(1, 220):
            f.write(f"## Sezione {s}: analisi del layout e scorrimento\n\n")
            f.write(
                f"Paragrafo **{s}** con testo in *corsivo*, codice `paintMdViewport({s})` "
                f"e un [collegamento](https://example.org/sezione/{s}) per popolare il viewport "
                f"con stili diversi, caratteri accentati àèéìòù e righe a capo.\n\n"
            )
            f.write(f"- Voce elenco A della sezione {s} con dettagli sul compositore\n")
            f.write(f"- Voce elenco B della sezione {s} con `scheduler.parallelFor`\n\n")
            if s % 3 == 0:
                f.write("```zig\n")
                f.write(f"pub fn esempio{s}(x: u32) u32 {{ return x * 3 + {s}; }}\n")
                f.write("```\n\n")

if need_csv:
    with open(os.path.join(root, "table.csv"), "w", encoding="utf-8") as f:
        f.write("id,codice,descrizione,categoria,regione,quantita,prezzo,totale,sconto,iva,stato,note\n")
        cats = ("Ottica", "Audio", "Video", "Testo", "Rete", "Archivio")
        regs = ("Nord", "Centro", "Sud", "Isole")
        stati = ("attivo", "verifica", "chiuso")
        for i in range(1, 4001):
            q = (i % 47) + 1
            p = 12.5 + (i % 193) * 0.35
            tot = q * p
            f.write(
                f"{i},ART-{i:05d},Elemento di prova numero {i} con etichetta lunga,"
                f"{cats[i % len(cats)]},{regs[i % len(regs)]},{q},{p:.2f},{tot:.2f},"
                f"{(i % 15):.1f},22.0,{stati[i % len(stati)]},nota-{i % 97}\n"
            )
PY

# ── 3. Avvia sway headless isolato alla risoluzione richiesta ─────────────────
cat > "$WORK/sway.conf" <<EOF
output HEADLESS-1 resolution $RES
default_border none
default_floating_border none
gaps inner 0
gaps outer 0
for_window [app_id="it.zuer.gui"] fullscreen enable
EOF

export XDG_RUNTIME_DIR="$WORK/r"
export WLR_BACKENDS=headless
export WLR_RENDERER=pixman
export WLR_LIBINPUT_NO_DEVICES=1
export XDG_CONFIG_HOME="$WORK/home/.config"
export XDG_DATA_HOME="$WORK/home/.local/share"
export XDG_CACHE_HOME="$WORK/cache"
export HOME="$WORK/home"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent"
export PIPEWIRE_RUNTIME_DIR=/nonexistent
export PULSE_SERVER=/nonexistent
export ZUER_MPV_OPTS=ao=null
export ZUER_NO_CRASH_REPORT=1
export PATH="$WORK/fakebin:$PATH"
unset WAYLAND_DISPLAY DISPLAY SWAYSOCK

sway -c "$WORK/sway.conf" >"$WORK/logs/sway.log" 2>&1 &
SWAY_PID=$!
WAYLAND_SOCK=""
for _ in $(seq 1 100); do
    if ! kill -0 "$SWAY_PID" 2>/dev/null; then
        echo "gui-bench: sway headless è terminato subito" >&2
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
    echo "gui-bench: sway headless non partito" >&2
    cat "$WORK/logs/sway.log" >&2
    exit 1
fi
export WAYLAND_DISPLAY="$WAYLAND_SOCK"

# ── 4. Esegui gli scenari in Python (precisione <1 ms su pipe e /proc) ────────
printf 'gui-bench: bin=%s res=%s scenario=%s | %s\n' "$BIN" "$RES" "$SCENARIO" "$(uptime | sed 's/^ *//')"

python3 - "$BIN" "$WORK" "$RES" "$SCENARIO" <<'PY'
import os, re, select, signal, statistics, subprocess, sys, time

BIN, WORK, RES, SCENARIO = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])

RE_TRACE = re.compile(r"^\[trace\]\s+(.*)$")
RE_KV = re.compile(r"([a-zA-Z0-9_]+)=([^\s]+)")
RE_PANIC = re.compile(r"panic:|Segmentation fault|reached unreachable|memory leak|error\(gpa\)", re.I)

def parse_kv(s):
    return dict(RE_KV.findall(s))

def read_rss_mb(pid):
    try:
        with open(f"/proc/{pid}/status", "r") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) / 1024.0
    except OSError:
        pass
    return 0.0

def read_proc_threads(pid):
    """Ritorna {tid: (cpu_s, vol_switches, nonvol_switches)} da /proc/<pid>/task."""
    out = {}
    task_dir = f"/proc/{pid}/task"
    try:
        tids = os.listdir(task_dir)
    except OSError:
        return out
    for t in tids:
        try:
            tid = int(t)
        except ValueError:
            continue
        cpu_s = 0.0
        vol = 0
        nonvol = 0
        try:
            with open(f"{task_dir}/{t}/stat", "r") as f:
                raw = f.read()
            rp = raw.rfind(")")
            fields = raw[rp + 2:].split()
            utime = int(fields[11])
            stime = int(fields[12])
            cpu_s = (utime + stime) / CLK_TCK
        except OSError:
            continue
        try:
            with open(f"{task_dir}/{t}/status", "r") as f:
                for line in f:
                    if line.startswith("voluntary_ctxt_switches:"):
                        vol = int(line.split()[1])
                    elif line.startswith("nonvoluntary_ctxt_switches:"):
                        nonvol = int(line.split()[1])
        except OSError:
            continue
        out[tid] = (cpu_s, vol, nonvol)
    return out

def detect_render_tid(pid, sample_s=0.35):
    """Identifica il TID del renderWorker osservando i risvegli a 20 Hz a riposo."""
    s0 = read_proc_threads(pid)
    time.sleep(sample_s)
    s1 = read_proc_threads(pid)
    best_tid = None
    best_dw = -1
    for tid, (_, v1, _) in s1.items():
        if tid == pid:
            continue
        v0 = s0.get(tid, (0.0, 0, 0))[1]
        dw = v1 - v0
        if dw > best_dw:
            best_dw = dw
            best_tid = tid
    if best_tid is None:
        others = sorted(t for t in s1 if t != pid)
        best_tid = others[0] if others else pid
    return best_tid

class Harness:
    def __init__(self):
        self.kbm = subprocess.Popen(
            [f"{WORK}/bin/kbm"],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=open(f"{WORK}/logs/kbm.log", "wb"),
            bufsize=0,
        )
        time.sleep(0.12)

    def send(self, cmd):
        self.kbm.stdin.write((cmd + "\n").encode())
        self.kbm.stdin.flush()

    def close(self):
        if self.kbm.poll() is None:
            try:
                self.kbm.stdin.close()
            except OSError:
                pass
            self.kbm.terminate()
            try:
                self.kbm.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.kbm.kill()
                self.kbm.wait()

def launch_zuer(fixture, extra_env):
    env = os.environ.copy()
    env.update(extra_env)
    p = subprocess.Popen(
        [BIN, fixture],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        env=env,
        bufsize=0,
    )
    os.set_blocking(p.stderr.fileno(), False)
    return p

class LineReader:
    def __init__(self, stream):
        self.fd = stream.fileno()
        self.buf = b""
        self.lines = []
        self.panic_lines = []

    def poll_lines(self, timeout=0.0):
        out = []
        r, _, _ = select.select([self.fd], [], [], timeout)
        if r:
            while True:
                try:
                    chunk = os.read(self.fd, 16384)
                except BlockingIOError:
                    break
                if not chunk:
                    break
                self.buf += chunk
            while b"\n" in self.buf:
                raw, self.buf = self.buf.split(b"\n", 1)
                line = raw.decode("utf-8", errors="replace")
                if RE_PANIC.search(line):
                    self.panic_lines.append(line)
                out.append(line)
        return out

def close_zuer(proc, h, lr):
    if proc.poll() is None:
        for _ in range(3):
            h.send("k 1") # Esc
            t_end = time.monotonic() + 1.5
            while time.monotonic() < t_end:
                lr.poll_lines(0.02)
                if proc.poll() is not None:
                    break
            if proc.poll() is not None:
                break
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    lr.poll_lines(0.02)
    rc = proc.returncode
    if rc != 0:
        raise RuntimeError(f"zuer-gui uscito con codice {rc}")
    if lr.panic_lines:
        raise RuntimeError(f"rilevato panic nel log: {lr.panic_lines[0]}")

def run_latenza(h):
    fixture = f"{WORK}/fixtures/long6000.txt"
    proc = launch_zuer(fixture, {"ZUER_TEST_STATE": "1"})
    lr = LineReader(proc.stderr)
    try:
        # Attendi load=0
        loaded = False
        last_scroll = None
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                raise RuntimeError("zuer-gui terminato durante il caricamento")
            for line in lr.poll_lines(0.02):
                if line.startswith("[state] "):
                    kv = parse_kv(line[8:])
                    last_scroll = kv.get("scroll")
                    if kv.get("load") == "0":
                        loaded = True
            if loaded:
                break
        if not loaded:
            raise RuntimeError("timeout attesa load=0 in latenza")

        samples = []
        trials = 24
        for i in range(trials):
            # Pausa 4 s drenando eventuali righe di dissolvenza / assestamento
            pause_end = time.monotonic() + 4.0
            while True:
                rem = pause_end - time.monotonic()
                if rem <= 0:
                    break
                for line in lr.poll_lines(min(0.05, rem)):
                    if line.startswith("[state] "):
                        last_scroll = parse_kv(line[8:]).get("scroll")
            # Invia PagGiù (109) / PagSu (104) alternati
            key = 109 if (i % 2 == 0) else 104
            t0 = time.monotonic()
            h.send(f"k {key}")
            got_ms = None
            wait_end = t0 + 3.0
            while time.monotonic() < wait_end:
                if proc.poll() is not None:
                    raise RuntimeError("zuer-gui terminato durante latenza")
                for line in lr.poll_lines(0.005):
                    if line.startswith("[state] "):
                        sc = parse_kv(line[8:]).get("scroll")
                        if sc != last_scroll:
                            got_ms = (time.monotonic() - t0) * 1000.0
                            last_scroll = sc
                            break
                if got_ms is not None:
                    break
            if got_ms is None:
                raise RuntimeError(f"nessun aggiornamento [state] alla prova {i + 1}")
            samples.append(got_ms)

        samples.sort()
        n = len(samples)
        med = statistics.median(samples)
        p90 = samples[min(n - 1, int(0.9 * (n - 1) + 0.5))]
        print(
            f"  [latenza]  prove={n}  min={samples[0]:.1f} ms  mediana={med:.1f} ms  "
            f"p90={p90:.1f} ms  max={samples[-1]:.1f} ms"
        )
    finally:
        close_zuer(proc, h, lr)

def run_throughput(h, name, fixture, mode):
    proc = launch_zuer(fixture, {"ZUER_TRACE": "1"})
    lr = LineReader(proc.stderr)
    try:
        # Attendi caricamento completato: static != 0x0 e win == RES
        loaded = False
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"zuer-gui terminato durante il caricamento di {name}")
            for line in lr.poll_lines(0.05):
                m = RE_TRACE.match(line)
                if m:
                    kv = parse_kv(m.group(1))
                    if kv.get("static", "0x0") != "0x0":
                        loaded = True
            if loaded:
                break
        if not loaded:
            raise RuntimeError(f"timeout caricamento in {name}")

        # Rileva il TID del render worker prima di avviare l'input continuo
        time.sleep(0.25)
        render_tid = detect_render_tid(proc.pid, 0.35)
        lr.poll_lines(0.0)

        if mode == "image":
            # Porta zoom > 1.0 (4x '=') così lo zoom resta sempre dentro la finestra
            # e non richiede ridimensionamenti del contenitore sway.
            for _ in range(4):
                h.send("k 13")
                time.sleep(0.05)

        # Input continuo: 30 tasti/s (periodo 1/30 s)
        # Warm-up 0.8 s, poi finestra di misura ~8.0 s agganciata ai confini [trace]
        key_period = 1.0 / 30.0
        t_start_keys = time.monotonic()
        next_key_t = t_start_keys
        key_idx = 0

        measuring = False
        t0 = 0.0
        proc0 = None
        total_renders = 0
        total_shown = 0
        has_shown = False
        w_lock = 0.0
        w_paint = 0.0
        w_present = 0.0
        w_bg = 0.0
        w_glyph = 0.0
        w_gpu = 0.0
        total_gpu = 0
        has_timings = False
        has_doc_sub = False
        t1 = 0.0
        proc1 = None

        max_end = t_start_keys + 14.0
        while time.monotonic() < max_end:
            if proc.poll() is not None:
                raise RuntimeError(f"zuer-gui terminato durante {name}")
            now = time.monotonic()
            if now >= next_key_t:
                if mode == "image":
                    code = 13 if ((key_idx // 6) % 2 == 0) else 12 # '=' / '-'
                else:
                    code = 109 if ((key_idx // 12) % 2 == 0) else 104 # PgDn / PgUp
                h.send(f"k {code}")
                key_idx += 1
                next_key_t += key_period
                if next_key_t < now - 0.1:
                    next_key_t = now + key_period

            wait_s = max(0.002, min(0.015, next_key_t - time.monotonic()))
            for line in lr.poll_lines(wait_s):
                m = RE_TRACE.match(line)
                if not m:
                    continue
                kv = parse_kv(m.group(1))
                now_tr = time.monotonic()
                if not measuring:
                    if now_tr - t_start_keys >= 0.8:
                        measuring = True
                        t0 = now_tr
                        proc0 = read_proc_threads(proc.pid)
                    continue
                r = int(kv.get("renders", "0"))
                total_renders += r
                if "shown" in kv:
                    has_shown = True
                    total_shown += int(kv["shown"])
                if "lock_ms" in kv and "paint_ms" in kv and "present_ms" in kv:
                    has_timings = True
                    w_lock += r * float(kv["lock_ms"])
                    w_paint += r * float(kv["paint_ms"])
                    w_present += r * float(kv["present_ms"])
                if "bg_ms" in kv and "glyph_ms" in kv:
                    has_doc_sub = True
                    w_bg += r * float(kv["bg_ms"])
                    w_glyph += r * float(kv["glyph_ms"])
                if "gpu_ms" in kv and "img_gpu" in kv:
                    gn = int(kv["img_gpu"])
                    total_gpu += gn
                    w_gpu += gn * float(kv["gpu_ms"])
                if now_tr - t0 >= 8.0:
                    t1 = now_tr
                    proc1 = read_proc_threads(proc.pid)
                    rss_mb = read_rss_mb(proc.pid)
                    break
            if proc1 is not None:
                break

        if proc1 is None or total_renders == 0:
            raise RuntimeError(f"misura incompleta per {name} (renders={total_renders})")

        elapsed = t1 - t0
        fps = total_renders / elapsed
        shown_fps = (total_shown / elapsed) if has_shown else 0.0
        win_cpu_s = proc1.get(proc.pid, (0.0, 0, 0))[0] - proc0.get(proc.pid, (0.0, 0, 0))[0]
        win_cpu = win_cpu_s / elapsed * 100.0
        win_denom = total_shown if (has_shown and total_shown > 0) else total_renders
        win_ms_per_f = (win_cpu_s * 1000.0) / win_denom
        rw_cpu_s = proc1.get(render_tid, (0.0, 0, 0))[0] - proc0.get(render_tid, (0.0, 0, 0))[0]
        rw_ms_per_f = (rw_cpu_s * 1000.0) / total_renders
        pool_cpu_s = 0.0
        for tid, (c1, _, _) in proc1.items():
            if tid == proc.pid or tid == render_tid:
                continue
            c0 = proc0.get(tid, (0.0, 0, 0))[0]
            pool_cpu_s += max(0.0, c1 - c0)
        pool_cpu = pool_cpu_s / elapsed * 100.0

        extra = ""
        if has_timings:
            extra = (
                f"  lock_ms={w_lock / total_renders:.2f}"
                f"  paint_ms={w_paint / total_renders:.2f}"
                f"  present_ms={w_present / total_renders:.2f}"
            )
            if has_doc_sub:
                extra += (
                    f"  bg_ms={w_bg / total_renders:.2f}"
                    f"  glyph_ms={w_glyph / total_renders:.2f}"
                )
            if total_gpu > 0:
                extra += f"  gpu_ms={w_gpu / total_gpu:.2f}"
        shown_part = f"  shown={shown_fps:5.1f}" if has_shown else ""
        print(
            f"  [{name:<8}]  fps={fps:5.1f}{shown_part}  worker_ms/f={rw_ms_per_f:5.2f}  "
            f"win_ms/f={win_ms_per_f:5.2f}  win_cpu={win_cpu:5.1f}%  pool_cpu={pool_cpu:5.1f}%  "
            f"rss={rss_mb:5.1f}MB{extra}"
        )
    finally:
        close_zuer(proc, h, lr)

def run_riposo(h):
    fixture = f"{WORK}/fixtures/long6000.txt"
    # Senza ZUER_TRACE né ZUER_TEST_STATE: misura il vero riposo.
    proc = launch_zuer(fixture, {})
    lr = LineReader(proc.stderr)
    try:
        # Attendi apertura, dissolvenza completa etichetta (>2,8 s) e ritiro worker (2 s)
        for _ in range(40):
            if proc.poll() is not None:
                raise RuntimeError("zuer-gui terminato prima del riposo")
            lr.poll_lines(0.1)

        t0 = time.monotonic()
        s0 = read_proc_threads(proc.pid)
        for _ in range(100):
            if proc.poll() is not None:
                raise RuntimeError("zuer-gui terminato durante il riposo")
            lr.poll_lines(0.1)
        t1 = time.monotonic()
        s1 = read_proc_threads(proc.pid)
        elapsed = t1 - t0

        # Identifica il render worker come il thread non-main con più risvegli
        rw_tid = None
        best_dw = -1
        for tid, (_, v1, _) in s1.items():
            if tid == proc.pid:
                continue
            dw = v1 - s0.get(tid, (0.0, 0, 0))[1]
            if dw > best_dw:
                best_dw = dw
                rw_tid = tid

        win_c = (s1.get(proc.pid, (0.0, 0, 0))[0] - s0.get(proc.pid, (0.0, 0, 0))[0]) / elapsed * 100.0
        win_w = (s1.get(proc.pid, (0.0, 0, 0))[1] - s0.get(proc.pid, (0.0, 0, 0))[1]) / elapsed
        rw_c = 0.0
        rw_w = 0.0
        if rw_tid is not None:
            rw_c = (s1[rw_tid][0] - s0.get(rw_tid, (0.0, 0, 0))[0]) / elapsed * 100.0
            rw_w = (s1[rw_tid][1] - s0.get(rw_tid, (0.0, 0, 0))[1]) / elapsed
        oth_c = 0.0
        oth_w = 0.0
        for tid, (c1, v1, _) in s1.items():
            if tid == proc.pid or tid == rw_tid:
                continue
            c0, v0, _ = s0.get(tid, (0.0, 0, 0))
            oth_c += max(0.0, c1 - c0) / elapsed * 100.0
            oth_w += max(0, v1 - v0) / elapsed

        print(
            f"  [riposo]   risvegli/s={rw_w:4.1f} (tot={win_w + rw_w + oth_w:4.1f})  "
            f"cpu_tot={win_c + rw_c + oth_c:.2f}%  "
            f"worker={rw_c:.2f}%  win={win_c:.2f}%  altri={oth_c:.2f}%"
        )
    finally:
        close_zuer(proc, h, lr)

h = Harness()
try:
    todo = (
        ["latenza", "testo", "immagine", "markdown", "tabella", "riposo"]
        if SCENARIO == "tutti"
        else [SCENARIO]
    )
    for sc in todo:
        if sc == "latenza":
            run_latenza(h)
        elif sc == "testo":
            run_throughput(h, "testo", f"{WORK}/fixtures/long6000.txt", "scroll")
        elif sc == "immagine":
            run_throughput(h, "immagine", f"{WORK}/fixtures/img4000x3000.png", "image")
        elif sc == "markdown":
            run_throughput(h, "markdown", f"{WORK}/fixtures/doc.md", "scroll")
        elif sc == "tabella":
            run_throughput(h, "tabella", f"{WORK}/fixtures/table.csv", "scroll")
        elif sc == "riposo":
            run_riposo(h)
finally:
    h.close()
PY
