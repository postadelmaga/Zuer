# Roadmap di Zuer

Cosa resta da fare e in che ordine, più i limiti noti che non hanno una issue. Lo stato
di ogni lavoro sta nelle [issue](https://github.com/postadelmaga/Zuer/issues), la storia
in git: qui non si ripetono. Com'è fatto il progetto: [architettura.md](architettura.md).

## Issue aperte, per tema

L'ordine dentro ogni tema è quello consigliato. «Prova» dice se il lavoro si può
verificare sulla macchina Linux di sviluppo.

| Tema | Issue | Prova |
|---|---|---|
| **Contenuti** | #72 immagini animate · #73 nitidezza allo zoom profondo · #75 voci di 7z, rar, tar.xz, tar.zst | sì |
| **Interfaccia** | #88 schermata iniziale · #86 palette unica e tema chiaro | sì |
| **Prestazioni** | #82 `-f` su log grandi · #81 composizione parallela | sì |
| **Riordino** | #85 dividere `yt_search.zig` e `text_render.zig`, insieme a #69 (un solo motore di testo) · #65 `renderWorker` · #66 motore media | #65 e #66 vogliono GPU e audio veri |
| **Distribuzione** | #90 aggiornamento automatico | in parte: serve provare su Windows e macOS |
| **Altri sistemi** | #79 scale-on-decode · #23 colori WIC · #24 colori ImageIO · #5 TUI su Windows · #67 Android | no: servono le macchine |
| **Lungo termine** | #16 GUI sul bus di zicro | da decidere prima di riordinare ancora `renderWorker` |

Di alcune issue di riordino una parte è già nel codice:

- **#65**: framebuffer e sequenza degli overlay sono una funzione sola
  (`ensureFramebuffer`, `drawOverlaysLocked`); resta da dividere `renderWorker` in un
  ramo per funzione;
- **#66**: `cvp9` è spento di default e il disegno sta in `video_ui.zig`; resta
  l'interfaccia comune ai due motori;
- **#67**: il decode passa da `decoder.decode`; manca la prova su un telefono.

Lavori senza issue: Android M2–M4 (Storage Access Framework, griglia di anteprime, media e
intent-filter); icona dentro `zuer-gui.exe` e icona adattiva Android (i derivati stanno in
`icons/`).

## Limiti noti

Difetti conosciuti e accettati, senza issue. Chi ne corregge uno toglie la riga.

**Decoder e file**

- ImageMagick usa la `policy.xml` della macchina: i coder li scegliamo noi, i limiti no.
- Su Windows si rifiutano le voci d'archivio con `:` nel nome e quelle con nomi riservati
  (`aux.c`, `con.h`, `nul.txt`), anche se legittime altrove.
- La pulizia della cache d'estrazione può togliere una cartella un istante prima che
  un'altra istanza la apra: chi perde vede un errore e riapre.
- La prima estrazione di ogni processo percorre tutta la cache (costo non misurato).
- Riaprendo un `.stl` la mesh si ridecodifica: la cache coarse non lo serve (causa non
  cercata).
- Un plugin installato a programma aperto si vede al prossimo avvio.
- `texture_tante.glb` in `hostile-check.sh` è al limite: in Debug usa 54 dei 60 secondi, e
  con la macchina carica li supera.

**Ricerca**

- Nei PDF non c'è su macOS: CoreGraphics non cerca il testo.

**Media**

- MPEG-TS col motore FFmpeg: un seek atterra sul keyframe successivo, fino a un GOP più
  avanti.
- Un errore di lettura nel `Player` vale come fine file: una caduta di rete durante un
  seek riparte da capo.
- Audio e video in contenitori separati (ripiego FFmpeg): se l'audio comincia prima del
  video, quei millisecondi si perdono.

**Sistemi**

- Su macOS e Android un processo esterno ha un gruppo suo ma non una sessione: se apre
  `/dev/tty` può restare fermo fino alla scadenza.
- Android, `pdfPage`: con un PDF cifrato il descrittore resta aperto fino al garbage
  collector.
- Il ricevitore dei crash (`server/zuer-crash.php`) non distingue un panic vero da uno
  inventato: per questo è solo opt-in (`ZUER_CRASH_URL`).

**Mai provato dal vivo**: l'APK su un telefono dopo le correzioni #58 e #59; ricerca nei
PDF, percorsi di rete, copia immagine e «Mostra nella cartella» su Windows e macOS veri;
una libmpv precedente alla 0.38; i RAW attraverso il coder `dng:` di ImageMagick. Le prove
da fare su macchine fisiche: [prove-hardware.md](prove-hardware.md).

## Da non toccare senza motivo

Parti verificate a fondo, da prendere a modello: `scheduler.zig`; la coda SPSC con
`wake.zig`; `icc.zig` (letture opzionali, somme in `u64`, tetti prima di allocare);
l'impronta ABI a comptime e il caricamento dei plugin; gli argomenti dei processi esterni
(sempre argv, mai una shell).
