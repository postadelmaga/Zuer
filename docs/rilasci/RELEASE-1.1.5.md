# Zuer 1.1.5 — note di rilascio

Versione di correzione, tag `v1.1.5`. Zicro al commit di `.github/zicro.ref` (`main`
di Zicro). Le funzioni, la matrice di parità, le verifiche e i limiti sono quelli della
1.1.0, in [RELEASE-1.1.0.md](RELEASE-1.1.0.md); cosa è cambiato nelle versioni dalla
1.1.1 alla 1.1.4 in [RELEASE-1.1.1.md](RELEASE-1.1.1.md), [RELEASE-1.1.2.md](RELEASE-1.1.2.md),
[RELEASE-1.1.3.md](RELEASE-1.1.3.md) e [RELEASE-1.1.4.md](RELEASE-1.1.4.md); qui solo
cosa cambia. Stesse parole per come è stato verificato: **verificato** (questa macchina
Linux), **CI** (runner GitHub virtuale), **non verificato**, e **sotto Darling** (la
build macOS x86_64 eseguita su Linux da Darling).

## Cosa cambia rispetto a 1.1.4

### macOS: i pacchetti girano davvero da macOS 13

La 1.1.4 dichiarava macOS 13 come minimo (`LSMinimumSystemVersion`), ma tutti i suoi
binari erano compilati per macOS 15.0: Zig 0.17 senza una versione nel target compila
per il 15, e FFmpeg con dav1d prendeva quella del runner. Su macOS 13 e 14 Zuer poteva
non partire, o fermarsi alla prima funzione di sistema assente prima del 15. Ora
`zuer-gui`, i plugin, FFmpeg e dav1d sono compilati per macOS 13.0, e il pacchetto non
si costruisce se un suo binario richiede un macOS più recente di quello dichiarato.
(CI: versione minima di ogni binario; avvio su macOS 13 e 14 non verificato: non ci sono
runner con quelle versioni)

### Video: la prova del seek misura quello che si vede

La prova automatica del seek (`feature-probe video`) guardava dove atterra il salto di
FFmpeg, cioè il keyframe precedente, e non il primo frame mostrato: con video dai
keyframe radi (uno ogni 3-12 secondi) segnalava un errore che nell'app non c'è. Ora
segue lo stesso percorso della finestra e controlla che il primo frame mostrato non
venga prima del punto chiesto (MPEG-TS e HLS possono atterrare sul keyframe
successivo, al più un GOP dopo). Zuer non cambia: il seek era già preciso.
(verificato: i 53 formati di `ffmpeg-check` e due video H.264 a 1080p e 4K; sotto
Darling)
