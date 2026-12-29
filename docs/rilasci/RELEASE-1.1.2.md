# Zuer 1.1.2 — note di rilascio

Versione di correzione, tag `v1.1.2`. Zicro al commit di `.github/zicro.ref` (`main`
di Zicro). Le funzioni, la matrice di parità, le verifiche e i limiti sono quelli della
1.1.0, in [RELEASE-1.1.0.md](RELEASE-1.1.0.md); cosa è cambiato nella 1.1.1 in
[RELEASE-1.1.1.md](RELEASE-1.1.1.md); qui solo cosa cambia. Stesse parole per come è
stato verificato: **verificato** (questa macchina Linux), **CI** (runner GitHub
virtuale), **non verificato**. Su macOS c'è un livello in più: **sotto Darling** (la
build x86_64 eseguita su Linux da Darling, con il suo AppKit Cocotron sopra X11), che
prova il codice di Zuer e Zicro ma non l'AppKit di Apple.

Solo macOS cambia: Linux e Windows sono come nella 1.1.1.

## Cosa cambia rispetto a 1.1.1

### macOS: testo da tastiera

La casella di ricerca YouTube (`y`) restava vuota: su macOS la finestra mandava i tasti
ma non il testo. Ora il testo viene dai `characters` dell'evento, con il layout della
tastiera, i tasti morti e Option già applicati dal sistema, come `WM_CHAR` su Windows e
xkbcommon su Linux. Con Cmd o Ctrl premuto nessun testo (sono scorciatoie); frecce e
tasti funzione restano tasti. (sotto Darling; non verificato su un Mac)

### macOS: finestra senza barra del titolo, come su Linux

- La finestra è senza bordi di sistema e ha la cornice di Zuer (vetro e angoli
  arrotondati) come su Linux; l'ombra è quella di macOS. A schermo intero è quadrata.
- Prende il fuoco e riceve la tastiera: una finestra senza bordi di AppKit di suo non
  diventa "key window".
- Si sposta trascinandola entro 30 px dal bordo, come su Linux.

(sotto Darling; non verificato su un Mac)
