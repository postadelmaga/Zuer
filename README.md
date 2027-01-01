# Zuer

Un visualizzatore di file veloce, scritto in Zig. Apri un file, o una cartella, e lo vedi
subito: documenti, tabelle, immagini, video, audio, modelli 3D e archivi.

Funziona su **Linux**, **Windows** e **macOS** (Apple Silicon e Intel). Versione **0.4.0**:
le novità sono in [RELEASE.md](RELEASE.md).

## Cosa apre

- **Testo e codice**, anche Markdown
- **Tabelle**: CSV, Excel (`.xlsx`), OpenDocument (`.ods`)
- **Documenti**: PDF, Word (`.docx`), PowerPoint (`.pptx`), OpenDocument (`.odt`, `.odp`)
- **Immagini**: PNG, JPEG, WebP, GIF, SVG, HEIC, AVIF, TIFF, RAW delle fotocamere e altre
- **Video e audio**: MP4, MKV, WebM, MOV, AVI, MP3, FLAC, WAV, Ogg, MIDI e molti altri
- **Modelli 3D**: OBJ, STL, glTF/GLB, PLY
- **Archivi**: ZIP, TAR (anche compressi), 7z, RAR, ISO e altri: ne mostra il contenuto, e
  da ZIP e TAR apre anche i singoli file

Il formato si riconosce dal contenuto, anche se l'estensione manca o è sbagliata.
L'elenco completo, con i dettagli per sistema, è in [docs/formati.md](docs/formati.md).

## Scaricare

I pacchetti pronti sono nelle [Release su GitHub](https://github.com/postadelmaga/Zuer/releases):

| Sistema | File |
|---|---|
| macOS con chip Apple (M1, M2…) | `zuer-<versione>-macos-arm64.tar.gz` |
| macOS con processore Intel | `zuer-<versione>-macos-x86_64.tar.gz` |
| Windows 10/11 | `zuer-<versione>-windows-x64-setup.exe` |
| Ubuntu 26.04 LTS | `zuer-<versione>-ubuntu26.04-amd64.deb` (`sudo apt install ./zuer-…deb`) |
| Altre distribuzioni Linux | dai sorgenti (vedi sotto) |

I pacchetti non sono firmati da Apple o Microsoft, quindi al primo avvio il sistema
avvisa. Come aprirli comunque: [RELEASE.md, sezione "Distribuzione"](RELEASE.md#distribuzione).

## Usare

```sh
zuer-gui foto.jpg        # apre un file in una finestra
zuer-gui ~/Immagini/     # apre una cartella: si passa da un file all'altro
zuer tabella.csv         # nel terminale (solo Linux)
```

| Tasto | Cosa fa |
|---|---|
| `↑` `↓` | file precedente o successivo della cartella |
| `←` `→` | pagina nei PDF, ±5 secondi nei video, altrove cambia file |
| `Home` `Fine` | inizio e fine del documento, altrove primo e ultimo file |
| `+` `-` `0` | zoom; `0` alterna vista adattata e pixel reali |
| `v` | sfondo delle immagini trasparenti (scacchiera, vetro, bianco, scuro); solo audio nei video; voxel nei 3D |
| `Spazio` | play e pausa di video, audio e immagini animate |
| `+` `-` `0` durante video e audio | tonalità un semitono su, giù, originale (anche su YouTube) |
| `i` | informazioni sul file |
| `t` | alterna tema chiaro e scuro (di partenza segue il sistema) |
| `Ctrl+C` (`⌘C` su macOS) | copia testo selezionato, immagine o pagina PDF come PNG (con rotazione e alpha), link YouTube o percorso |
| `Ctrl+P` (`⌘P` su macOS) o l'icona in alto | stampa PDF, immagini, testi e markdown (come li mostra) |
| clic sul nome del file in alto a destra | mostra il file nella cartella di sistema |
| clic sull'indicatore pagina PDF | salta a una pagina (`Invio` conferma, `Esc` annulla) |
| `Ctrl+F` (`⌘F` su macOS) | cerca in testo, codice, Markdown, tabelle e PDF (non nei PDF su macOS); `Invio` e `Maiusc+Invio` per spostarsi |
| clic su link, `Backspace` | nei Markdown apre link web, file/cartelle locali e `#sezione`; `Backspace` torna indietro |
| `e` `y` | esplora i file (`Ctrl+F`/`/` filtra, pulsante ordina), cerca su YouTube |
| `h` | tutti i tasti |
| `Esc` | chiude il popup aperto, esce dallo schermo intero, poi chiude |
| rotellina, PagSu/PagGiù | scorre il testo |
| tasto destro tenuto premuto | sposta la finestra |

Su Windows e macOS Zuer compare in "Apri con" senza cambiare le app predefinite. Su
Linux `install.sh`, alla prima installazione, lo rende l'app predefinita per immagini,
testo, CSV, Markdown, modelli 3D e ZIP; gli aggiornamenti lasciano le associazioni
come sono.

## Aggiornamenti automatici

All'avvio (dopo circa 10 secondi e al massimo una volta ogni 24 ore), `zuer-gui` scarica
in sola lettura `manifest.json` e la sua firma Ed25519 (`manifest.json.sig`) dall'ultima
release su GitHub. **Non invia alcun dato** (né la versione installata né identificativi;
nessun token né API GitHub). Se è disponibile una versione stabile più recente, compare
una piccola pillola accanto al nome del file e una riga nella schermata iniziale:

- su **Windows** (installato tramite setup) e **macOS** (bundle `.app` scrivibile), la
  scheda permette di scaricare, verificare crittograficamente e installare
  l'aggiornamento riavviando Zuer sullo stesso file;
- su **Linux** (e sulle copie spostate a mano o protette da macOS «Gestione app») mostra
  solo l'avviso con «Apri la pagina».

Per spegnere il controllo: apri la guida (`h`) e clicca su **Controllo aggiornamenti:
sì/no**, imposta `ZUER_NO_UPDATE_CHECK=1`, oppure compila con `-Dupdate-check=false`.

## Compilare su Linux

Servono **Zig 0.17**, `glslc` (shaderc) e il framework [Zicro](../Zicro) nella cartella
accanto (`../Zicro`).

```sh
zig build -Doptimize=ReleaseFast   # compila
./install.sh                       # installa in ~/.local/bin, con le associazioni dei file
./install.sh --uninstall           # disinstalla
```

Dipendenze di sistema, build per Windows e macOS, opzioni e strumenti:
[docs/sviluppo.md](docs/sviluppo.md). Come è fatto dentro: [docs/architettura.md](docs/architettura.md).
Cosa viene dopo: [docs/roadmap.md](docs/roadmap.md).

## Licenza

Copyright © 2026 Francesco Magazzù. Zuer è software libero sotto **GNU Affero General
Public License v3.0 o successiva** ([LICENSE](LICENSE)). I componenti di terze parti e
le loro licenze: [docs/sviluppo.md](docs/sviluppo.md#componenti-di-terze-parti) per i
sorgenti, [RELEASE.md](RELEASE.md) per i pacchetti.

`SPDX-License-Identifier: AGPL-3.0-or-later`
