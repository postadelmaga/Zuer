# Zuer 1.1.4 — note di rilascio

Versione di correzione, tag `v1.1.4`. Zicro al commit di `.github/zicro.ref` (`main`
di Zicro). Le funzioni, la matrice di parità, le verifiche e i limiti sono quelli della
1.1.0, in [RELEASE-1.1.0.md](RELEASE-1.1.0.md); cosa è cambiato nelle versioni 1.1.1,
1.1.2 e 1.1.3 in [RELEASE-1.1.1.md](RELEASE-1.1.1.md), [RELEASE-1.1.2.md](RELEASE-1.1.2.md)
e [RELEASE-1.1.3.md](RELEASE-1.1.3.md); qui solo cosa cambia. Stesse parole per come è
stato verificato: **verificato** (questa macchina Linux), **CI** (runner GitHub
virtuale), **non verificato**. Su macOS c'è un livello in più: **sotto Darling** (la
build x86_64 eseguita su Linux da Darling, con il suo AppKit Cocotron sopra X11), che
prova il codice di Zuer e Zicro ma non l'AppKit di Apple.

## Cosa cambia rispetto a 1.1.3

### macOS: pacchetto per i Mac Intel

Oltre a quello per Apple Silicon c'è `zuer-1.1.4-macos-x86_64.tar.gz` per i Mac Intel,
con lo stesso contenuto (FFmpeg con VideoToolbox e dav1d, MoltenVK). È compilato e
provato su un runner Intel, con le stesse verifiche del pacchetto arm64 tranne il 3D
con Vulkan: sulla GPU paravirtuale di quella macchina virtuale Metal chiude il processo
mentre MoltenVK ne sonda le capacità, prima che Zuer disegni qualcosa. Sui Mac Intel
veri (GPU Intel o AMD) il 3D non è verificato; in una macchina virtuale macOS su Intel
aprire un modello 3D può chiudere Zuer. (CI; sotto Darling, che esegue proprio la build
x86_64: PDF, immagini e documenti office)

### macOS: istruzioni per il primo avvio

Da macOS 15 il clic destro → Apri non scavalca più il blocco di Gatekeeper sulle app non
notarizzate: le istruzioni ("Distribuzione", in RELEASE.md) ora dicono come aprire Zuer da
Impostazioni di Sistema → Privacy e sicurezza → Apri comunque.

### macOS: più formati, con i componenti del sistema

- **Immagini** con ImageIO: HEIC, JPEG 2000, JPEG XL, OpenEXR, DDS, ICNS, PICT e i RAW
  delle fotocamere (DNG, CR2/CR3, NEF, ARW, ORF, RW2, RAF e altri). Le foto escono
  dritte: ImageIO ne applica l'orientamento EXIF, e decodifica un RAW già ridotto al
  lato che serve. (HEIC e JPEG 2000: CI; gli altri dipendono dalla versione di macOS:
  CI quando il runner li sa generare; orientamento TIFF: sotto Darling)
- **Archivi** col `tar` di sistema (bsdtar): 7z, RAR, ISO, CPIO, XAR/PKG, CAB, RPM, LHA.
  Un archivio danneggiato dà un errore leggibile. (7z, ISO, CPIO, XAR e l'archivio
  danneggiato: CI; 7z, ISO e CPIO anche sotto Darling; RAR, CAB, RPM e LHA: non
  verificato)
- **Documenti** Word `.doc`, RTF e `.webarchive` come testo, con `textutil` di sistema.
  (CI)

### Video e audio: più formati su macOS e Windows

La FFmpeg compilata per i pacchetti apre ora anche WMV/ASF (WMV 1-3, VC-1), FLV, MPEG
program stream (`.mpg`, `.vob`), DV, ProRes, DNxHD, VP6, Cinepak, Indeo, HuffYUV, FFV1,
e in audio WMA, AIFF, CAF, W64, AC-3/E-AC-3, DTS, TrueHD, AMR, WavPack, Monkey's Audio,
Musepack e TTA. (verificato con la stessa configurazione su Linux: 53 casi di
`scripts/ffmpeg-check.sh`; CI su macOS e Windows)

### Archivi `.tar.zst` e `.tar.xz` su tutti i sistemi

zstd e xz si decomprimono dentro Zuer; gli altri formati d'archivio passano dal `tar`
di sistema quando è bsdtar (macOS, Windows 10+; su Linux il pacchetto
`libarchive-tools`). (verificato; test unitario)

### Spostare la finestra col tasto destro

Tenendo premuto il tasto destro in qualunque punto del contenuto la finestra si sposta:
senza bordi né barra del titolo era scomodo su macOS e Windows. Il destro sulle card
della ricerca YouTube e nell'esploratore file fa ancora quello che faceva. (macOS: sotto
Darling; Linux e Windows: non verificato)

### YouTube: qualità Auto e coda "guarda dopo"

- Qualità **Auto** (predefinita): l'altezza segue la finestra, almeno 720p; sale dopo
  1,5 s a una vista più grande (schermo intero) e non scende mai.
- **Coda**: tasto destro o Ctrl+Invio su una card la mette in coda (chip "Coda (N)",
  badge "in coda #n"); a fine video parte il prossimo, `n` lo salta. Si salva fra una
  sessione e l'altra.

(non verificato per questa nota)

### Guida dei tasti

Tenendo premuto `h` compare l'elenco dei tasti sopra qualunque contenuto, su due colonne
se c'è posto; si chiude al rilascio. (non verificato per questa nota)
