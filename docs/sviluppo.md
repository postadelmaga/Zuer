# Compilare e sviluppare Zuer

Com'è fatto dentro: [architettura.md](architettura.md).

## Requisiti

- **Zig 0.17** e **glslc** (shaderc, per gli shader)
- **Zicro** (con dentro zrame, il livello finestra) nella cartella accanto, `../Zicro`. La
  CI lo compila al commit scritto in `.github/zicro.ref`
- **Linux**: loader Vulkan, FFmpeg (pkg-config), `wayland-client`, EGL/GL, GBM (Mesa),
  PipeWire, harfbuzz

Facoltativi, cercati a runtime su Linux:

| Componente | Senza |
|---|---|
| `libmpv.so.2` | il video usa FFmpeg, senza piano dmabuf |
| `libpoppler-glib` o `pdftoppm` | i PDF non si aprono; con il solo `pdftoppm` non si cercano |
| ImageMagick | niente formati immagine rari (HEIC, AVIF, TIFF, RAW…) |
| `bsdtar` | niente 7z, rar, iso e simili |
| `yt-dlp` | niente YouTube |
| `wl-copy` (su X11, per le immagini, `xclip`) | niente copia negli appunti |
| `xdg-desktop-portal` con Print, o `lp` | niente stampa |

## Linux

```sh
zig build                 # Debug, per sviluppare
zig build -Doptimize=ReleaseFast   # zig-out/bin/{zuer, zuer-gui} + plugin in zig-out/lib
./install.sh              # installa in ~/.local/bin + associazioni file (ReleaseSafe)
./install.sh --fast       # come sopra, in Debug: pochi secondi
./install.sh --uninstall  # toglie tutto
scripts/build-deb.sh      # pacchetto .deb
```

`install.sh` rende Zuer l'applicazione predefinita solo alla prima installazione. Su KDE
registra Meta+Z e la voce «Anteprima rapida» di Dolphin. I plugin si cercano solo accanto
all'eseguibile (`<exe>/decoders`, `<exe>`, `<exe>/../lib`), mai nella cartella corrente.

## Windows (da Linux)

```sh
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseFast
scripts/build-ffmpeg.sh windows    # DLL di FFmpeg, in MSYS2 UCRT64 → zig-out/ffmpeg-windows
ZUER_FFMPEG_DIR=zig-out/ffmpeg-windows scripts/build-windows-installer.sh  # → Zuer-Setup.exe
scripts/build-windows-installer.sh --no-ffmpeg                             # senza video né audio
```

- Sempre in **ReleaseFast**: in Debug la composizione su CPU è 3–4 volte più lenta e il 3D va
  a scatti.
- L'installer (NSIS, `makensis`) è per-utente, senza UAC. Zuer compare in «Apri con» e fra le
  app predefinite, senza prendersi i default.
- La finestra col vetro si vede anche sotto Wine; solo la sfocatura dietro richiede Windows
  vero. Senza loader Vulkan si spegne solo il 3D.

## macOS

`scripts/build-ffmpeg.sh` e `scripts/build-macos-bundle.sh`, su un Mac o nella CI. Il target è
sempre `aarch64-macos.13.0` o `x86_64-macos.13.0`: senza versione Zig compila per macOS 15.

FFmpeg è compilata dal sorgente su entrambi i sistemi con i soli demuxer e decoder che Zuer
usa. Il commit è quello degli header in `vendor/ffmpeg`, quindi la stessa ABI;
`scripts/ffmpeg-check.sh` prova ogni formato. In git stanno solo header e import-lib.

## Android

`scripts/build-android-apk.sh` (SDK e NDK, senza Gradle). Oggi si compila soltanto: vedi la
[roadmap](roadmap.md).

## Opzioni di build

