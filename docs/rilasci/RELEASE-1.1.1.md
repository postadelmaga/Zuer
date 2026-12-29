# Zuer 1.1.1 — note di rilascio

Versione di correzione, tag `v1.1.1`. Zicro al commit di `.github/zicro.ref` (`main`
di Zicro). Le funzioni, la matrice di parità, le verifiche e i limiti sono quelli della
1.1.0, in [RELEASE-1.1.0.md](RELEASE-1.1.0.md); qui solo cosa cambia. Stesse parole per
come è stato verificato: **verificato** (questa macchina Linux), **CI** (runner GitHub
virtuale), **non verificato**.

## Cosa cambia rispetto a 1.1.0

### Pacchetti: FFmpeg compilata dal sorgente, solo con quello che serve a Zuer

Prima: su Windows le DLL generiche di BtbN (tutti i codec, i filtri, gli encoder), su
macOS le librerie di Homebrew. Ora `scripts/build-ffmpeg.sh` compila FFmpeg al commit
fissato (`5d85b7bf`, gli stessi header di `vendor/ffmpeg`) con `--disable-everything`
e gli elenchi espliciti di demuxer, decoder, parser e protocolli che Zuer usa; dav1d
1.5.4 statico per AV1 su tutte e due. Il configure fallisce se un componente
dell'elenco non esiste o non si attiva. Licenza LGPL-2.1-or-later (nessun componente GPL
né nonfree).

| | 1.1.0 | 1.1.1 |
|---|---|---|
| installer Windows | 44,3 MB | 8,6 MB |
| archivio macOS | 11,6 MB | 7,5 MB |

- Windows (CI): MSYS2 UCRT64, D3D11VA, TLS con Schannel (di sistema), thread nativi,
  libgcc e winpthread statiche: le DLL dipendono solo da DLL di sistema (la CI lo
  controlla).
- macOS (CI): VideoToolbox, SecureTransport.
- **`scripts/ffmpeg-check.sh`**: un clip per ogni combinazione contenitore/codec
  dell'elenco (34: H.264, HEVC 8 e 10 bit, AV1, VP8, VP9, MPEG-1/2/4, DivX 3, MJPEG,
  Theora, HLS; AAC, AC-3, E-AC-3, DTS, MP2, MP3, FLAC, Vorbis, Opus, ALAC, PCM, μ-law,
  ADPCM), aperto con lo stesso player di zuer-gui: video 60 frame, pts continui, seek;
  audio orologio che avanza. Tracce audio mute. Nella CI in modalità stretta (un caso
  saltato è un errore) su Windows e macOS; **verificato** anche su Linux con la stessa
  build.

### Note di licenza nei pacchetti

`THIRD-PARTY-NOTICES.txt` (libwebp, nanosvg, TinySoundFont, stb) entra nell'installer
Windows e nel bundle macOS; la CI verifica che ci sia. Nella 1.1.0 mancava (era solo
nelle note della release).

### Correzioni

- **macOS, orologio audio**: finché AudioQueue non riporta una posizione, la latenza è
  tutto l'inviato (prima 0: il video partiva avanti); la posizione non supera mai il
  tempo reale trascorso dall'avvio della coda. (CI)
- **HLS, seek all'indietro**: il demuxer HLS di FFmpeg, col flag "all'indietro", tornava
  all'inizio del segmento e poi di un altro segmento: il seek atterrava secondi prima.
  Per HLS il seek va senza flag. (verificato, CI)
- **Video, cornice**: il piano video (Linux, dmabuf) sta sotto la finestra e non era
  ritagliato dai suoi angoli arrotondati: un video che riempie la finestra aveva angoli
  vivi, al contrario di PDF e immagini. Ora il buffer ha l'alfa (ABGR8888, dove il
  compositor lo annuncia; altrimenti angoli vivi come prima) e gli angoli sono
  ritagliati con la stessa copertura del resto della finestra. Verificato sotto KWin:
  stesso profilo dell'arco di un'immagine, riga per riga.
- **Video, schermo intero (f)**: un video piccolo restava alla sua taglia di render (al
  massimo 2×) al centro dello schermo. Ora il piano è scalato al rettangolo adattato,
  come immagini e PDF. Verificato sotto KWin (320×240 → 1440×1080 su 1920×1080; finestra
  di altra forma: barre ai lati).
