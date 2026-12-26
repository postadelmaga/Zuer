//! Cache in-process per gli handle di documento PDF aperti (Poppler, CoreGraphics,
//! PDFium), condivisa tra cambio pagina, tier coarse/full, prefetch e miniature.
//!
//! Contratto di sicurezza e concorrenza:
//! - Chiave esatta `(path, size, mtime_ns)` (nessuna collisione hash): se il file
//!   viene riscritto o sostituito cambia `(size, mtime_ns)` e lo slot vecchio viene
//!   chiuso e rimpiazzato subito; se `stat` fallisce (`!stamp.valid`, file
//!   cancellato) lo slot per quel path viene invalidato subito.
//! - Il mutex OS (`pthread_mutex_t` su Unix, `SRWLOCK` su Windows — mai spin-lock
//!   né `std.Io.Mutex`, che non attraversa il confine dei plugin dinamici) copre
//!   ricerca, apertura, USO del documento e chiusura/eviction: nessun handle può
//!   essere liberato mentre un altro thread lo sta renderizzando.
//! - Capacità 2 slot LRU: regge il PDF aperto + un secondo PDF (prefetch/miniatura)
//!   senza rimbalzi continui e senza accumulare RAM.
//! - Rilascio sia esplicito (`clear()`, chiamato quando la GUI lascia il PDF) sia
//!   automatico dopo inattività (default 15 s, sovrascrivibile con `ZUER_PDF_IDLE_MS`)
//!   tramite un reaper pigro che gira solo finché c'è almeno uno slot occupato.
//! - Tutta la memoria di lunga durata della cache (copie dei path) usa
//!   `std.heap.c_allocator`, mai il `CappedAllocator` della singola richiesta.

const std = @import("std");
const builtin = @import("builtin");

/// Identità del file su disco letta prima dell'accesso alla cache.
/// `valid == false` indica che `stat`/`GetFileAttributesExW` è fallito (file
/// cancellato o inaccessibile): la cache invalida subito l'eventuale slot vecchio.
pub const Stamp = struct {
    valid: bool = false,
    size: u64 = 0,
    mtime_ns: i128 = 0,
};

pub const default_idle_ms: i64 = 15_000;

/// Mutex nativo OS utilizzabile dentro i plugin dinamici senza `std.Io`.
pub const OsMutex = struct {
    inner: if (builtin.os.tag == .windows) SRWLOCK else std.c.pthread_mutex_t = .{},

    const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
    const win = if (builtin.os.tag == .windows) struct {
        extern "kernel32" fn AcquireSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) void;
        extern "kernel32" fn ReleaseSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) void;
    } else struct {};

    pub fn lock(self: *OsMutex) void {
        if (comptime builtin.os.tag == .windows) {
            win.AcquireSRWLockExclusive(&self.inner);
        } else {
            _ = std.c.pthread_mutex_lock(&self.inner);
        }
    }

    pub fn unlock(self: *OsMutex) void {
        if (comptime builtin.os.tag == .windows) {
            win.ReleaseSRWLockExclusive(&self.inner);
        } else {
            _ = std.c.pthread_mutex_unlock(&self.inner);
        }
    }
};

pub fn nowMs() i64 {
    if (comptime builtin.os.tag == .windows) {
        const w = struct {
            extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
        };
        return @intCast(w.GetTickCount64());
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
    }
}

fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const w = struct {
            extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        w.Sleep(ms);
    } else {
        var req: std.c.timespec = .{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast(@as(u64, ms % 1000) * 1_000_000),
        };
        _ = std.c.nanosleep(&req, null);
    }
}

fn configuredIdleMs(default_ms: i64) i64 {
    if (comptime builtin.os.tag == .windows) {
        const c = struct {
            extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
        };
        if (c.getenv("ZUER_PDF_IDLE_MS")) |v| {
            const s = std.mem.span(v);
            if (std.fmt.parseInt(i64, s, 10)) |ms| {
                if (ms >= 50) return ms;
            } else |_| {}
        }
        return default_ms;
    } else {
        if (std.c.getenv("ZUER_PDF_IDLE_MS")) |v| {
            const s = std.mem.span(v);
            if (std.fmt.parseInt(i64, s, 10)) |ms| {
                if (ms >= 50) return ms;
            } else |_| {}
        }
        return default_ms;
    }
}