| Opzione | Default | Cosa fa |
|---|---|---|
| `-Dvulkan` | sì | rendering 3D; il loader si apre a runtime |
| `-Dffmpeg` | sì | player FFmpeg |
| `-Dmpv` | sì, solo Linux | motore mpv |
| `-Dyt-demo` | no | griglia di YouTube con dati finti (`ZUER_YT_DEMO=1`), per provarla senza rete |
| `-Dupdate-check` | sì | controllo aggiornamenti in-app (`-Dupdate-check=false` per i packager) |
| `-Dupdate-test-key`, `-Dupdate-test-url`, `-Dupdate-test-version`, `-Dupdate-test-hooks` | vuoti / no | solo per build di prova dell'updater (mai da env; `release.yml` rifiuta binari con marcatore di prova o segnaposto) |

## Variabili d'ambiente

| Variabile | Effetto |
|---|---|
| `ZUER_GPU=<indice\|nome>` | sceglie la GPU |
| `ZUER_WORKERS=<n>` | worker dello scheduler (default: core logici − 1) |
| `ZUER_THUMB_JOBS=<n>` | job delle miniature (default 2) |
| `ZUER_MAX_MB=<n>` | dimensione massima dei file (default: metà della memoria disponibile) |
| `ZUER_PREFETCH_MAX_MB=<n>` | RAM per voce nella cache dei vicini (default 64) |
| `ZUER_SOUNDFONT=<file>` | SoundFont per i MIDI |
| `ZUER_YTDLP=<file>` | `yt-dlp` da usare |
| `ZUER_NO_MPV=1` | video col solo motore FFmpeg |
| `ZUER_MPV_OPTS=k=v,…` | opzioni per mpv (`ao=null` per provare senza suono) |
| `ZUER_VIDEO_PLANE=0` | niente piano dmabuf |
| `ZUER_IMAGE_GPU=0` | disattiva il percorso GPU 2D per immagini opache e pagine PDF su Linux/Wayland (`=1` lo forza anche sotto soglia) |
| `ZUER_VULKAN_LOADER=<file>` | loader Vulkan da usare; `none` simula che manchi |
| `ZUER_OPAQUE=1` | finestra opaca: utile sotto Wine |
| `ZUER_TRACE=1` | diagnostica su stderr: motore video, contesto GL, ricomposizioni, frame persi, A/V |
| `ZUER_TEST_STATE=1` | stampa su stderr una riga `[state]` a ogni cambio stato (usata da `scripts/gui-check.sh`) |
| `ZUER_NO_CRASH_REPORT=1` | niente segnalazione dei crash |
| `ZUER_NO_UPDATE_CHECK=1` | disattiva il controllo aggiornamenti a runtime (usata da script di test e CI) |
| `ZUER_CRASH_URL`, `ZUER_CRASH_NO_BROWSER=1` | invio dei crash a un indirizzo proprio; mai il browser |

**Crash.** Il log va in `~/.cache/zuer/crash.log`. All'avvio successivo Zuer apre nel browser
una issue già compilata, che l'utente può rivedere prima di inviarla. Da solo non parte nulla,
salvo verso un `ZUER_CRASH_URL` configurato.

## Strumenti

```sh
zig build test                           # test unitari
zig build gui                            # solo zuer-gui
zuer --json file                         # decodifica col codice della GUI e stampa il risultato
zig build decode-test -- file            # decodifica un file
zig build raster-debug -- file           # testo su PPM (stdout)
zig build print-debug -- file out.pdf    # il PDF che Ctrl+P manderebbe in stampa
zig build gpu-selftest                   # cubo senza finestra: prova la pipeline mesh
zig build bench                          # installa bench-decode e bench-thumbnails
zig build bench-decode -- fg bg...       # latenza di un decode con altri in sfondo
zig build player-test -- video           # frame del motore FFmpeg
scripts/bench-thumbnails.sh dir 5 none seq w1 w2 w3 w4   # miniature senza finestra (richiede `zig build bench`)
```

Gli script di prova, tutti in `scripts/`:

