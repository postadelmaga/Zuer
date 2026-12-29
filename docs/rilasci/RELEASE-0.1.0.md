# Zuer 0.1.0 — note di rilascio

Prima release con la nuova numerazione, tag `v0.1.0`: le release e i tag da 1.0.0 a
1.1.5 sono stati ritirati da GitHub e la numerazione riparte da 0.1. Il codice prosegue
dalla 1.1.5; la sua storia resta nei file RELEASE-1.x.md (l'ultima è
[RELEASE-1.1.5.md](RELEASE-1.1.5.md); funzioni, matrice di parità, verifiche e limiti
in [RELEASE-1.1.0.md](RELEASE-1.1.0.md)). Zicro al commit di
`.github/zicro.ref`. Stesse parole per come è stato verificato: **verificato** (questa
macchina Linux), **CI** (runner GitHub virtuale), **non verificato**, e **sotto Darling**
(la build macOS x86_64 eseguita su Linux da Darling).

## Cosa cambia rispetto a 1.1.5

### macOS: i file si aprono dal Finder

Doppio clic su un file associato, "Apri con → Zuer" o un file trascinato sull'icona nel
Dock: macOS rispondeva "The document … could not be opened. Zuer cannot open files in
the "Documento Zuer" format." Il Finder avvia l'app senza il percorso del file sulla riga
di comando e glielo consegna dopo, come Apple Event; Zuer non lo riceveva. Ora lo
riceve (`application:openURLs:`) e apre il file come se fosse passato da riga di
comando: chiude la ricerca YouTube che compare all'avvio senza file, aggancia le frecce
alla cartella, e una cartella apre il suo primo file. Funziona anche con Zuer già aperto.
(CI: `open -a Zuer.app` con un PDF, poi un'immagine nella stessa istanza, su arm64 e
Intel; sotto Darling, con `-NSOpen`, un'immagine e una cartella)

### Guida dei tasti: niente lampeggio tenendo premuto `h`

Su un Mac la guida (visibile finché si tiene premuto `h`) si apriva e chiudeva a
intermittenza. Ora si chiude solo se `h` resta rilasciato per 150 ms, e le ripetizioni
del tasto non ridisegnano più la finestra. (non verificato su un Mac: sotto Darling la
tastiera non arriva all'app)

### Log: un caricamento fallito si legge anche su stderr

Oltre al messaggio nella finestra, `[gui] caricamento fallito: <file>: <motivo>`.
