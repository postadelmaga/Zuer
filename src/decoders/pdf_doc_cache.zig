//! Cache in-process per gli handle di documento PDF aperti (Poppler, CoreGraphics,
//! PDFium), condivisa tra cambio pagina, tier coarse/full, prefetch e miniature.
//!
//! Contratto di sicurezza e concorrenza:
//! - Chiave esatta `(path, size, mtime_ns)` (nessuna collisione hash): se il file
//!   viene riscritto o sostituito cambia `(size, mtime_ns)` e il vecchio slot viene
//!   ritirato subito; se `stat` fallisce (`!stamp.valid`, file cancellato) lo slot
//!   per quel path viene invalidato subito.
//! - Due modalità scelte a comptime (`serialized`):
//!   - `serialized = false` (Poppler, CoreGraphics): il mutex OS protegge SOLO la
//!     tabella degli slot (ricerca, leasing, inserimento, rilascio), MAI apertura,
//!     rendering o chiusura del documento. Uno slot in uso (`in_use = true`) non
//!     viene mai condiviso tra due thread né chiuso da altri: se un secondo thread
//!     chiede lo stesso PDF mentre è in uso, apre un handle privato non in cache e
//!     lo chiude alla fine; se arrivano `clear()`, scadenza o cambio `mtime` mentre
//!     uno slot è in uso, lo slot viene solo marcato `retired = true` e lo chiude
//!     chi rilascia il lease (fuori dal mutex).
//!   - `serialized = true` (PDFium, libreria non thread-safe): il mutex OS copre
//!     ricerca, apertura, intero utilizzo e chiusura degli handle.
//! - Capacità 2 slot LRU: regge il PDF aperto + un secondo PDF (prefetch/miniatura)
//!   senza rimbalzi continui e senza accumulare RAM.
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
        extern "kernel32" fn TryAcquireSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) u8;
        extern "kernel32" fn ReleaseSRWLockExclusive(lock: *SRWLOCK) callconv(.winapi) void;
    } else struct {};

    pub fn lock(self: *OsMutex) void {
        if (comptime builtin.os.tag == .windows) {
            win.AcquireSRWLockExclusive(&self.inner);
        } else {
            _ = std.c.pthread_mutex_lock(&self.inner);
        }
    }

    pub fn tryLock(self: *OsMutex) bool {
        if (comptime builtin.os.tag == .windows) {
            return win.TryAcquireSRWLockExclusive(&self.inner) != 0;
        } else {
            return std.c.pthread_mutex_trylock(&self.inner) == .SUCCESS;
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

/// Condition variable nativa OS accoppiata a `OsMutex` (usabile nei plugin
/// dinamici senza `std.Io`). Permette attesa a scadenza con sveglia immediata
/// al `clear()` prima del `dlclose` del plugin.
const OsCond = struct {
    inner: if (builtin.os.tag == .windows) CONDITION_VARIABLE else std.c.pthread_cond_t = .{},

    const CONDITION_VARIABLE = extern struct { ptr: ?*anyopaque = null };
    const win = if (builtin.os.tag == .windows) struct {
        extern "kernel32" fn SleepConditionVariableSRW(
            cond: *CONDITION_VARIABLE,
            lock: *OsMutex.SRWLOCK,
            timeout_ms: u32,
            flags: u32,
        ) callconv(.winapi) c_int;
        extern "kernel32" fn WakeAllConditionVariable(cond: *CONDITION_VARIABLE) callconv(.winapi) void;
    } else struct {};

    fn broadcast(self: *OsCond) void {
        if (comptime builtin.os.tag == .windows) {
            win.WakeAllConditionVariable(&self.inner);
        } else {
            _ = std.c.pthread_cond_broadcast(&self.inner);
        }
    }

    fn timedWait(self: *OsCond, mutex: *OsMutex, timeout_ms: u32) void {
        if (comptime builtin.os.tag == .windows) {
            _ = win.SleepConditionVariableSRW(&self.inner, &mutex.inner, timeout_ms, 0);
        } else {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
            const add_ns: u64 = @as(u64, timeout_ms) * 1_000_000;
            const total_ns: u64 = @as(u64, @intCast(ts.nsec)) + add_ns;
            ts.sec += @intCast(total_ns / 1_000_000_000);
            ts.nsec = @intCast(total_ns % 1_000_000_000);
            _ = std.c.pthread_cond_timedwait(&self.inner, &mutex.inner, &ts);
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

pub fn DocCache(comptime Handle: type, comptime closeFn: fn (Handle) void, comptime serialized: bool) type {
    return struct {
        const Self = @This();
        pub const capacity = 2;

        const Slot = struct {
            occupied: bool = false,
            in_use: bool = false,
            /// Marcato quando `clear()`, scadenza o cambio `mtime`/cancellazione
            /// colpiscono uno slot attualmente in uso: non viene chiuso subito, ma
            /// da chi rilascia il lease (zero chiusure anticipate o doppie).
            retired: bool = false,
            gen: u64 = 0,
            path: []u8 = &.{},
            size: u64 = 0,
            mtime_ns: i128 = 0,
            handle: Handle = undefined,
            last_used_ms: i64 = 0,
            use_seq: u64 = 0,
        };

        pub const Lease = struct {
            handle: Handle,
            /// Indice dello slot in cache, oppure `null` se l'handle è privato
            /// (non cachato: es. documento già in uso da un altro thread, tutti
            /// gli slot occupati in uso, file non stat-abile o OOM su path).
            slot: ?usize,
            gen: u64 = 0,
        };

        const CloseList = struct {
            items: [capacity]Handle = undefined,
            len: usize = 0,

            fn push(self: *CloseList, h: Handle) void {
                self.items[self.len] = h;
                self.len += 1;
            }

            fn closeAll(self: *const CloseList) void {
                for (self.items[0..self.len]) |h| closeFn(h);
            }
        };

        mutex: OsMutex = .{},
        cond: OsCond = .{},
        /// Serializza spawn e join del reaper: sempre acquisito FUORI da `mutex`
        /// (ordine fisso `reaper_join_mutex` → `mutex`), così `join()` avviene
        /// sempre fuori da `mutex` e due `clear()` concorrenti attendono entrambe
        /// l'uscita effettiva del thread prima che il chiamante possa fare `dlclose`.
        reaper_join_mutex: OsMutex = .{},
        slots: [capacity]Slot = @splat(.{}),
        seq: u64 = 0,
        next_gen: u64 = 0,
        clear_epoch: u64 = 0,
        idle_ms: i64 = default_idle_ms,
        idle_env_checked: bool = false,
        reaper_running: bool = false,
        reaper_stop: bool = false,
        reaper_thread: ?std.Thread = null,
        /// Richiesta di svuotamento differito per `serialized == true` (PDFium):
        /// `clearAsync()` la segna senza bloccare il thread finestra; chi rilascia
        /// il mutex (`unlock()`) la esegue subito.
        pending_clear: std.atomic.Value(bool) = .init(false),

        pub fn lock(self: *Self) void {
            self.mutex.lock();
        }

        pub fn unlock(self: *Self) void {
            if (comptime serialized) {
                self.drainPendingClearLocked();
                self.mutex.unlock();
                // Barriera Dekker con `clearAsync`: se `pending_clear` è stato
                // segnato fra `drainPendingClearLocked` e `mutex.unlock`, chiude
                // subito se il mutex è libero (altrimenti lo farà il prossimo holder).
                if (self.pending_clear.load(.seq_cst)) {
                    if (self.mutex.tryLock()) {
                        defer self.mutex.unlock();
                        self.drainPendingClearLocked();
                    }
                }
            } else {
                self.mutex.unlock();
            }
        }

        fn drainPendingClearLocked(self: *Self) void {
            if (!self.pending_clear.swap(false, .seq_cst)) return;
            self.clear_epoch +%= 1;
            var to_close: CloseList = .{};
            for (0..capacity) |i| self.retireOrDetachLocked(i, &to_close);
            to_close.closeAll();
            self.cond.broadcast();
        }

        /// Modalità concorrente (`serialized == false`, Poppler / CoreGraphics):
        /// il mutex protegge SOLO la tabella degli slot. Apertura (`openFn`),
        /// rendering del chiamante e chiusura (`closeFn`) avvengono FUORI lock.
        /// Se il documento è già in uso da un altro thread, apre un handle privato
        /// non in cache (`slot == null`) che verrà chiuso al `releaseLease`.
        pub fn acquire(
            self: *Self,
            path: []const u8,
            stamp: Stamp,
            comptime openFn: anytype,
            open_args: anytype,
        ) !Lease {
            comptime if (serialized) @compileError("usa acquireLocked su DocCache serializzata");

            var to_close: CloseList = .{};
            var hit: ?Lease = null;
            var need_private = false;
            var epoch: u64 = 0;

            {
                self.lock();
                defer self.unlock();
                if (!self.idle_env_checked) {
                    self.idle_env_checked = true;
                    self.idle_ms = configuredIdleMs(self.idle_ms);
                }
                epoch = self.clear_epoch;
                const now = nowMs();
                self.evictExpiredLocked(now, path, &to_close);

                if (!stamp.valid) {
                    self.evictPathLocked(path, &to_close);
                    need_private = true;
                } else {
                    for (&self.slots, 0..) |*s, idx| {
                        if (!s.occupied or s.retired) continue;
                        if (!std.mem.eql(u8, s.path, path)) continue;
                        if (s.size == stamp.size and s.mtime_ns == stamp.mtime_ns) {
                            if (!s.in_use) {
                                self.seq +%= 1;
                                s.in_use = true;
                                s.use_seq = self.seq;
                                s.last_used_ms = now;
                                hit = .{ .handle = s.handle, .slot = idx, .gen = s.gen };
                            } else {
                                // Già in uso da un altro thread: mai due thread
                                // sullo stesso handle → apriamo un handle privato.
                                need_private = true;
                            }
                            break;
                        }
                        // Stesso percorso ma mtime/size cambiati: se in uso lo
                        // marchiamo `retired`, altrimenti lo chiudiamo fuori lock.
                        self.retireOrDetachLocked(idx, &to_close);
                    }
                }
            }
            to_close.closeAll();

            if (hit) |l| return l;

            // Apertura FUORI dal mutex.
            const h = try @call(.auto, openFn, open_args);
            if (need_private) return .{ .handle = h, .slot = null, .gen = 0 };

            const path_copy = std.heap.c_allocator.dupe(u8, path) catch {
                return .{ .handle = h, .slot = null, .gen = 0 };
            };

            var evicted: CloseList = .{};
            var installed: ?Lease = null;
            {
                self.lock();
                defer self.unlock();
                if (self.clear_epoch == epoch) {
                    // Se un altro thread ha appena inserito la stessa chiave,
                    // evitiamo duplicati in tabella tenendo questo handle privato.
                    var dup = false;
                    for (&self.slots) |*s| {
                        if (s.occupied and !s.retired and
                            std.mem.eql(u8, s.path, path) and
                            s.size == stamp.size and s.mtime_ns == stamp.mtime_ns)
                        {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        if (self.chooseVictimLocked()) |dst| {
                            if (self.slots[dst].occupied) {
                                evicted.push(self.slots[dst].handle);
                                std.heap.c_allocator.free(self.slots[dst].path);
                            }
                            self.seq +%= 1;
                            self.next_gen +%= 1;
                            const gen = self.next_gen;
                            self.slots[dst] = .{
                                .occupied = true,
                                .in_use = true,
                                .retired = false,
                                .gen = gen,
                                .path = path_copy,
                                .size = stamp.size,
                                .mtime_ns = stamp.mtime_ns,
                                .handle = h,
                                .last_used_ms = nowMs(),
                                .use_seq = self.seq,
                            };
                            installed = .{ .handle = h, .slot = dst, .gen = gen };
                        }
                    }
                }
            }
            evicted.closeAll();

            if (installed) |l| {
                self.ensureReaper();
                return l;
            }
            std.heap.c_allocator.free(path_copy);
            return .{ .handle = h, .slot = null, .gen = 0 };
        }

        /// Rilascia un lease ottenuto da `acquire` (modalità concorrente):
        /// aggiorna lo stato sotto breve mutex e chiude l'handle FUORI lock se
        /// privato o se lo slot è stato marcato `retired` durante l'uso.
        pub fn releaseLease(self: *Self, lease: Lease) void {
            comptime if (serialized) @compileError("usa releaseLeaseLocked su DocCache serializzata");
            self.finishLeaseConcurrent(lease, false);
        }

        /// Invalida un lease ottenuto da `acquire` dopo un errore strutturale:
        /// rimuove lo slot dalla tabella e chiude l'handle FUORI lock.
        pub fn invalidateLease(self: *Self, lease: Lease) void {
            comptime if (serialized) @compileError("usa invalidateLeaseLocked su DocCache serializzata");
            self.finishLeaseConcurrent(lease, true);
        }

        fn finishLeaseConcurrent(self: *Self, lease: Lease, force_close: bool) void {
            const idx = lease.slot orelse {
                closeFn(lease.handle);
                return;
            };
            var close_handle: ?Handle = null;
            {
                self.lock();
                defer self.unlock();
                const s = &self.slots[idx];
                if (s.occupied and s.gen == lease.gen) {
                    s.in_use = false;
                    if (force_close or s.retired) {
                        close_handle = s.handle;
                        std.heap.c_allocator.free(s.path);
                        s.* = .{};
                    } else {
                        s.last_used_ms = nowMs();
                    }
                }
            }
            if (close_handle) |h| closeFn(h);
        }

        /// Modalità serializzata (`serialized == true`, PDFium): da chiamare con
        /// `self.lock()` già acquisito e mantenuto per l'intero uso dell'handle.
        pub fn acquireLocked(
            self: *Self,
            path: []const u8,
            stamp: Stamp,
            comptime openFn: anytype,
            open_args: anytype,
        ) !Lease {
            comptime if (!serialized) @compileError("usa acquire su DocCache concorrente");
            if (!self.idle_env_checked) {
                self.idle_env_checked = true;
                self.idle_ms = configuredIdleMs(self.idle_ms);
            }
            const now = nowMs();
            var to_close: CloseList = .{};
            self.evictExpiredLocked(now, path, &to_close);
            to_close.closeAll();
            to_close.len = 0;

            if (!stamp.valid) {
                self.evictPathLocked(path, &to_close);
                to_close.closeAll();
                const h = try @call(.auto, openFn, open_args);
                return .{ .handle = h, .slot = null, .gen = 0 };
            }

            for (&self.slots, 0..) |*s, idx| {
                if (!s.occupied or s.retired) continue;
                if (!std.mem.eql(u8, s.path, path)) continue;
                if (s.size == stamp.size and s.mtime_ns == stamp.mtime_ns) {
                    self.seq +%= 1;
                    s.in_use = true;
                    s.use_seq = self.seq;
                    s.last_used_ms = now;
                    return .{ .handle = s.handle, .slot = idx, .gen = s.gen };
                }
                self.retireOrDetachLocked(idx, &to_close);
            }
            to_close.closeAll();

            const h = try @call(.auto, openFn, open_args);
            const path_copy = std.heap.c_allocator.dupe(u8, path) catch {
                return .{ .handle = h, .slot = null, .gen = 0 };
            };

            const dst = self.chooseVictimLocked() orelse {
                std.heap.c_allocator.free(path_copy);
                return .{ .handle = h, .slot = null, .gen = 0 };
            };
            if (self.slots[dst].occupied) {
                closeFn(self.slots[dst].handle);
                std.heap.c_allocator.free(self.slots[dst].path);
            }

            self.seq +%= 1;
            self.next_gen +%= 1;
            const gen = self.next_gen;
            self.slots[dst] = .{
                .occupied = true,
                .in_use = true,
                .retired = false,
                .gen = gen,
                .path = path_copy,
                .size = stamp.size,
                .mtime_ns = stamp.mtime_ns,
                .handle = h,
                .last_used_ms = now,
                .use_seq = self.seq,
            };
            return .{ .handle = h, .slot = dst, .gen = gen };
        }

        pub fn releaseLeaseLocked(self: *Self, lease: Lease) void {
            comptime if (!serialized) @compileError("usa releaseLease su DocCache concorrente");
            if (lease.slot) |idx| {
                const s = &self.slots[idx];
                if (s.occupied and s.gen == lease.gen) {
                    s.in_use = false;
                    if (s.retired) {
                        closeFn(s.handle);
                        std.heap.c_allocator.free(s.path);
                        s.* = .{};
                    } else {
                        s.last_used_ms = nowMs();
                    }
                }
            } else {
                closeFn(lease.handle);
            }
        }

        pub fn invalidateLeaseLocked(self: *Self, lease: Lease) void {
            comptime if (!serialized) @compileError("usa invalidateLease su DocCache concorrente");
            if (lease.slot) |idx| {
                const s = &self.slots[idx];
                if (s.occupied and s.gen == lease.gen) {
                    closeFn(s.handle);
                    std.heap.c_allocator.free(s.path);
                    s.* = .{};
                }
            } else {
                closeFn(lease.handle);
            }
        }

        /// Rilascio non bloccante (navigazione dalla GUI):
        /// - Su `serialized == true` (PDFium): segna `pending_clear` e prova
        ///   `tryLock`; se un rendering pesante detiene il mutex torna subito senza
        ///   fermare la finestra, e lo svuotamento avviene al rilascio del mutex.
        /// - Su `serialized == false` (Poppler / CoreGraphics): prende il breve
        ///   lock sulla sola tabella slot, chiude gli slot liberi fuori lock, marca
        ///   `retired` quelli in uso e sveglia il reaper senza `join()`.
        pub fn clearAsync(self: *Self) void {
            if (comptime serialized) {
                self.pending_clear.store(true, .seq_cst);
                if (self.mutex.tryLock()) {
                    defer self.mutex.unlock();
                    self.drainPendingClearLocked();
                }
                return;
            }
            var to_close: CloseList = .{};
            self.lock();
            self.clear_epoch +%= 1;
            for (0..capacity) |i| self.retireOrDetachLocked(i, &to_close);
            self.cond.broadcast();
            self.unlock();
            to_close.closeAll();
        }

        /// Chiude tutti gli slot non in uso, marca `retired` quelli attualmente
        /// in uso, ferma immediatamente il thread reaper (via condition variable)
        /// e lo attende fuori da `mutex` così il chiamante può fare `dlclose` in
        /// sicurezza. Alla fine azzera `reaper_stop` così la cache può ripartire
        /// (es. cambio contenuto nella GUI o rientro nello stesso processo Android).
        pub fn clear(self: *Self) void {
            self.reaper_join_mutex.lock();
            defer self.reaper_join_mutex.unlock();

            var to_close: CloseList = .{};
            var join_t: ?std.Thread = null;
            self.lock();
            self.pending_clear.store(false, .seq_cst);
            self.clear_epoch +%= 1;
            for (0..capacity) |i| self.retireOrDetachLocked(i, &to_close);
            self.reaper_stop = true;
            self.cond.broadcast();
            join_t = self.reaper_thread;
            self.reaper_thread = null;
            if (comptime serialized) {
                to_close.closeAll();
                self.mutex.unlock();
            } else {
                self.unlock();
                to_close.closeAll();
            }
            if (join_t) |t| t.join();
            self.lock();
            self.reaper_stop = false;
            self.mutex.unlock();
        }

        /// Solo per test: sinonimo di `clear()` (ferma e joina sempre il reaper).
        pub fn deinitForTest(self: *Self) void {
            self.clear();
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

        fn retireOrDetachLocked(self: *Self, idx: usize, to_close: *CloseList) void {
            const s = &self.slots[idx];
            if (!s.occupied) return;
            if (s.in_use) {
                s.retired = true;
                return;
            }
            to_close.push(s.handle);
            std.heap.c_allocator.free(s.path);
            s.* = .{};
        }

        fn evictPathLocked(self: *Self, path: []const u8, to_close: *CloseList) void {
            for (&self.slots, 0..) |*s, idx| {
                if (s.occupied and std.mem.eql(u8, s.path, path)) {
                    self.retireOrDetachLocked(idx, to_close);
                }
            }
        }

        fn evictExpiredLocked(self: *Self, now: i64, keep_path: ?[]const u8, to_close: *CloseList) void {
            for (&self.slots, 0..) |*s, idx| {
                if (!s.occupied) continue;
                if (keep_path) |kp| if (!s.retired and std.mem.eql(u8, s.path, kp)) continue;
                if (now - s.last_used_ms >= self.idle_ms) {
                    self.retireOrDetachLocked(idx, to_close);
                }
            }
        }

        /// Sceglie il primo slot vuoto, oppure lo slot LRU fra quelli NON in uso.
        /// Ritorna `null` se tutti gli slot sono attualmente `in_use`.
        fn chooseVictimLocked(self: *Self) ?usize {
            for (&self.slots, 0..) |*s, i| {
                if (!s.occupied) return i;
            }
            var victim: ?usize = null;
            var best_seq: u64 = 0;
            for (self.slots, 0..) |s, i| {
                if (s.in_use) continue;
                if (victim == null or s.use_seq < best_seq) {
                    best_seq = s.use_seq;
                    victim = i;
                }
            }
            return victim;
        }

        fn hasActiveWatchableLocked(self: *const Self) bool {
            for (&self.slots) |*s| {
                if (s.occupied and !s.retired) return true;
            }
            return false;
        }

        /// Avvia il thread reaper (non detached) se ci sono slot attivi da far
        /// scadere. Da chiamare FUORI da `self.mutex`.
        pub fn ensureReaper(self: *Self) void {
            self.reaper_join_mutex.lock();
            defer self.reaper_join_mutex.unlock();

            var old_t: ?std.Thread = null;
            self.lock();
            if (self.reaper_running or self.reaper_stop or !self.hasActiveWatchableLocked()) {
                self.unlock();
                return;
            }
            old_t = self.reaper_thread;
            self.reaper_thread = null;
            self.unlock();

            if (old_t) |t| t.join();

            self.lock();
            defer self.unlock();
            if (self.reaper_running or self.reaper_stop or !self.hasActiveWatchableLocked()) return;
            const t = std.Thread.spawn(.{}, reaperMain, .{self}) catch return;
            self.reaper_thread = t;
            self.reaper_running = true;
        }

        fn reaperMain(self: *Self) void {
            self.lock();
            while (true) {
                if (self.reaper_stop) {
                    self.reaper_running = false;
                    self.unlock();
                    return;
                }
                const idle = self.idle_ms;
                const now = nowMs();
                var to_close: CloseList = .{};
                self.evictExpiredLocked(now, null, &to_close);
                if (to_close.len > 0) {
                    if (comptime serialized) {
                        to_close.closeAll();
                    } else {
                        self.unlock();
                        to_close.closeAll();
                        self.lock();
                        continue;
                    }
                }
                var min_rem: ?i64 = null;
                for (&self.slots) |*s| {
                    if (!s.occupied or s.retired) continue;
                    const elapsed = now - s.last_used_ms;
                    const rem = idle - elapsed;
                    min_rem = if (min_rem) |m| @min(m, rem) else rem;
                }
                const rem_ms = min_rem orelse {
                    self.reaper_running = false;
                    self.unlock();
                    return;
                };
                const wait_ms: u32 = @intCast(std.math.clamp(rem_ms, 10, 60_000));
                self.cond.timedWait(&self.mutex, wait_ms);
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
    concurrent_handle_detected: std.atomic.Value(bool) = .init(false),
    double_close_detected: std.atomic.Value(bool) = .init(false),
    fail_open: std.atomic.Value(bool) = .init(false),
    /// Traccia le chiusure per id (fino a 4096 aperture per test) per intercettare
    /// qualsiasi doppia chiusura.
    closed_by_id: [4096]std.atomic.Value(u32) = @splat(.init(0)),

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
        if (active_env) |e| {
            if (doc.id < e.closed_by_id.len) {
                const prev = e.closed_by_id[doc.id].fetchAdd(1, .acq_rel);
                if (prev != 0) e.double_close_detected.store(true, .release);
            }
            _ = e.closes.fetchAdd(1, .acq_rel);
        }
        doc.closed.store(true, .release);
        std.heap.c_allocator.destroy(doc.closed);
        std.heap.c_allocator.destroy(doc.in_use);
    }
};

test "DocCache (concorrente): hit, LRU a 2 slot, invalidazione su mtime/size/cancellazione ed errori" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, false) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    const s1: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1000 };
    const s2: Stamp = .{ .valid = true, .size = 200, .mtime_ns = 2000 };
    const s3: Stamp = .{ .valid = true, .size = 300, .mtime_ns = 3000 };

    // 1) Prima apertura: miss; seconda apertura stesso (path,size,mtime): hit.
    const l1 = try cache.acquire("/a.pdf", s1, FakeEnv.open, .{&env});
    const id_a1 = l1.handle.id;
    cache.releaseLease(l1);
    const l2 = try cache.acquire("/a.pdf", s1, FakeEnv.open, .{&env});
    try std.testing.expectEqual(id_a1, l2.handle.id);
    cache.releaseLease(l2);
    try std.testing.expectEqual(@as(u32, 1), env.opens.load(.acquire));

    // 2) Secondo file + terzo file: LRU chiude il meno usato (/b.pdf dopo ri-uso di /a.pdf).
    const lb = try cache.acquire("/b.pdf", s2, FakeEnv.open, .{&env});
    cache.releaseLease(lb);
    const la_again = try cache.acquire("/a.pdf", s1, FakeEnv.open, .{&env});
    try std.testing.expectEqual(id_a1, la_again.handle.id);
    cache.releaseLease(la_again);
    const lc = try cache.acquire("/c.pdf", s3, FakeEnv.open, .{&env});
    cache.releaseLease(lc);
    try std.testing.expectEqual(@as(u32, 3), env.opens.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), env.closes.load(.acquire));

    // 3) File riscritto (mtime diverso su /a.pdf): vecchio handle chiuso, nuovo aperto.
    const s1_mod: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1001 };
    const la_mod = try cache.acquire("/a.pdf", s1_mod, FakeEnv.open, .{&env});
    try std.testing.expect(la_mod.handle.id != id_a1);
    cache.releaseLease(la_mod);
    try std.testing.expectEqual(@as(u32, 2), env.closes.load(.acquire));

    // 4) File cancellato (!stamp.valid): invalida /a.pdf e fallisce senza lasciare slot.
    env.fail_open.store(true, .release);
    try std.testing.expectError(error.PdfOpenFailed, cache.acquire("/a.pdf", .{ .valid = false }, FakeEnv.open, .{&env}));
    try std.testing.expectEqual(@as(usize, 1), cache.activeCount());
    env.fail_open.store(false, .release);

    // 5) Errore strutturale durante uso: invalidateLease rimuove lo slot.
    const lc_err = try cache.acquire("/c.pdf", s3, FakeEnv.open, .{&env});
    cache.invalidateLease(lc_err);
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.uaf_detected.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}

test "DocCache (concorrente): due documenti insieme, stesso documento due volte, clear e cambio mtime durante l'uso" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, false) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    const sa: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1000 };
    const sb: Stamp = .{ .valid = true, .size = 200, .mtime_ns = 2000 };
    const sc: Stamp = .{ .valid = true, .size = 300, .mtime_ns = 3000 };

    // A) Due documenti in uso contemporaneamente (entrambi in cache, handle distinti).
    const la = try cache.acquire("/a.pdf", sa, FakeEnv.open, .{&env});
    _ = la.handle.in_use.fetchAdd(1, .acq_rel);
    const lb = try cache.acquire("/b.pdf", sb, FakeEnv.open, .{&env});
    _ = lb.handle.in_use.fetchAdd(1, .acq_rel);
    try std.testing.expect(la.slot != null and lb.slot != null and la.slot.? != lb.slot.?);
    try std.testing.expect(la.handle.id != lb.handle.id);

    // B) Terzo documento mentre entrambi gli slot sono in uso: handle privato, nessuno slot chiuso.
    const lc = try cache.acquire("/c.pdf", sc, FakeEnv.open, .{&env});
    try std.testing.expect(lc.slot == null);
    try std.testing.expectEqual(@as(u32, 0), env.closes.load(.acquire));
    cache.releaseLease(lc);
    try std.testing.expectEqual(@as(u32, 1), env.closes.load(.acquire));

    // C) Stesso documento /a.pdf chiesto una seconda volta mentre la è in uso:
    // ottiene un handle privato distinto (mai due thread sullo stesso handle).
    const la2 = try cache.acquire("/a.pdf", sa, FakeEnv.open, .{&env});
    try std.testing.expect(la2.slot == null);
    try std.testing.expect(la2.handle.id != la.handle.id);
    try std.testing.expect(!la.handle.closed.load(.acquire));
    cache.releaseLease(la2);
    try std.testing.expectEqual(@as(u32, 2), env.closes.load(.acquire));

    // D) Cambio di mtime su /a.pdf durante l'uso di la: marca la retired senza chiuderlo!
    _ = lb.handle.in_use.fetchSub(1, .acq_rel);
    cache.releaseLease(lb); // libera slot di /b.pdf così /a.pdf nuovo può entrare in cache
    const sa_new: Stamp = .{ .valid = true, .size = 100, .mtime_ns = 1001 };
    const la_new = try cache.acquire("/a.pdf", sa_new, FakeEnv.open, .{&env});
    try std.testing.expect(!la.handle.closed.load(.acquire)); // ancora vivo finché la non rilascia
    try std.testing.expect(la_new.handle.id != la.handle.id);
    // Rilascio di la (vecchio mtime, marcato retired): ora viene chiuso!
    const closes_before_la = env.closes.load(.acquire);
    _ = la.handle.in_use.fetchSub(1, .acq_rel);
    cache.releaseLease(la);
    try std.testing.expectEqual(closes_before_la + 1, env.closes.load(.acquire));

    // E) clear() durante l'uso di la_new: marca retired senza chiudere finché non rilascia.
    _ = la_new.handle.in_use.fetchAdd(1, .acq_rel);
    const closes_before_clear = env.closes.load(.acquire);
    cache.clear();
    try std.testing.expectEqual(closes_before_clear, env.closes.load(.acquire));
    try std.testing.expect(!la_new.handle.closed.load(.acquire));
    _ = la_new.handle.in_use.fetchSub(1, .acq_rel);
    cache.releaseLease(la_new);
    try std.testing.expectEqual(closes_before_clear + 1, env.closes.load(.acquire));

    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.uaf_detected.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}

test "DocCache (concorrente): rilascio automatico dopo inattivita" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, false) = .{ .idle_ms = 80, .idle_env_checked = true };
    defer cache.deinitForTest();

    const l = try cache.acquire("/idle.pdf", .{ .valid = true, .size = 50, .mtime_ns = 1 }, FakeEnv.open, .{&env});
    cache.releaseLease(l);
    try std.testing.expectEqual(@as(usize, 1), cache.activeCount());

    var tries: usize = 0;
    while (tries < 40 and cache.activeCount() > 0) : (tries += 1) {
        sleepMs(25);
    }
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expectEqual(@as(u32, 1), env.closes.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
}

