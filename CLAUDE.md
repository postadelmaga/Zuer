# CLAUDE.md — Zuer (Zig 0.17)

File viewer: GUI (`zuer-gui`) and TUI (`zuer`) on top of plugin decoders.
How it works: [docs/architecture.md](docs/architecture.md). Building, packaging, environment
variables: [docs/development.md](docs/development.md). What's next:
[docs/roadmap.md](docs/roadmap.md). How to work on an issue and test the GUI:
[docs/development.md](docs/development.md#working-on-an-issue).

## Before closing a change

- `zig build` (Debug) and `zig build test` pass.
- If you touched `player.zig`, `mpv_video.zig` or other code that uses libraries opened at run
  time, also build in ReleaseSafe (`zig build gui -Doptimize=ReleaseSafe`). The two backends
  fail in different ways, and `install.sh` uses only the second.
- `zig fmt` on the files you touched.
- A new file with `test` blocks must be imported in `src/tests_core.zig` (or
  `src/decoders/tests_plugins.zig` for plugins), otherwise its tests don't run.
- **Unit tests only where they matter**: concurrency, parsers, formats and hostile input,
  persistence, security and OOM, subtle invariants. No unit tests for UI layout or geometry,
  trivial string formatting, labels or static tables; never split out a file just to isolate a
  test. For the UI, `scripts/gui-check.sh` and a visual check are enough.
- A change Zuer needs in Zicro must be committed in Zicro, and `.github/zicro.ref` updated: CI
  builds Zicro at that commit.

## Style

- Zig conventions: functions `camelCase`, types `PascalCase`, variables and constants
  `snake_case` (constants also `UPPERCASE`).
- Always handle errors explicitly (`try`, `catch`, `if (x) |v| … else |err| …`).
- Documents in English. Code comments, commit messages and logs in Italian. The interface is in
  Italian and English: every text the user sees goes through the translations, see
  [docs/development.md](docs/development.md#translations).

## Code rules

- Never refer to an `extern fn` of a library opened with dlopen (libav, libmpv), not even
  inside `@TypeOf`: the Debug backend can't find the symbol when linking.
- A plugin puts in `.err` only strings from `decoder.pluginError`, never literals: the host
  frees them.
- A buffer's alignment belongs in its type (`[]align(4) u8`), not only in the alloc: `free`
  checks it.
- Shortcuts: the list is `src/help_popup.zig` plus the README table; keep both in line with
  `input.zig`. Never Ctrl/Cmd+Z (it means Undo).
- Unsure about a `std` API (Zig changes quickly)? Read the sources in `/usr/lib/zig/std`, don't
  guess. If the session has the `agy-bridge` MCP (Gemini), use `web_lookup` for external
  libraries and `adversarial_review` for patches that touch allocation; otherwise WebSearch and
  subagents.
