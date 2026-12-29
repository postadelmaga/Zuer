# Zuer 1.1.3 — note di rilascio

Versione di correzione, tag `v1.1.3`. Zicro al commit di `.github/zicro.ref` (`main`
di Zicro). Le funzioni, la matrice di parità, le verifiche e i limiti sono quelli della
1.1.0, in [RELEASE-1.1.0.md](RELEASE-1.1.0.md); cosa è cambiato nella 1.1.1 e nella
1.1.2 in [RELEASE-1.1.1.md](RELEASE-1.1.1.md) e [RELEASE-1.1.2.md](RELEASE-1.1.2.md);
qui solo cosa cambia. Stesse parole per come è stato verificato: **verificato** (questa
macchina Linux), **CI** (runner GitHub virtuale), **non verificato**. Su macOS c'è un
livello in più: **sotto Darling** (la build x86_64 eseguita su Linux da Darling, con il
suo AppKit Cocotron sopra X11), che prova il codice di Zuer e Zicro ma non l'AppKit di
Apple.

## Cosa cambia rispetto a 1.1.2

### yt-dlp: trovato anche fuori dal PATH, link per scaricarlo

Su macOS un'app aperta dal Finder non vede il PATH della shell, quindi yt-dlp installato
con Homebrew o MacPorts non veniva trovato. Ora si cerca, in ordine: `ZUER_YTDLP`, la
cartella dell'eseguibile (anche col nome `yt-dlp_macos` del binario delle release), il
PATH, poi `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin` e `~/.local/bin` (su
Windows i link di WinGet). Si cerca a ogni uso: installandolo con Zuer aperto non serve
riavviare. Se manca, la ricerca YouTube dice come installarlo su quel sistema e mostra
il link alle release di yt-dlp; un clic sulla riga lo apre nel browser. (cartelle e
nomi: test unitario, verificato; macOS: sotto Darling con il `yt-dlp_macos` ufficiale)

### Ricerca YouTube che restava bloccata

Modificare il testo mentre una ricerca era in corso lasciava lo spinner acceso per
sempre e ogni ricerca successiva veniva ignorata. Riguarda tutti i sistemi; si vedeva
dove yt-dlp è lento. (sotto Darling)

### macOS: video YouTube in H.264/HEVC

Su macOS yt-dlp sceglieva AV1 o VP9, che sui Mac Intel e M1/M2 si decodificano in
software (CPU piena). Ora preferisce, a parità di risoluzione, H.264 e HEVC, che
VideoToolbox decodifica in hardware su ogni Mac; `ZUER_HWDEC_CAPS` vale anche su macOS
e Windows. (test unitario; apertura di un video YouTube sotto Darling)

YouTube richiede sempre più spesso a yt-dlp un runtime JavaScript (deno): senza, alcuni
video risultano "non riproducibili". Zuer non lo include.