| Script | Prova |
|---|---|
| `verifica.sh [--rapida\|--cross\|--per-commit\|--rilascio] [base]` | verifica in copia isolata contro `.github/zicro.ref` riusando worktree e cache Zig (default: cima del ramo, script rapidi, `gui-check` Debug; `hostile`/`video` solo se toccati) |
| `gui-check.sh [bin] [filtro]` | regressioni automatiche della finestra in sway headless su `[state]` (gira anche nella CI; `[filtro]` per un solo caso in pochi secondi) |
| `gui-bench.sh [bin] [risoluzione] [scenario]` | misure della GUI in sway headless (`latenza`, `testo`, `immagine`, `markdown`, `tabella`, `riposo`): tempi da `[trace]`, FPS, latenza da `[state]`, risvegli e CPU per thread da `/proc` |
| `edge-check.sh` | file limite (gira anche nella CI) |
| `hostile-check.sh` | file ostili: entro 60 s e 4 GB, senza crash |
| `image-check.sh`, `office-check.sh`, `pdf-check.sh`, `ffmpeg-check.sh` | un risultato giusto per formato; vogliono `zig-out/bin/feature-probe` (`zig build feature-probe`) |
| `video-check.sh`, `net-check.sh` | video e stream che cadono, in sway senza schermo |
| `video-sync-check.sh`, `video-bench-gui.sh`, `gpu-reset-check.sh` | video e GPU nella GUI. Aprono finestre: si lanciano dentro uno sway dedicato, o sul desktop con `ZUER_ALLOW_DESKTOP_DISPLAY=1` |
| `vulkan-fallback-check.sh` | Zuer senza Vulkan |
| `update-keygen.sh <cartella>` | genera una coppia Ed25519 (`0600`) per firmare `manifest.json` e stampa la sola chiave pubblica |
| `update-test-server.py` | server HTTP locale con modalità di guasto (`ok`, `bad-sig`, `drop`, `slow`, `silent`) per provare l'updater |

## Lavorare su una issue

Vale per chiunque, persone e agenti. Il flusso ha tre livelli (non serve ripetere
tutto a ogni passo):

1. **Durante lo sviluppo** (pochi secondi, nel working tree):
   `zig fmt --check src build.zig`, `zig build && zig build test`, e per modifiche alla
   finestra `scripts/gui-check.sh "" <filtro>` sul caso interessato (poi tutta la suite
   prima di chiudere la feature).