pub fn DocCache(comptime Handle: type, comptime closeFn: fn (Handle) void) type {
    return struct {
        const Self = @This();
        pub const capacity = 2;

        const Slot = struct {
            occupied: bool = false,
            path: []u8 = &.{},
            size: u64 = 0,
            mtime_ns: i128 = 0,
            handle: Handle = undefined,
            last_used_ms: i64 = 0,
            use_seq: u64 = 0,
        };

        pub const Lease = struct {
            handle: Handle,
            /// Indice dello slot in cache, oppure `null` se l'handle non è stato
            /// cachato (es. file non tracciabile o allocazione path fallita) e va
            /// quindi chiuso dal chiamante al termine dell'uso.
            slot: ?usize,
        };

        mutex: OsMutex = .{},
        slots: [capacity]Slot = @splat(.{}),
        seq: u64 = 0,
        idle_ms: i64 = default_idle_ms,
        idle_env_checked: bool = false,
        reaper_running: bool = false,
        reaper_stop: bool = false,
        reaper_thread: ?std.Thread = null,

        pub fn lock(self: *Self) void {
            self.mutex.lock();
        }

        pub fn unlock(self: *Self) void {
            self.mutex.unlock();
        }

        /// Ottiene l'handle del documento dalla cache oppure lo apre tramite
        /// `openFn`. Da chiamare con `self.lock()` già acquisito; il chiamante
        /// deve mantenere il lock per tutta la durata dell'uso dell'handle e
        /// chiamare `releaseLeaseLocked` (o `invalidateLeaseLocked` in caso di
        /// errore strutturale del documento) prima di `unlock()`.
        pub fn acquireLocked(
            self: *Self,
            path: []const u8,
            stamp: Stamp,
            comptime openFn: anytype,
            open_args: anytype,
        ) !Lease {
            if (!self.idle_env_checked) {
                self.idle_env_checked = true;
                self.idle_ms = configuredIdleMs(self.idle_ms);
            }
            const now = nowMs();
            self.evictExpiredLocked(now, path);

            // File non più presente o non stat-abile: elimina subito eventuale
            // handle vecchio così non si renderizzano mai pagine di un file sparito.
            if (!stamp.valid) {
                self.evictPathLocked(path);
                const h = try @call(.auto, openFn, open_args);
                return .{ .handle = h, .slot = null };
            }

            // Cerca una voce esistente per lo stesso percorso.
            for (&self.slots, 0..) |*s, idx| {
                if (!s.occupied) continue;
                if (!std.mem.eql(u8, s.path, path)) continue;
                if (s.size == stamp.size and s.mtime_ns == stamp.mtime_ns) {
                    self.seq +%= 1;
                    s.use_seq = self.seq;
                    s.last_used_ms = now;
                    return .{ .handle = s.handle, .slot = idx };
                }
                // Stesso percorso ma mtime o dimensione cambiati: file riscritto
                // o sostituito — chiudi subito il vecchio handle.
                self.closeSlotLocked(idx);
            }

            // Cache miss: apri il documento. In caso di errore nulla entra in cache.
            const h = try @call(.auto, openFn, open_args);

            // Copia il path su `c_allocator` (indipendente dal CappedAllocator della
            // richiesta). Se fallisce, restituisci un lease non cachato.
            const path_copy = std.heap.c_allocator.dupe(u8, path) catch {
                return .{ .handle = h, .slot = null };
            };

            const dst = self.chooseVictimLocked();
            if (self.slots[dst].occupied) self.closeSlotLocked(dst);

            self.seq +%= 1;
            self.slots[dst] = .{
                .occupied = true,
                .path = path_copy,
                .size = stamp.size,
                .mtime_ns = stamp.mtime_ns,
                .handle = h,
                .last_used_ms = now,
                .use_seq = self.seq,
            };
            self.ensureReaperLocked();
            return .{ .handle = h, .slot = dst };
        }

        /// Da chiamare prima di `unlock()` al termine di un uso riuscito: aggiorna
        /// il timestamp di ultimo utilizzo (o chiude l'handle se non cachato).
        pub fn releaseLeaseLocked(self: *Self, lease: Lease) void {
            if (lease.slot) |idx| {
                if (self.slots[idx].occupied) self.slots[idx].last_used_ms = nowMs();
            } else {
                closeFn(lease.handle);
            }
        }

        /// Da chiamare prima di `unlock()` se il documento ha dato un errore
        /// strutturale (corrotto/illeggibile): impedisce di lasciare un handle
        /// invalido in cache.
        pub fn invalidateLeaseLocked(self: *Self, lease: Lease) void {
            if (lease.slot) |idx| {
                self.closeSlotLocked(idx);
            } else {
                closeFn(lease.handle);
            }
        }

        /// Chiude e rimuove tutti i documenti in cache (es. cambio contenuto nella GUI).
        pub fn clear(self: *Self) void {
            self.lock();
            defer self.unlock();
            for (0..capacity) |i| self.closeSlotLocked(i);
        }

        /// Solo per test: svuota la cache e attende la chiusura pulita del reaper.
        pub fn deinitForTest(self: *Self) void {
            var join_t: ?std.Thread = null;
            self.lock();
            for (0..capacity) |i| self.closeSlotLocked(i);
            self.reaper_stop = true;
            join_t = self.reaper_thread;
            self.reaper_thread = null;
            self.unlock();
            if (join_t) |t| t.join();
        }

        pub fn activeCount(self: *Self) usize {
            self.lock();
            defer self.unlock();
            var n: usize = 0;
            for (&self.slots) |*s| if (s.occupied) {
                n += 1;
            };
            return n;
        }

        fn evictPathLocked(self: *Self, path: []const u8) void {
            for (&self.slots, 0..) |*s, idx| {
                if (s.occupied and std.mem.eql(u8, s.path, path)) {
                    self.closeSlotLocked(idx);
                }
            }
        }

        fn evictExpiredLocked(self: *Self, now: i64, keep_path: ?[]const u8) void {
            for (&self.slots, 0..) |*s, idx| {
                if (!s.occupied) continue;
                if (keep_path) |kp| if (std.mem.eql(u8, s.path, kp)) continue;
                if (now - s.last_used_ms >= self.idle_ms) {
                    self.closeSlotLocked(idx);
                }
            }
        }

        fn closeSlotLocked(self: *Self, idx: usize) void {
            const s = &self.slots[idx];
            if (!s.occupied) return;
            closeFn(s.handle);
            std.heap.c_allocator.free(s.path);
            s.* = .{};
        }

        fn chooseVictimLocked(self: *Self) usize {
            for (&self.slots, 0..) |*s, i| {
                if (!s.occupied) return i;
            }
            var victim: usize = 0;
            var best_seq = self.slots[0].use_seq;
            for (self.slots[1..], 1..) |s, i| {
                if (s.use_seq < best_seq) {
                    best_seq = s.use_seq;
                    victim = i;
                }
            }
            return victim;
        }

        fn ensureReaperLocked(self: *Self) void {
            if (self.reaper_running or self.reaper_stop) return;
            // Se c'è un vecchio handle thread già terminato nei test, lascialo pulito.
            if (self.reaper_thread) |old| {
                old.detach();
                self.reaper_thread = null;
            }
            const t = std.Thread.spawn(.{}, reaperMain, .{self}) catch return;
            self.reaper_running = true;
            if (builtin.is_test) {
                self.reaper_thread = t;
            } else {
                t.detach();
            }
        }

        fn reaperMain(self: *Self) void {
            while (true) {
                self.lock();
                const stop = self.reaper_stop;
                const idle = self.idle_ms;
                const now = nowMs();
                self.evictExpiredLocked(now, null);
                var any = false;
                for (&self.slots) |*s| if (s.occupied) {
                    any = true;
                };
                if (stop or !any) {
                    self.reaper_running = false;
                    self.unlock();
                    return;
                }
                self.unlock();
                const step: u32 = @intCast(std.math.clamp(@divTrunc(idle, 3), 20, 1000));
                sleepMs(step);
            }
        }
    };
}

