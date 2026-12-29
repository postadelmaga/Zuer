# Zuer 0.1.2 — note di rilascio

Tag `v0.1.2`, dopo la 0.1.1 ([RELEASE-0.1.1.md](RELEASE-0.1.1.md)). Zicro al commit di
`.github/zicro.ref`. Stesse parole per come è stato verificato: **verificato** (questa
macchina Linux), **CI** (runner GitHub: per macOS sono Mac veri), **non verificato**, e
**sotto Darling** (la build macOS x86_64 eseguita su Linux da Darling).

## Cosa cambia rispetto a 0.1.1

### Apertura senza salti

Zuer apriva prima una finestra grande e poi la adattava al file. Ora prepara il file
prima di creare la finestra, che compare già della forma giusta e col contenuto pronto.
Se un file richiede più di 0,6 s, la finestra parte su una stima e si adatta dopo,
come prima. Su macOS, aprendo dal Finder, Zuer non mostra più la finestra della
ricerca YouTube che poi diventava quella del file. (verificato su Linux con immagini,
video e PDF; sotto Darling: 21 casi di apertura dal Finder; CI: `open -a` su macOS
arm64 e Intel, finestra nata sul file)

### Informazioni sul file: `i`

Un popup con nome, tipo, risoluzione (dei video quella vera), pagina, durata, righe e
colonne o vertici a seconda del file, peso, data di modifica, cartella e posizione nella
cartella. Si aggiorna mentre si naviga con le frecce; `i` o Esc lo chiudono.
(verificato su immagini, video, PDF e testo)

### Tasti rivisti

- Tolti: `1`…`5` (stile della finestra) e `Ctrl+D`. `h` ora apre e chiude la guida
  (prima andava tenuto premuto).
- Nuovi: `Home`/`Fine` (primo e ultimo file; inizio e fine nei testi; prima e ultima
  pagina nei PDF; nei video `Home` riparte dall'inizio), `Maiusc+←/→` (±30 secondi),
  `1` (pixel reali), `Ctrl+C` fuori dai testi (copia il percorso), `Ctrl+W`/`Ctrl+Q`
  per chiudere (Cmd su macOS).
- `+`, `-` e `?` seguono la tastiera in uso: sulla tastiera italiana lo zoom ora
  funziona.
- Esc chiude prima il popup aperto, poi esce dallo schermo intero, poi chiude Zuer.
  Prima su Linux e Windows ogni Esc chiudeva Zuer, anche dalla ricerca YouTube o
  dentro un archivio.

(verificato su Linux con una tastiera virtuale; non verificato a mano su Windows e macOS)