2. **Prima del push / merge su `main`**: un solo giro di `scripts/verifica.sh` (~1–2 min
   a cache calda: controlla la cima del ramo contro `.github/zicro.ref`, script rapidi,
   `gui-check` Debug e `hostile`/`video` solo se il diff li tocca; `--cross` per verificare
   anche Windows/macOS e, se c'è un NDK, la libreria Android, che la CI non compila). La CI su GitHub esegue poi `ReleaseFast` per
   Windows/macOS e `gui-check` su Linux.
3. **Prima di un tag / rilascio**: `scripts/verifica.sh --rilascio` (aggiunge
   `ReleaseSafe`, cross `ReleaseFast`, `hostile-check` e `video-check` forzati).

Regole fisse:

- Un ramo per gruppo di issue, commit piccoli con il numero della issue. Ogni correzione
  della finestra aggiunge un caso in `scripts/gui-check.sh`.
- **Test unitari mirati**: scriverli per concorrenza, parser/formati/input ostili,
  persistenza, sicurezza/OOM e invarianti non ovvi (registrando eventuali nuovi file in
  `src/tests_core.zig` o `src/decoders/tests_plugins.zig`). Non scrivere test unitari su
  geometria/layout UI, formattazione banale di stringhe o tabelle statiche di etichette,
  e non estrarre un file a sé solo per poterlo testare.
- Un difetto si riproduce prima di correggerlo, poi si prova la correzione. Se è una corsa
  fra thread, si forza l'intreccio con un ritardo temporaneo, non con centinaia di giri.
- **Prove della GUI**: solo in sway senza schermo (`WLR_BACKENDS=headless`,
  `WLR_RENDERER=pixman`), senza suono (`PIPEWIRE_RUNTIME_DIR=/nonexistent`,
  `ZUER_MPV_OPTS=ao=null`), con `xdg-open`, `wl-copy` e D-Bus isolati. Mai sul desktop,
  sugli appunti o sul browser di chi lavora. Ogni prova controlla processo vivo, uscita 0
  e nessun `panic` nel log.
- Gli screenshot si guardano prima di citarli.
- File di lavoro in `zig-out/tmp`, mai in `/tmp`. Mai `git stash`. Si terminano solo i
  processi avviati da sé, per PID. Una sola compilazione pesante alla volta (8 GB RAM).
- Nessuna scorciatoia nuova se ne esiste una con lo stesso senso.
- Il resoconto dice cosa **non** è stato provato. Push, tag e modifiche alle issue solo
  col consenso di chi mantiene il progetto.

## Fare una nuova versione

1. Su `main`, aggiornare `.version` in `build.zig.zon`, `android:versionName` in
   `android/AndroidManifest.xml` e [RELEASE.md](../RELEASE.md); spostare le note vecchie in
   `docs/rilasci/`. Se Zicro è cambiato, il suo commit (già su GitHub) in `.github/zicro.ref`.
2. Test di Zuer e Zicro, poi gli script di prova uno per volta.
3. Prova senza pubblicare:
   `gh workflow run release.yml --ref main -f tag=main -f dry_run=true`.
4. Tag annotato sul commit provato: `git tag -a v<versione> -m "…"` e
   `git push origin v<versione>`. Il workflow compila e pubblica.
5. Per rifarlo sullo stesso tag: `gh workflow run release.yml -f tag=v<versione>`.

### Chiavi di firma degli aggiornamenti (#90)

La firma di `manifest.json` usa una coppia Ed25519. Nel sorgente (`src/updater_keys.zig`)
ci sono due chiavi pubbliche esadecimali (64 caratteri): `active_hex` e `backup_hex`.
Il segnaposto iniziale (tutti zeri) spegne gli aggiornamenti e fa fallire una release reale.

- **Creare la prima chiave**:
  1. `scripts/update-keygen.sh <cartella-privata>` crea `updater-private.pem` (`0600`) e
     stampa la chiave pubblica in esadecimale (non committare mai il `.pem`!).
  2. Configurare su GitHub l'environment `release-signing` (con protezione su tag `v*` o
     approvazione manuale) e salvare il contenuto di `updater-private.pem` nel segreto
     `UPDATER_SIGNING_KEY`.
  3. Copiare l'esadecimale pubblico in `active_hex` di `src/updater_keys.zig` (e preparare
     allo stesso modo una seconda coppia offline di riserva, mettendo la sua pubblica in
     `backup_hex`).
- **Rotazione pianificata**:
  1. Mettere la nuova chiave pubblica in `backup_hex` (se non è già lì) e rilasciare una
     versione intermedia firmata ancora con la vecchia chiave attiva, così gli utenti
     ricevono la nuova chiave di riserva.
  2. Nella release successiva scambiare `active_hex` con la nuova chiave, aggiornare
     `UPDATER_SIGNING_KEY` su GitHub e togliere la vecchia chiave da `backup_hex` (o
     generare una nuova riserva).
- **Se la chiave privata attiva è compromessa**:
  1. Revocare subito `UPDATER_SIGNING_KEY` nell'environment `release-signing` su GitHub.
  2. Promuovere la chiave di riserva offline (`backup_hex`) a nuova `active_hex`, mettere
     una nuova riserva in `backup_hex` e caricare la privata della riserva in
     `UPDATER_SIGNING_KEY`: le versioni già installate accettano la firma della chiave di
     riserva e possono aggiornarsi automaticamente a una build che non si fida più della
     chiave compromessa.
  3. Se la chiave di riserva non era configurata (o è compromessa anch'essa), sostituire
     `active_hex` con una chiave nuova e pubblicare l'avviso nelle note di rilascio per
     l'aggiornamento manuale.

## Componenti di terze parti

In `vendor/`: stb (pubblico dominio / MIT), TinySoundFont (MIT), nanosvg (zlib), header e
import-lib di FFmpeg (LGPL). libwebp (BSD-3-Clause) è una dipendenza Zig compilata dal
sorgente. I pacchetti includono anche FFmpeg LGPL con dav1d (BSD-2-Clause), PDFium su Windows
(BSD-3-Clause, build fissata in `scripts/fetch-pdfium.sh`) e MoltenVK su macOS (Apache-2.0),
ciascuno con la sua licenza accanto.