// ── Test unitari e concorrenza ──────────────────────────────────────────────

const FakeDoc = struct {
    id: u32,
    closed: *std.atomic.Value(bool),
    in_use: *std.atomic.Value(u32),
};

const FakeEnv = struct {
    opens: std.atomic.Value(u32) = .init(0),
    closes: std.atomic.Value(u32) = .init(0),
    uaf_detected: std.atomic.Value(bool) = .init(false),
    fail_open: std.atomic.Value(bool) = .init(false),

    fn open(self: *FakeEnv) !FakeDoc {
        if (self.fail_open.load(.acquire)) return error.PdfOpenFailed;
        const id = self.opens.fetchAdd(1, .acq_rel) + 1;
        const closed = try std.heap.c_allocator.create(std.atomic.Value(bool));
        closed.* = .init(false);
        const in_use = try std.heap.c_allocator.create(std.atomic.Value(u32));
        in_use.* = .init(0);
        return .{ .id = id, .closed = closed, .in_use = in_use };
    }

    var active_env: ?*FakeEnv = null;

    fn close(doc: FakeDoc) void {
        if (doc.in_use.load(.acquire) != 0) {
            if (active_env) |e| e.uaf_detected.store(true, .release);
        }
        doc.closed.store(true, .release);
        if (active_env) |e| _ = e.closes.fetchAdd(1, .acq_rel);
        std.heap.c_allocator.destroy(doc.closed);
        std.heap.c_allocator.destroy(doc.in_use);
    }
};