test "DocCache (concorrente): multi-thread e multi-file senza condivisione handle o use-after-close" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, false) = .{ .idle_ms = 200, .idle_env_checked = true };
    defer cache.deinitForTest();

    const paths = [_][]const u8{ "/f0.pdf", "/f1.pdf", "/f2.pdf", "/f3.pdf" };
    const Worker = struct {
        fn run(c: *DocCache(FakeDoc, FakeEnv.close, false), e: *FakeEnv, tid: usize) void {
            var prng = std.Random.DefaultPrng.init(tid + 100);
            const r = prng.random();
            for (0..80) |iter| {
                const idx = r.intRangeLessThan(usize, 0, paths.len);
                const gen: i128 = @intCast(iter / 20);
                const stamp: Stamp = .{ .valid = true, .size = 1000 + idx, .mtime_ns = 5000 + gen };
                const lease = c.acquire(paths[idx], stamp, FakeEnv.open, .{e}) catch continue;
                const prev_users = lease.handle.in_use.fetchAdd(1, .acq_rel);
                if (prev_users != 0) e.concurrent_handle_detected.store(true, .release);
                if (lease.handle.closed.load(.acquire)) e.uaf_detected.store(true, .release);
                var acc: u32 = 0;
                for (0..600) |k| acc +%= @intCast(k ^ lease.handle.id);
                std.mem.doNotOptimizeAway(&acc);
                _ = lease.handle.in_use.fetchSub(1, .acq_rel);
                if (iter % 19 == 0) {
                    c.invalidateLease(lease);
                } else {
                    c.releaseLease(lease);
                }
                if (tid == 0 and iter % 15 == 0) c.clear();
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
    try std.testing.expect(!env.concurrent_handle_detected.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}

test "DocCache (serializzata PDFium): hit, invalidazione e clear sotto lock globale" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, true) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    const s1: Stamp = .{ .valid = true, .size = 123, .mtime_ns = 999 };
    cache.lock();
    const l1 = try cache.acquireLocked("/win.pdf", s1, FakeEnv.open, .{&env});
    const id1 = l1.handle.id;
    cache.releaseLeaseLocked(l1);
    const l2 = try cache.acquireLocked("/win.pdf", s1, FakeEnv.open, .{&env});
    try std.testing.expectEqual(id1, l2.handle.id);
    cache.invalidateLeaseLocked(l2);
    cache.unlock();

    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}

test "DocCache: clear ferma e joina subito il reaper e la cache riparte dopo la chiusura" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, false) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    // 1) Con idle_ms = 60 s, clear() deve svegliare il reaper via condvar e
    // tornare subito (ben sotto 1 s), senza lasciare thread vivi.
    const l1 = try cache.acquire("/a.pdf", .{ .valid = true, .size = 10, .mtime_ns = 1 }, FakeEnv.open, .{&env});
    cache.releaseLease(l1);
    const t0 = nowMs();
    cache.clear();
    const dt = nowMs() - t0;
    try std.testing.expect(dt < 500);
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!cache.reaper_running);
    try std.testing.expect(cache.reaper_thread == null);

    // 2) Riapertura dopo clear() (es. rientro Android o nuovo PDF in GUI):
    // il reaper deve ripartire e far scadere lo slot dopo idle_ms.
    cache.idle_ms = 60;
    const l2 = try cache.acquire("/b.pdf", .{ .valid = true, .size = 20, .mtime_ns = 2 }, FakeEnv.open, .{&env});
    cache.releaseLease(l2);
    try std.testing.expectEqual(@as(usize, 1), cache.activeCount());
    var tries: usize = 0;
    while (tries < 40 and cache.activeCount() > 0) : (tries += 1) {
        sleepMs(25);
    }
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}

