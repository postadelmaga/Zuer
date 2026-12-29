# Zuer 0.1.1 — note di rilascio

Tag `v0.1.1`, dopo la 0.1.0 ([RELEASE-0.1.0.md](RELEASE-0.1.0.md)). Zicro al commit di
`.github/zicro.ref`. Stesse parole per come è stato verificato: **verificato** (questa
macchina Linux), **CI** (runner GitHub virtuale), **non verificato**, e **sotto Darling**
(la build macOS x86_64 eseguita su Linux da Darling).

## Cosa cambia rispetto a 0.1.0

### Linux: pacchetto .deb per Ubuntu 26.04 LTS

`zuer-0.1.1-ubuntu26.04-amd64.deb`, costruito su Ubuntu 26.04: le dipendenze sono
quelle della distribuzione (FFmpeg, PipeWire, Vulkan, Wayland…) e `apt` le installa da
sé. Binari e plugin in `/usr/lib/zuer`, `zuer` e `zuer-gui` in `/usr/bin`, Zuer nel
menu delle applicazioni. Non cambia le app predefinite. Senza il decoder VP9 su GPU
(compute_vp9 non è nei repository di Ubuntu): il VP9 passa da FFmpeg, come su macOS e
Windows. Serve una sessione Wayland (quella predefinita di Ubuntu). (CI: costruito,
installato con `apt`, `--version` di entrambi i programmi, nessuna libreria mancante,
rimosso; verificato: costruito e installato in un container Ubuntu 26.04)

### macOS: file con gli accenti aperti dal Finder

Un file con lettere accentate aperto dal Finder ("Apri con", doppio clic, `open -a`)
arrivava con il nome in un'altra forma Unicode (decomposta, `è` = `e` + accento) e
Zuer rispondeva che il file non esisteva. Ora lo ritrova confrontando i nomi della
cartella in forma canonica; se due file diversi sono equivalenti non sceglie e lo dice.
Vale anche per cartelle con accenti, giapponese e coreano. (sotto Darling: 21 casi,
apertura a freddo e con Zuer già aperto)

### Un errore non resta in memoria al posto del file

Se un file non si apriva (per esempio perché non c'era ancora), il messaggio d'errore
restava nella cache delle anteprime e tornava anche dopo, a file presente. Ora gli
errori non entrano mai nella cache. (verificato, sotto Darling)

### Esploratore: i collegamenti si vedono

Nell'esploratore (`e`) e nella navigazione con le frecce i collegamenti simbolici
sparivano. Ora valgono per ciò a cui puntano: una cartella collegata si apre come una
cartella. Un collegamento rotto resta escluso. (verificato; sotto Darling la home di
macOS mostra Download, Desktop e Documenti)

### macOS: video senza decodifica hardware

Su un sistema dove VideoToolbox non decodifica il codec, Zuer passa subito alla
decodifica software invece di provarci. Prima, sotto Darling, aprire un mp4 chiudeva
Zuer. (sotto Darling: un mp4 H.264 si riproduce; non verificato su un Mac, dove H.264 e
HEVC restano in hardware)