test "DocCache: hit, LRU a 2 slot, invalidazione su mtime/size/cancellazione ed errori" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    const s1: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1000 };
    const s2: Stamp = .{ .valid = true, .size = 200, .mtime_ns = 2000 };
    const s3: Stamp = .{ .valid = true, .size = 300, .mtime_ns = 3000 };

    // 1) Prima apertura: miss; seconda apertura stesso (path,size,mtime): hit.
    cache.lock();
    const l1 = try cache.acquireLocked("/a.pdf", s1, FakeEnv.open, .{&env});
    const id_a1 = l1.handle.id;
    cache.releaseLeaseLocked(l1);
    const l2 = try cache.acquireLocked("/a.pdf", s1, FakeEnv.open, .{&env});
    try std.testing.expectEqual(id_a1, l2.handle.id);
    cache.releaseLeaseLocked(l2);
    cache.unlock();
    try std.testing.expectEqual(@as(u32, 1), env.opens.load(.acquire));

    // 2) Secondo file + terzo file: LRU chiude il meno usato (/b.pdf dopo ri-uso di /a.pdf).
    cache.lock();
    const lb = try cache.acquireLocked("/b.pdf", s2, FakeEnv.open, .{&env});
    cache.releaseLeaseLocked(lb);
    const la_again = try cache.acquireLocked("/a.pdf", s1, FakeEnv.open, .{&env});
    try std.testing.expectEqual(id_a1, la_again.handle.id);
    cache.releaseLeaseLocked(la_again);
    const lc = try cache.acquireLocked("/c.pdf", s3, FakeEnv.open, .{&env});
    cache.releaseLeaseLocked(lc);
    cache.unlock();
    try std.testing.expectEqual(@as(u32, 3), env.opens.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.closes.load(.acquire)); // /b.pdf chiuso

    // 3) File riscritto (mtime diverso su /a.pdf): vecchio handle chiuso, nuovo aperto.
    const s1_mod: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1001 };
    cache.lock();
    const la_mod = try cache.acquireLocked("/a.pdf", s1_mod, FakeEnv.open, .{&env});
    try std.testing.expect(la_mod.handle.id != id_a1);
    cache.releaseLeaseLocked(la_mod);
    cache.unlock();
    try std.testing.expectEqual(@as(u32, 2), env.closes.load(.acquire));

    // 4) File cancellato (!stamp.valid): invalida /a.pdf e fallisce senza lasciare slot.
    env.fail_open.store(true, .release);
    cache.lock();
    try std.testing.expectError(error.PdfOpenFailed, cache.acquireLocked("/a.pdf", .{ .valid = false }, FakeEnv.open, .{&env}));
    cache.unlock();
    try std.testing.expectEqual(@as(usize, 1), cache.activeCount()); // resta solo /c.pdf
    env.fail_open.store(false, .release);

    // 5) Errore strutturale durante uso: invalidateLeaseLocked rimuove lo slot.
    cache.lock();
    const lc_err = try cache.acquireLocked("/c.pdf", s3, FakeEnv.open, .{&env});
    cache.invalidateLeaseLocked(lc_err);
    cache.unlock();
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.uaf_detected.load(.acquire));
}

