# Zuer 0.3.0 — note di rilascio

Tag `v0.3.0`, dopo la 0.1.2 ([RELEASE-0.1.2.md](RELEASE-0.1.2.md)). Zicro al commit di
`.github/zicro.ref`. Stesse parole per come è stato verificato: **verificato** (questa
macchina Linux), **CI** (runner GitHub: per macOS sono Mac veri), **non verificato**,
**sotto Darling** (la build macOS x86_64 eseguita su Linux da Darling) e **sotto Wine**
(la build Windows eseguita su Linux da Wine).

## Cosa cambia rispetto a 0.1.2

### Stampa: `Ctrl+P` (`⌘P` su macOS) o l'icona in alto a destra

Accanto al nome del file c'è un'icona a forma di stampante: un clic, o `Ctrl+P`, apre un
pannello di conferma; Invio stampa sulla stampante predefinita, Esc annulla.

- **PDF**: si stampa il file originale.
- **Immagini**: su un foglio A4 orientato come l'immagine, centrata e adattata ai margini.
- **Testi e codice**: testo vero (nitido e selezionabile nel PDF), monospazio con i
  colori della sintassi, numero di pagina in fondo.
- **Markdown**: impaginato come lo si vede a schermo, con colori adatti alla carta; le
  pagine non spezzano una tabella o un blocco di codice e non lasciano un titolo da solo
  in fondo.

Linux e macOS stampano con `lp` (CUPS); su Windows il PDF va all'applicazione
predefinita per i PDF (verbo "stampa" della shell) e, se non lo sa stampare, viene
aperto lì. Se qualcosa manca (CUPS, una stampante predefinita, un lettore PDF) il pannello
lo dice. Nei video, nei modelli 3D e negli archivi l'icona non compare.
(verificato su Linux con un `lp` di prova; sotto Darling: il `lp` di macOS chiamato
davvero, che risponde "nessuna stampante predefinita"; sotto Wine: PDF prodotto e
messaggio "nessuna applicazione sa stampare i PDF"; **non verificato su una stampante
reale**)

### Markdown impaginato davvero

Il markdown prima si vedeva come testo semplice. Ora è impaginato: carattere
proporzionale (Liberation Sans), titoli più grandi per livello, grassetto, corsivo,
barrato, codice in linea su fondo, link colorati, elenchi puntati, annidati, numerati e
di attività, citazioni, blocchi di codice con i colori della sintassi, righe orizzontali
e tabelle con allineamento e celle che vanno a capo. Selezione e copia seguono la nuova
impaginazione: il testo copiato resta pulito (elenchi coi loro segni, celle separate da
tabulazioni). (verificato su Linux; sotto Darling e sotto Wine)

Limiti: i link `[testo][rif]` restano testo, le immagini mostrano il loro testo
alternativo, i caratteri assenti dai due font (come `⌘`) compaiono come un riquadro.
File costruiti apposta (migliaia di livelli annidati, migliaia di `*` o `[` aperti) non
bloccano né fanno cadere Zuer: oltre una certa profondità il resto diventa testo.