test "DocCache (serializzata PDFium): clearAsync non blocca durante rendering lento, clear() attende davvero" {
    var env: FakeEnv = .{};
    FakeEnv.active_env = &env;
    defer FakeEnv.active_env = null;

    var cache: DocCache(FakeDoc, FakeEnv.close, true) = .{ .idle_ms = 60_000, .idle_env_checked = true };
    defer cache.deinitForTest();

    const s1: Stamp = .{ .valid = true, .size = 42, .mtime_ns = 100 };

    // 1) Worker tiene il mutex globale per 250 ms simulando un rendering PDFium lento.
    var started: std.atomic.Value(bool) = .init(false);
    const SlowWorker = struct {
        fn run(c: *DocCache(FakeDoc, FakeEnv.close, true), e: *FakeEnv, st: *std.atomic.Value(bool), dur_ms: u32) void {
            defer c.ensureReaper();
            c.lock();
            defer c.unlock();
            const lease = c.acquireLocked("/slow.pdf", s1, FakeEnv.open, .{e}) catch return;
            _ = lease.handle.in_use.fetchAdd(1, .acq_rel);
            st.store(true, .release);
            sleepMs(dur_ms);
            if (lease.handle.closed.load(.acquire)) e.uaf_detected.store(true, .release);
            _ = lease.handle.in_use.fetchSub(1, .acq_rel);
            c.releaseLeaseLocked(lease);
        }
    };

    const t1 = try std.Thread.spawn(.{}, SlowWorker.run, .{ &cache, &env, &started, 250 });
    while (!started.load(.acquire)) sleepMs(5);

    // clearAsync() dal "thread finestra" deve tornare subito (< 80 ms), senza attendere i 250 ms.
    const t0 = nowMs();
    cache.clearAsync();
    const dt_async = nowMs() - t0;
    try std.testing.expect(dt_async < 80);

    // Al termine del worker, unlock() esegue il clear pendente e chiude lo slot.
    t1.join();
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!env.uaf_detected.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));

    // 2) clear() bloccante (prima del dlclose) deve invece attendere davvero la fine del worker.
    started.store(false, .release);
    const t2 = try std.Thread.spawn(.{}, SlowWorker.run, .{ &cache, &env, &started, 150 });
    while (!started.load(.acquire)) sleepMs(5);

    const t_blk = nowMs();
    cache.clear();
    const dt_sync = nowMs() - t_blk;
    t2.join();
    try std.testing.expect(dt_sync >= 100);
    try std.testing.expectEqual(@as(usize, 0), cache.activeCount());
    try std.testing.expect(!cache.reaper_running);
    try std.testing.expect(cache.reaper_thread == null);
    try std.testing.expect(!env.uaf_detected.load(.acquire));
    try std.testing.expect(!env.double_close_detected.load(.acquire));
    try std.testing.expectEqual(env.opens.load(.acquire), env.closes.load(.acquire));
}