test "DocCache: rilascio automatico dopo inattivita" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close) = .{ .idle_ms = 80, .idle_env_checked = true };
    defer cache.deinitForTest();

    cache.lock();
    const l = try cache.acquireLocked("/idle.pdf", .{ .valid = true, .size = 50, .mtime_ns = 1 }, FakeEnv.open, .{&env});
    cache.releaseLeaseLocked(l);
    cache.unlock();
    try std.testing.expectEqual(@as(usize, 1), cache.activeCount());

    // Attendi il reaper (fino a 1 s per reggere macchine lente).
    var tries: usize = 0;
    while (tries < 40 and cache.activeCount() > 0) : (tries += 1) {
        sleepMs(25);
    }
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expectEqual(@as(u32, 1), env.closes.load(.acquire));
}

test "DocCache: concorrenza multi-thread e multi-file senza use-after-close" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close) = .{ .idle_ms = 500, .idle_env_checked = true };
    defer cache.deinitForTest();

    const paths = [_][]const u8{ "/f0.pdf", "/f1.pdf", "/f2.pdf", "/f3.pdf" };
    const Worker = struct {
        fn run(c: *DocCache(FakeDoc, FakeEnv.close), e: *FakeEnv, tid: usize) void {
            var prng = std.Random.DefaultPrng.init(tid + 100);
            const r = prng.random();
            for (0..80) |iter| {
                const idx = r.intRangeLessThan(usize, 0, paths.len);
                // Ogni tanto simula riscrittura del file cambiando mtime.
                const gen: i128 = @intCast(iter / 25);
                const stamp: Stamp = .{ .valid = true, .size = 1000 + idx, .mtime_ns = 5000 + gen };
                c.lock();
                const lease = c.acquireLocked(paths[idx], stamp, FakeEnv.open, .{e}) catch {
                    c.unlock();
                    continue;
                };
                _ = lease.handle.in_use.fetchAdd(1, .acq_rel);
                // Verifica che nessun altro thread abbia chiuso l'handle mentre è in uso.
                if (lease.handle.closed.load(.acquire)) e.uaf_detected.store(true, .release);
                // Lavoro simulato breve sotto lock (come pageRender).
                var acc: u32 = 0;
                for (0..500) |k| acc +%= @intCast(k ^ lease.handle.id);
                std.mem.doNotOptimizeAway(&acc);
                _ = lease.handle.in_use.fetchSub(1, .acq_rel);
                c.releaseLeaseLocked(lease);
                c.unlock();
            }
        }
    };

    var threads: [6]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &cache, &env, i });
    }
    for (threads) |t| t.join();
    cache.clear();

    try std.testing.expect(!env.uaf_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}
