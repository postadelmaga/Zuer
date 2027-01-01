# `src/c/`: headers for translate-c

Zig 0.17 removed `@cImport`. Each header here lists the `#include` and `#define` lines of one
former `@cImport` block, in the same order. `build.zig` translates it with `b.addTranslateC`,
adds include paths and macros, and exposes the result as a Zig module. Never include these
headers from C.
