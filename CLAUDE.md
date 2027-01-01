# CLAUDE.md — Zuer (Zig 0.17)

Visualizzatore di file: GUI (`zuer-gui`) e TUI (`zuer`) sopra decoder a plugin.
Com'è fatto: [docs/architettura.md](docs/architettura.md). Compilare, impacchettare,
variabili d'ambiente: [docs/sviluppo.md](docs/sviluppo.md). Stato e prossimi passi:
[docs/roadmap.md](docs/roadmap.md). Come si lavora su una issue e come si prova la GUI:
[docs/sviluppo.md](docs/sviluppo.md#lavorare-su-una-issue).

## Prima di chiudere una modifica

- `zig build` (Debug) e `zig build test` passano.
- Toccati `player.zig`, `mpv_video.zig` o altro codice che usa librerie aperte a
  runtime: compila anche in ReleaseSafe (`zig build gui -Doptimize=ReleaseSafe`). I due
  backend sbagliano in modo diverso, e `install.sh` usa solo il secondo.
- `zig fmt` sui file toccati.
- Un file nuovo con dei `test` va importato in `src/tests_core.zig` (o
  `src/decoders/tests_plugins.zig` per i plugin), altrimenti i suoi test non girano.
- **Test unitari solo dove servono**: concorrenza, parser/formati/input ostili,
  persistenza, sicurezza/OOM, invarianti sottili. Niente test unitari su layout/geometria
  UI, formattatori di stringhe banali, etichette o tabelle statiche; mai estrarre un file
  a sé solo per isolare un test. Per la UI bastano `scripts/gui-check.sh` e la prova visiva.
- Una modifica a Zicro di cui Zuer ha bisogno va committata in Zicro, e
  `.github/zicro.ref` aggiornato: la CI compila Zicro a quel commit.

## Stile

- Convenzioni di Zig: funzioni `camelCase`, tipi `PascalCase`, variabili e costanti
  `snake_case` (le costanti anche `MAIUSCOLE`).
- Errori sempre gestiti in modo esplicito (`try`, `catch`, `if (x) |v| … else |err| …`).
- Commenti e documenti in italiano, tranne il `README.md` che è in inglese.

## Regole del codice

- Mai riferire un `extern fn` di una libreria aperta con dlopen (libav, libmpv),
  nemmeno dentro `@TypeOf`: il backend Debug non trova il simbolo al link.
- Un plugin mette in `.err` solo stringhe di `decoder.pluginError`, mai letterali:
  l'host le libera.
- L'allineamento di un buffer sta nel tipo (`[]align(4) u8`), non solo nell'alloc:
  `free` lo verifica.
- Scorciatoie: l'elenco è `src/help_popup.zig` più la tabella del README, da tenere
  allineati a `input.zig`. Mai Ctrl/Cmd+Z (è l'Annulla).
- Dubbi sulle API di `std` (Zig cambia in fretta): leggere i sorgenti in
  `/usr/lib/zig/std`, non indovinare. Se in sessione c'è l'MCP `agy-bridge` (Gemini),
  `web_lookup` serve per le librerie esterne e `adversarial_review` per le patch che
  toccano l'allocazione; altrimenti WebSearch e subagenti.
