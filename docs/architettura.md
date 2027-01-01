# Architettura di Zuer

Com'è fatto dentro, in breve. I dettagli stanno nei commenti in testa a ogni file: qui c'è
la mappa e ciò che un file da solo non dice. Per compilare: [sviluppo.md](sviluppo.md); le
misure: [misure.md](misure.md).

Due frontend usano la stessa decodifica e lo stesso rendering:

```
 zuer (TUI)   tui.zig ── loader.zig ─┐
                                     ├─ decoder.zig ── plugin (decoders/*.zig → .so/.dll):
 zuer-gui     gui.zig ── nav.zig ────┘   registro,       text, csv, markdown, image, glb, mesh,
                                         dispatch,       archive, tar, media, pdf, office
                                         estrazione

 rendering GPU:  gpu_renderer.zig (Vulkan) · image_gpu.zig (immagini 2D dmabuf) · renderer/ (binding, pipeline) · voxel.zig · vtex.zig
 rendering CPU:  text_render.zig · table_render.zig · md_layout.zig · highlight.zig · glyph.zig (stb_truetype) · compose.zig
 per sistema:    terminal.zig · clipboard.zig · dynlib.zig · proc.zig · diskcache.zig
                 (finestra, input e audio: zicro/zrame)
```

## Regole che valgono ovunque

- **Un solo punto installa il contenuto.** File, cache dei vicini, stream YouTube,
  riapertura del video e messaggi passano da `nav.zig`: una preparazione che può fallire,
  fuori da `shared.mutex` (`PreparedInstall`), poi il commit sotto lock
  (`commitInstallLocked`). Può fallire solo l'upload GPU di una mesh.
- **Vince l'ultima richiesta.** Ogni navigazione alza `nav.gen`; un lavoro più vecchio che
  finisce dopo non installa nulla. Chi salta da un thread di sfondo controlla `nav.gen`
  nella stessa sezione critica che accoda il caricamento.
- **Ciò che va fatto dopo un caricamento** (ancora `#sezione`, scorrimento da ripristinare)
  si pubblica insieme alla richiesta (`PendingPostLoad`) e si applica solo quando c'è il
  layout di quel contenuto (`text_doc_seq == load_seq`).
- **`shared.decoded` si legge fuori dal lock solo con un pin** (`decoded_pin_count`): chi lo
  sostituisce mette il vecchio in `decoded_retired`, liberato all'ultimo rilascio.
- **Il thread finestra non fa lavori lunghi**: decodifiche, processi esterni e scansioni
  dell'esploratore girano altrove. Eccezione: aprendo un file ne elenca la cartella.
- **`percorso#frammento` ha un solo parser**: `DocTarget` in `fragment.zig` (pagina PDF,
  foglio, voce d'archivio). Un `#` nel nome di un file resta parte del nome.

## Moduli della GUI

| File | Mestiere |
|---|---|
| `gui.zig` | avvio, finestra (stile su `on_before_compose`, `on_draw = null` per il passaggio unico vetro+fotogramma in zrame), callback di input e segnali |
| `render_worker.zig` | ciclo del render worker diviso per ramo (spinner, media, testo, immagini CPU, mesh, overlay, hires, consegna senza copia via `presentRgbaSwap` con contropressione `waitFrameTaken`, traccia; a riposo su Linux dorme su `Wake` con scadenza 50 ms e si sveglia subito su input/install) |
| `render_image_gpu.zig` | integrazione del percorso GPU 2D nel render worker: thread di sfondo `ImageGpuPrep` (`Renderer.init` fuori da `renderer_mutex` e upload texture in due fasi senza bloccare il primo zoom), struct di valori `LabelOverlaySpec`/`HudOverlaySpec` per etichetta e pillola a dirty-rect, riarmo `.busy` senza spin a finestra nascosta, rilascio dei `wl_buffer` (slot 1..3) via `releaseVideoSlots` e ripiego su CPU con ricerca PDF aperta |
| `image_gpu.zig` | pipeline Vulkan 2D su Linux/Wayland per zoom/pan/rotazione di immagini opache e pagine PDF: `StaticPinPool` con pre-riserva al pin (infallibile sotto OOM), upload in due fasi (`prepareUpload` fuori da `renderer_mutex`, `commitUpload` breve sotto `renderer_mutex`, tetto 128 MiB), resa su 3 slot dmabuf liberi (1..3) con margini vetro e angoli arrotondati (su KDE/KWin lo sfondo dietro il piano resta sfocato); ripiego silenzioso su `composeFrame` senza spegnere il 3D |
| `gui_state.zig` | stato condiviso, raggruppato per lock (`shared`, `nav`, `pf`); la sorgente aperta è la union `Shared.source` |
| `nav.zig` | file della cartella, caricamento, prefetch dei vicini, installazione |
| `input.zig` | tastiera, rotella, mouse, selezione, comandi di vista |
| `layout.zig` | dal tipo di contenuto a forma, zoom e misura iniziale della finestra |
| `compose.zig` | immagini (zoom, rotazione senza copie, quattro sfondi per la trasparenza, `MipChain`; oltre 1 MP per fasce di righe sullo scheduler), selezione e barra linguette |
| `anim_image.zig`, `anim_ctrl.zig` | immagini animate (GIF, WebP, APNG) in streaming con pausa `Spazio` e tetto 64 MiB |
| `hires.zig` | nitidezza allo zoom profondo (PDF e immagini > 4096 px, tetto 128 MiB) |
| `text_render.zig`, `table_render.zig` | layout ritenuto (con aggiunta incrementale per `-f`), tabelle, barra linguette; dipinge solo la parte visibile |
| `follow.zig`, `text_sanitize.zig` | thread dedicato per `-f` (pulizia del testo a pezzi, la stessa del decoder): `inotify` su Linux (con rete di sicurezza periodica), polling su macOS/Windows, rotazione per inode |
| `md_parse.zig`, `md_layout.zig`, `highlight.zig` | Markdown: blocchi, impaginazione (schermo e stampa), ruoli del codice |
| `md_link.zig` | link: quali si aprono e dove, percorsi relativi, ancore in stile GitHub |
| `doc_search.zig`, `search_bar.zig` | ricerca: motore puro; barra, worker e salto al risultato |
| `hud.zig`, `overlay_ui.zig`, `file_kind.zig` | indicatori con dissolvenza; elementi comuni degli overlay; categorie e distintivi condivisi con Android (`KindFor`: la tabella dei formati è un parametro) |
| `ui_theme.zig`, `theme_pref.zig`, `dbus.zig` | palette unica (scuro/chiaro da `zicro.theme`), preferenza `tema`, rilevamento sistema e client D-Bus |
| `home.zig`, `recent.zig` | schermata iniziale all'avvio senza file, elenco recenti (max 12, verifica asincrona) |
| `file_explorer.zig`, `thumbs.zig`, `card_grid.zig` | esploratore (`e`), miniature, griglia da 2 a 8 colonne |
| `yt_state.zig`, `yt_backend.zig`, `yt_search.zig`, `yt_queue.zig`, `yt_vtt.zig`, `ytdlp.zig` | YouTube (`y`): stato puro, piano dati/rete `yt-dlp`, UI overlay, coda, sottotitoli |
| `clipboard.zig`, `png_encode.zig`, `reveal.zig` | appunti, copia immagine (fino a 64 MP), «Mostra nella cartella» |
| `print.zig`, `print_pdf.zig` | stampa (Ctrl+P) |
| `updater_keys.zig`, `updater.zig`, `updater_net.zig`, `updater_apply.zig`, `update_popup.zig` | aggiornamento automatico (#90): chiavi pubbliche Ed25519 (attiva e riserva), verifica stretta (firma sui byte grezzi prima del JSON, `schema: 1`, SemVer anti-downgrade, nome file canonico, size+SHA-256), `curl` HTTPS-only senza telemetria, lock di istanza singola, applicatore Windows (NSIS `/S /UPDATE=<pid>`, handle senza `FILE_SHARE_WRITE`) e macOS (`tar`, `codesign`/`Info.plist`/`lipo`, `renamex_np` con rollback e ripiego `EPERM`), pillola/Home/scheda/toggle nel popup aiuto |

La TUI (`main.zig`) è un documento zicro: stato in `state.zig`, vista in `tui.zig`,
decodifica su un thread in `loader.zig`.

La GUI non segue lo stesso modello, per scelta (#16): il suo stato contiene buffer e
layout che non si possono clonare a ogni azione, e `on_mouse` deve sapere subito se un
evento è suo. Resta uno stato condiviso sotto `shared.mutex`, con le regole qui sopra.

**Ricerca.** Testo, Markdown e tabelle si cercano in un colpo solo a priorità
`interactive`; i PDF una pagina alla volta a priorità `background`, dalla pagina corrente
in avanti, lasciando il documento libero fra una pagina e l'altra. I risultati sono offset
nel contenuto, quindi sopravvivono a zoom e ridimensionamento. Tetto: 100.000.

**Link.** Al browser arrivano solo `http`, `https` e `mailto`: su Windows `ShellExecute`
eseguirebbe un `.exe`. I file locali si aprono dentro Zuer. Il link sotto il mouse è un
indice, mai un puntatore nel layout.

**Aggiornamento automatico (#90).** Il controllo parte su un thread dedicato ~10 s dopo
l'avvio (al più uno ogni 24 ore, o 1 ora dopo un errore; un lock cross-processo evita
controlli paralleli tra più finestre; i timestamp nel futuro non bloccano i controlli).
La verifica esegue prima Ed25519 sui byte grezzi di `manifest.json`, poi `schema == 1`,
`name == "zuer"`, SemVer strettamente maggiore (prerelease ignorate) e nome file esatto
atteso per `os`/`arch`. Prima di installare si verifica che non ci siano altre finestre
della stessa installazione aperte (lock condiviso all'avvio promosso a esclusivo prima
dello scambio/avvio installer); il percorso del file aperto passa da
`<cache>/aggiornamenti/reopen.txt`, mai da riga di comando.

## Plugin e formati

I decoder sono librerie caricate a richiesta (`libdecoder_<nome>.so`,
`decoder_<nome>.dll`); su Android sono linkati nell'APK (`android_decode.zig`) e passano
dallo stesso `decoder.decode`.

- **`formats.zig`** — l'unica tabella «quale plugin apre quale estensione». Ne derivano le
  estensioni dei plugin, la forma della finestra e, con `zig build formats-gen`, le liste
  degli script di impacchettamento.
- **`decoder_abi.zig`** — i tipi del risultato (`Decoded`), il loro layout C e la versione
  (`abi_contract` più un'impronta della versione di Zig: host e plugin incompatibili non si
  caricano). Le immagini sono RGBA a 8 bit non premoltiplicato, allineato a 4. `truncated`
  dice perché un contenuto è incompleto: la GUI mostra il badge «incompleto».
- **`decoder.zig`** — l'host: registro, scelta per estensione e per contenuto
  (`detect.zig`), estrazione dagli archivi (`extract_cache.zig`, `bsdtar_extract.zig`). Ogni decode ha un tetto
  di memoria (`capped_allocator.zig`: 12 volte il file, almeno 1 GiB; meno su Android).

**Aggiungere un decoder**: un file in `src/decoders/` con `plugin_name`, `pluginDecode` e
`comptime { decoder.exportPlugin(@This()); }`, una riga in `formats.zig`, una voce in
`build.zig`. Facoltativi:

| Export | A cosa serve |
|---|---|
| `pluginDecodeCoarse` | prima versione veloce |
| `pluginDecodeHiRes` | ri-render ad alta risoluzione (DPI PDF / lato immagini > 4096 px, #73) |
| `plugin_content_prefix` | quanti byte del file servono (0 = solo il percorso) |
| `pluginSetHost` | servizi dell'host: scheduler, registro dei processi |
| `pluginReleaseCache` | liberare la RAM quando si cambia tipo di file, o prima del `dlclose` |
| `pluginPdfSearchPage` | ricerca in una pagina PDF: rettangoli 0..1 già ruotati (Poppler e PDFium; non su macOS) |

Dentro un plugin l'`io` dell'host non funziona: file e processi passano da due moduli.

- **`proc.zig`** — l'unico posto, su Unix, da cui si lanciano processi. Sempre un argv, mai
  una shell; scadenza, tetto sull'uscita, annullamento. Alla scadenza, o quando Zuer esce,
  muore tutto il gruppo (un job object su Windows).
- **`diskcache.zig`** — cartella per sistema (`~/.cache/zuer/<nome>`,
  `%LOCALAPPDATA%\zuer\<nome>`), scrittura atomica (`0600` per `recenti` e `tema`,
  fuori dalle sottocartelle LRU), tetto LRU. Spenta su Android.

| Cache su disco | Cartella | Tetto | Chiave |
|---|---|---|---|
| mesh (`meshcache.zig`) | `mesh/` | 1 GiB | percorso reale; valida per mtime, dimensione e checksum |
| texture (`decoders/texcache.zig`) | `tex/` | 256 MiB | hash dei byte codificati |
| pagine PDF (`decoders/pdf.zig`) | `pdf/` | 256 MiB | percorso, dimensione, mtime, pagina, risoluzione |
| tile delle texture (`vtcache.zig`) | `vt/` | 512 MiB | dimensioni e hash dei pixel |
| miniature (`thumbs.zig`) | `thumbs/` | 128 MiB | cartella reale, nome, mtime, dimensione |
| voci d'archivio (`extract_cache.zig`) | `extract/` | 2 GiB | percorso e mtime dell'archivio |

**PDF aperti in RAM** (`decoders/pdf_doc_cache.zig`): gli ultimi due documenti, chiusi dopo
15 s di inattività. Con Poppler e CoreGraphics il lock protegge solo la tabella: chi usa un
documento ne ha il prestito esclusivo, un secondo thread ne apre una copia. PDFium non è
thread-safe, quindi lì si va uno alla volta, e i file fino a 128 MiB si leggono in RAM per
non tenerli bloccati su disco. Uscire da un PDF non aspetta mai un rendering in corso;
prima del `dlclose` invece si aspetta.

## Media

Di un file audio o video il plugin `media` produce solo la scheda (poster, durata, tag). La
riproduzione è una **sessione**.

- **`video.zig`** apre, chiude e avanza la sessione da una sola strada (inoltra seek, pausa
  e tonalità, legge posizione e durata); **`video_ui.zig`** disegna controlli, oscilloscopio
  e sottotitoli. `VideoState.audio` resta solo per la modalità solo audio (mp3, oscilloscopio,
  tasto `v`).
- **`video_decoder.zig`** è l'interfaccia comune della sessione video: coda SPSC senza lock
  (`wake.zig`), `gen`/seek, taglia, sveglia e `union(enum)` esaustiva sui due motori (gate a
  livello di tipo per `-Dmpv=false`, `-Dffmpeg=false`, Windows, macOS e Android). Un seek non
  svuota la coda: alza una generazione e i frame vecchi si scartano.
- **mpv** (`engine_mpv.zig` + `decoders/mpv_video.zig`, Linux, preferito) fa tutto:
  decodifica (hw quando c'è), audio, clock, sincronia, rete. Il pool `MpvEngine` tiene vivo
  il motore per il video dopo.
- **FFmpeg** (`engine_ffmpeg.zig` + `decoders/player.zig`; Windows, macOS o senza libmpv):
  un thread decodifica in anticipo nella coda; il motore possiede l'`AudioPlayer`
  (`audio_player.zig`) e il proprio clock (correzione verso l'audio, settle, loop). Al tasto
  `v` consegna l'`AudioPlayer` già in corsa e lo riprende alla riaccensione.
- **YouTube**: `yt-dlp` risolve gli indirizzi; video e audio separati li apre ciascun motore
  (mpv con `audio-add`, FFmpeg nel suo `AudioPlayer` con l'origine dei tempi del video). Uno
  stream che cade si riapre dallo stesso punto con indirizzi nuovi.
- **MIDI**: synth incluso (TinySoundFont).
- **Tonalità** (`+` `-` `0`): un valore solo, `Shared.audio_pitch`, che resta da un file
  all'altro. `pitch_shift.zig` per l'audio nostro, il filtro `rubberband` (o una catena
  lavfi) in mpv, trasposizione delle note nei MIDI.

## Concorrenza

Il lavoro CPU passa da **uno scheduler condiviso** (`scheduler.zig`):

- worker creati quando servono, al massimo `ZUER_WORKERS`; dopo 2 s fermi escono;
- quattro priorità: `critical` (composizione del fotogramma sul render worker),
  `interactive` (il file aperto), `normal` (miniature), `background` (prefetch, ricerca
  nei PDF), con anti-starvation;
- `parallelFor`: il chiamante lavora anche lui (usato da `composeFrame` e
  `MipChain.ensure` oltre 1 MP, e in decode/staging), e i worker cedono il posto a chi è
  più urgente;
- i plugin lo ricevono come tabella C (`HostServices`); senza, usano thread propri;
- `beginForeground`/`endForeground` attorno al decode chiesto dall'utente: i lavori di
  sfondo li leggono e si fanno da parte.

Hanno **thread propri**, di proposito: finestra, render, loader, prefetch e `follow.zig`
(cicli permanenti / `inotify`); audio, MIDI e video (tempo reale; chiusura con
`DeviceOut.interrupt()` prima del `join`); YouTube, appunti e browser (aspettano
processi esterni); scrittura della cache mesh (nel pool ritardava il file in primo piano).

I test dello scheduler impongono l'ordine delle corse con hook e lock, non con attese.

## Miniature dell'esploratore

1. La scansione legge solo i nomi, fuori dal thread finestra, fino a 100.000 voci. Alza la
   **generazione**: il lavoro della cartella precedente non installa più nulla.
2. Filtro e ordinamento cambiano `FxState.visible`, un elenco di indici: le miniature
   restano legate al file giusto.
3. Un job riempie dimensioni e date (tutte fino a 512 voci, oltre solo attorno a ciò che si
   vede), legge la cache su disco e decodifica ciò che manca, partendo dalle card visibili.
   Può chiamare un secondo job (`ZUER_THUMB_JOBS`, 2 di default).
4. Mentre l'utente apre un file ne resta uno solo.

In RAM stanno al massimo 96 miniature (circa 24 MB): scorrendo, le più lontane lasciano il
posto. Niente miniatura oltre 256 MB; un solo decode pesante alla volta (PDF, video,
strumenti esterni, file oltre 8 MiB). Un decode fallito non si ritenta per 24 ore.

## File aperti dal sistema

Finder, «Apri con», trascinamento: su macOS il percorso arriva come evento, non in argv.
Tutto finisce in `file_explorer.openFromSystem`, sul thread finestra, ed equivale a lanciare
`zuer-gui <percorso>`. Di più file insieme resta aperto l'ultimo; uno mancante è segnalato
e non ferma gli altri.

**Errori.** Un messaggio (file assente, permessi, decode fallito) ha `source` = `.message` e
non entra mai nella cache dei vicini: un file creato dopo si apre, invece di mostrare
l'errore di prima.

**Accenti in un'altra forma Unicode** (`unicode_path.zig`). Da macOS i nomi arrivano
decomposti (NFD); su un filesystem che confronta i byte `città.png` non si trova.
`findEquivalent` interviene solo dopo un `FileNotFound`: elenca la cartella e prende la voce
con la stessa NFD. Se sono più d'una non ne sceglie nessuna (`AmbiguousName`). Maiuscole e
minuscole contano. Le tabelle vengono da `scripts/gen-unicode-nfd.py`; la prova sotto
Darling è `scripts/darling-open-check.py <Zuer.app>`.
