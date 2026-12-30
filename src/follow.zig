//! Sorveglianza asincrona di file di log per la modalità `-f` / `--follow` (#82).
//!
//! Gira su un thread dedicato (fuori da `shared.mutex` e senza occupare slot
//! dello scheduler):
//! - su Linux usa `inotify` (su file e cartella padre per cogliere le rotazioni
//!   per rinomina tipo `logrotate`) + `eventfd` per risvegli immediati su cambio
//!   file/chiusura, con timeout periodico da 1 s come rete di sicurezza per
//!   filesystem di rete (NFS/SMB/FUSE);
//! - su macOS e Windows usa un controllo periodico (250 ms) sullo stesso thread.
//!
//! Riconosce la rotazione tramite identità del file (`stat.inode`) oltre che per
//! troncamento (`size < offset`), legge i byte nuovi fuori da qualsiasi lock della
//! GUI e consegna un evento coalescito (`.append` o `.reset`) che il render worker
//! installa in `Shared` in pochi microsecondi.
//!
//! Il testo mostrato passa da `text_sanitize` (come nel decoder), quindi la sua
//! lunghezza NON è una posizione nel file: `rawOffsetFor` ricava da dove riprendere,
//! e in caso di dubbio si ricarica tutto (`Tracker.reload`).
//!
//! Politica sul tetto di memoria (`defaultMaxSize` / `ZUER_MAX_MB`): se il file
//! supera il limite, si conserva la seconda metà del budget allineata al primo
//! `\n` (così non si spezzano né righe né caratteri UTF-8) e si segnala il taglio
//! in testa tramite il badge «incompleto».

const std = @import("std");
const builtin = @import("builtin");
const text_sanitize = @import("text_sanitize.zig");

const is_linux = builtin.os.tag == .linux;
const fallback_poll_ms: i32 = 1000;
const non_linux_poll_ms: u64 = 250;

pub const Event = union(enum) {
    none,
    append: struct {
        seq: u32,
        data: []u8,
    },
    reset: struct {
        seq: u32,
        data: []u8,
        /// Vero se il file ruotato superava da solo il tetto di memoria ed è
        /// stato tenuto solo dalla coda in poi.
        truncated_head: bool,
    },

    pub fn deinit(self: *Event, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .none => {},
            .append => |a| gpa.free(a.data),
            .reset => |r| gpa.free(r.data),
        }
        self.* = .none;
    }
};

/// Esito puro del confronto fra stato precedente e stato attuale di un file.
pub const ChangeKind = enum {
    unchanged,
    append,
    rotated,
    truncated,
};

/// Decide come trattare il file aperto rispetto all'identità e all'offset noti.
/// Funzione pura per i test unitari.
pub fn classifyChange(
    prev_inode: ?std.Io.File.INode,
    prev_off: u64,
    cur_inode: std.Io.File.INode,
    cur_size: u64,
    watch_replaced: bool,
) ChangeKind {
    if (prev_inode) |pi| {
        if (pi != cur_inode or watch_replaced) return .rotated;
    }
    if (cur_size < prev_off) return .truncated;
    if (cur_size > prev_off) return .append;
    return .unchanged;
}

/// Avanza `start` dentro `slice` fino al primo byte che non è una continuazione
/// UTF-8 (`0b10xxxxxx`), evitando di tagliare un codepoint a metà.
fn alignUtf8Boundary(slice: []const u8, start: usize) usize {
    var i = start;
    while (i < slice.len and (slice[i] & 0xC0) == 0x80) : (i += 1) {}
    return i;
}

/// Allinea in avanti un taglio in testa: cerca il primo `\n` dentro `buf` e
/// riparte dal byte successivo (così la prima riga visibile è sempre intera).
/// Se non c'è alcun `\n`, allinea almeno al confine UTF-8.
pub fn trimHeadOffset(buf: []const u8) usize {
    if (std.mem.indexOfScalar(u8, buf, '\n')) |nl| {
        return nl + 1;
    }
    return alignUtf8Boundary(buf, 0);
}

/// Costruisce un buffer nuovo quando `existing.len + added.len > max_bytes`:
/// tiene al più la metà più recente di `max_bytes` (o meno se allineata al `\n`),
/// senza mai spezzare una riga o una sequenza UTF-8.
pub fn trimHeadForCap(gpa: std.mem.Allocator, existing: []const u8, added: []const u8, max_bytes: usize) ![]u8 {
    const cap = @max(max_bytes, 1);
    const keep_target = @max(cap / 2, 1);
    const total = existing.len + added.len;
    const drop = if (total > keep_target) total - keep_target else 0;

    // Estrai la finestra di coda lunga `total - drop` (<= keep_target <= max_bytes).
    const raw_len = total - drop;
    const tmp = try gpa.alloc(u8, raw_len);
    errdefer gpa.free(tmp);
    if (drop < existing.len) {
        const from_ex = existing[drop..];
        @memcpy(tmp[0..from_ex.len], from_ex);
        @memcpy(tmp[from_ex.len..], added);
    } else {
        const add_off = drop - existing.len;
        @memcpy(tmp, added[add_off..]);
    }

    if (drop == 0) return tmp;
    const cut = trimHeadOffset(tmp);
    if (cut == 0) return tmp;
    const kept_len = tmp.len - cut;
    const out = try gpa.alloc(u8, kept_len);
    @memcpy(out, tmp[cut..]);
    gpa.free(tmp);
    return out;
}

/// Controller del thread di follow posseduto da `GuiAppState`.
/// Ordine di lock: `Watcher.mutex` è completamente disgiunto da `shared.mutex`
/// (nessuno prende l'uno tenendo l'altro).
pub const Watcher = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    io_ptr: ?std.Io = null,
    gpa_opt: ?std.mem.Allocator = null,
    stop: bool = false,

    // Bersaglio corrente (posseduto da Watcher sotto `mutex`).
    target_path: ?[]u8 = null,
    target_seq: u32 = 0,
    target_shown_len: u64 = 0,
    target_reload: bool = false,
    target_max_bytes: usize = 128 * 1024 * 1024,
    target_gen: u64 = 0,

    // Evento pronto per il render worker (posseduto da Watcher sotto `mutex`).
    pending: Event = .none,
    has_event: std.atomic.Value(bool) = .init(false),

    // Linux: eventfd per svegliare subito `poll` su cambio bersaglio o stop.
    wake_fd: i32 = -1,

    pub fn hasPending(self: *const Watcher) bool {
        return self.has_event.load(.acquire);
    }

    pub fn takeEvent(self: *Watcher, io: std.Io) Event {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const ev = self.pending;
        self.pending = .none;
        self.has_event.store(false, .release);
        return ev;
    }

    /// Imposta o aggiorna il file da sorvegliare (idempotente su stesso
    /// `(path, seq)`). `shown_len` è la lunghezza del testo già mostrato; con
    /// `reload` si riparte dal contenuto intero (qualcosa è andato perso). Avvia il
    /// thread dedicato al primo utilizzo.
    pub fn setTarget(
        self: *Watcher,
        io: std.Io,
        gpa: std.mem.Allocator,
        path: []const u8,
        seq: u32,
        shown_len: u64,
        max_bytes: usize,
        reload: bool,
    ) void {
        if (path.len == 0) {
            self.clearTarget(io, gpa);
            return;
        }
        self.mutex.lockUncancelable(io);
        if (self.stop) {
            self.mutex.unlock(io);
            return;
        }
        if (self.target_seq == seq and !reload) {
            if (self.target_path) |cur| {
                if (std.mem.eql(u8, cur, path)) {
                    self.mutex.unlock(io);
                    return;
                }
            }
        }
        const dup = gpa.dupe(u8, path) catch {
            self.mutex.unlock(io);
            return;
        };
        if (self.target_path) |old| gpa.free(old);
        self.target_path = dup;
        self.target_seq = seq;
        self.target_shown_len = shown_len;
        self.target_reload = reload;
        self.target_max_bytes = @max(max_bytes, 4096);
        self.target_gen +%= 1;
        self.pending.deinit(gpa);
        self.has_event.store(false, .release);
        self.io_ptr = io;
        self.gpa_opt = gpa;
        if (self.thread == null) {
            if (comptime is_linux) {
                if (self.wake_fd < 0) self.wake_fd = openEventFd();
            }
            self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch null;
        }
        const wfd = self.wake_fd;
        self.mutex.unlock(io);
        signalWake(self, io, wfd);
    }

    /// Sospende la sorveglianza (es. durante un caricamento o su contenuti non
    /// testuali): il thread resta fermo a 0% CPU finché non arriva un nuovo file.
    pub fn clearTarget(self: *Watcher, io: std.Io, gpa: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        if (self.target_path == null and self.pending == .none) {
            self.mutex.unlock(io);
            return;
        }
        if (self.target_path) |old| {
            gpa.free(old);
            self.target_path = null;
        }
        self.target_seq = 0;
        self.target_gen +%= 1;
        self.pending.deinit(gpa);
        self.has_event.store(false, .release);
        const wfd = self.wake_fd;
        self.mutex.unlock(io);
        signalWake(self, io, wfd);
    }

    pub fn deinit(self: *Watcher, io: std.Io, gpa: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        self.stop = true;
        const th = self.thread;
        self.thread = null;
        const wfd = self.wake_fd;
        self.mutex.unlock(io);
        signalWake(self, io, wfd);
        if (th) |t| t.join();
        if (self.target_path) |old| {
            gpa.free(old);
            self.target_path = null;
        }
        self.pending.deinit(gpa);
        self.has_event.store(false, .release);
        if (comptime is_linux) {
            if (self.wake_fd >= 0) {
                _ = std.os.linux.close(self.wake_fd);
                self.wake_fd = -1;
            }
        }
    }
};

fn signalWake(self: *Watcher, io: std.Io, wake_fd: i32) void {
    if (comptime is_linux) {
        if (wake_fd >= 0) {
            var one: u64 = 1;
            _ = std.os.linux.write(wake_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            return;
        }
    }
    self.cond.signal(io);
}

fn openEventFd() i32 {
    if (comptime !is_linux) return -1;
    const linux = std.os.linux;
    const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

const LinuxWatches = struct {
    inotify_fd: i32 = -1,
    dir_wd: i32 = -1,
    file_wd: i32 = -1,

    fn init() LinuxWatches {
        if (comptime !is_linux) return .{};
        const linux = std.os.linux;
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return .{};
        return .{ .inotify_fd = @intCast(rc) };
    }

    fn deinit(self: *LinuxWatches) void {
        if (comptime !is_linux) return;
        if (self.inotify_fd >= 0) {
            _ = std.os.linux.close(self.inotify_fd);
            self.inotify_fd = -1;
            self.dir_wd = -1;
            self.file_wd = -1;
        }
    }

    fn clearWatches(self: *LinuxWatches) void {
        if (comptime !is_linux) return;
        if (self.inotify_fd < 0) return;
        if (self.file_wd >= 0) {
            _ = std.os.linux.inotify_rm_watch(self.inotify_fd, self.file_wd);
            self.file_wd = -1;
        }
        if (self.dir_wd >= 0) {
            _ = std.os.linux.inotify_rm_watch(self.inotify_fd, self.dir_wd);
            self.dir_wd = -1;
        }
    }

    fn attach(self: *LinuxWatches, gpa: std.mem.Allocator, path: []const u8) void {
        if (comptime !is_linux) return;
        if (self.inotify_fd < 0) return;
        self.clearWatches();
        const linux = std.os.linux;
        const dir_slice = std.fs.path.dirname(path) orelse ".";
        if (gpa.dupeSentinel(u8, dir_slice, 0)) |dir_z| {
            defer gpa.free(dir_z);
            const rc = linux.inotify_add_watch(
                self.inotify_fd,
                dir_z.ptr,
                linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.DELETE,
            );
            if (linux.errno(rc) == .SUCCESS) self.dir_wd = @intCast(rc);
        } else |_| {}
        self.attachFile(gpa, path);
    }

    fn attachFile(self: *LinuxWatches, gpa: std.mem.Allocator, path: []const u8) void {
        if (comptime !is_linux) return;
        if (self.inotify_fd < 0) return;
        const linux = std.os.linux;
        if (self.file_wd >= 0) {
            _ = linux.inotify_rm_watch(self.inotify_fd, self.file_wd);
            self.file_wd = -1;
        }
        if (gpa.dupeSentinel(u8, path, 0)) |path_z| {
            defer gpa.free(path_z);
            const rc = linux.inotify_add_watch(
                self.inotify_fd,
                path_z.ptr,
                linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.MOVE_SELF | linux.IN.DELETE_SELF,
            );
            if (linux.errno(rc) == .SUCCESS) self.file_wd = @intCast(rc);
        } else |_| {}
    }

    /// Drena tutti gli eventi inotify pendenti; ritorna true se il watch del
    /// file è stato spostato, cancellato o invalidato (segno di rotazione).
    fn drain(self: *LinuxWatches) bool {
        if (comptime !is_linux) return false;
        if (self.inotify_fd < 0) return false;
        const linux = std.os.linux;
        var replaced = false;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const rc = linux.read(self.inotify_fd, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS) break;
            if (rc == 0) break;
            var pos: usize = 0;
            while (pos + @sizeOf(linux.inotify_event) <= rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[pos]));
                const step = @sizeOf(linux.inotify_event) + ev.len;
                if (pos + step > rc) break;
                if (ev.wd == self.file_wd) {
                    if ((ev.mask & (linux.IN.MOVE_SELF | linux.IN.DELETE_SELF | linux.IN.IGNORED)) != 0) {
                        replaced = true;
                        if ((ev.mask & linux.IN.IGNORED) != 0) self.file_wd = -1;
                    }
                }
                pos += step;
            }
        }
        return replaced;
    }
};

fn workerMain(w: *Watcher) void {
    const io = w.io_ptr orelse return;
    const gpa = w.gpa_opt orelse return;

    var lw = LinuxWatches.init();
    defer lw.deinit();

    var cur_gen: u64 = 0;
    var cur_path: ?[]u8 = null;
    defer if (cur_path) |p| gpa.free(p);
    var cur_seq: u32 = 0;
    var cur_max_bytes: usize = 128 * 1024 * 1024;
    var t: Tracker = .{};

    while (true) {
        var should_stop = false;
        var new_target = false;
        {
            w.mutex.lockUncancelable(io);
            defer w.mutex.unlock(io);
            if (w.stop) {
                should_stop = true;
            } else if (w.target_gen != cur_gen) {
                cur_gen = w.target_gen;
                if (cur_path) |p| {
                    gpa.free(p);
                    cur_path = null;
                }
                if (w.target_path) |tp| {
                    cur_path = gpa.dupe(u8, tp) catch null;
                }
                cur_seq = w.target_seq;
                cur_max_bytes = w.target_max_bytes;
                t = .{ .shown_len = w.target_shown_len, .reload = w.target_reload };
                new_target = true;
            }
        }
        if (should_stop) return;

        if (new_target) {
            if (cur_path) |p| {
                lw.attach(gpa, p);
                // Sonda subito (coglie byte arrivati fra il decode iniziale e
                // l'avvio del watcher e registra l'inode iniziale).
                pollFileOnce(w, io, gpa, cur_gen, p, cur_seq, cur_max_bytes, &t, &lw);
            } else {
                lw.clearWatches();
            }
        }

        if (waitForEvent(w, io, &lw, cur_path != null)) t.replaced = true;
        if (cur_path) |p| {
            // Verifica di non essere stati fermati o cambiati di bersaglio prima di leggere.
            const still_same = blk: {
                w.mutex.lockUncancelable(io);
                defer w.mutex.unlock(io);
                break :blk !w.stop and w.target_gen == cur_gen;
            };
            if (!still_same) continue;
            pollFileOnce(w, io, gpa, cur_gen, p, cur_seq, cur_max_bytes, &t, &lw);
        }
    }
}

fn waitForEvent(w: *Watcher, io: std.Io, lw: *LinuxWatches, has_target: bool) bool {
    if (comptime is_linux) {
        const linux = std.os.linux;
        const wfd = blk: {
            w.mutex.lockUncancelable(io);
            defer w.mutex.unlock(io);
            break :blk w.wake_fd;
        };
        if (lw.inotify_fd >= 0 and wfd >= 0) {
            var pfds = [2]linux.pollfd{
                .{ .fd = wfd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = lw.inotify_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const nfds: linux.nfds_t = if (has_target) 2 else 1;
            const timeout: i32 = if (has_target) fallback_poll_ms else -1;
            _ = linux.poll(&pfds, nfds, timeout);
            if ((pfds[0].revents & linux.POLL.IN) != 0) {
                var val: u64 = 0;
                _ = linux.read(wfd, std.mem.asBytes(&val), @sizeOf(u64));
            }
            if (has_target and (pfds[1].revents & linux.POLL.IN) != 0) {
                return lw.drain();
            }
            return false;
        }
    }
    // macOS, Windows o fallback se inotify/eventfd non disponibili.
    if (!has_target) {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        if (!w.stop and w.target_path == null) {
            w.cond.waitUncancelable(io, &w.mutex);
        }
        return false;
    }
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    if (!w.stop) {
        w.cond.waitTimeout(io, &w.mutex, .{ .duration = .{ .raw = .fromMilliseconds(non_linux_poll_ms), .clock = .awake } }) catch {};
    }
    return false;
}

/// Punto del file fino a cui è arrivato il thread. Di chi è il file lo dicono
/// `inode` e `replaced`; `reload` resta vero finché un `.reset` non è consegnato.
const Tracker = struct {
    inode: ?std.Io.File.INode = null,
    off: u64 = 0,
    /// Lunghezza del testo già mostrato, da tradurre in `off` (null = già fatto).
    shown_len: ?u64 = null,
    reload: bool = false,
    /// Il file seguito è stato spostato o cancellato, e il nuovo non si è ancora
    /// visto: va ricordato fra un giro e l'altro (l'inode può essere riusato).
    replaced: bool = false,
};

/// Byte del file che, puliti, danno esattamente `shown_len` byte di testo. null se
/// non tornano (file cambiato nel frattempo, o finito a metà di una sequenza).
fn rawOffsetFor(io: std.Io, gpa: std.mem.Allocator, f: std.Io.File, shown_len: u64) !?u64 {
    if (shown_len == 0) return 0;
    const buf = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(buf);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var off: u64 = 0;
    var left = shown_len;
    while (left > 0) {
        const n = try f.readPositionalAll(io, buf, off);
        if (n == 0) return null;
        if (!text_sanitize.needsSanitization(buf[0..n])) {
            const take = @min(n, left);
            off += take;
            left -= take;
            continue;
        }
        out.clearRetainingCapacity();
        const used = try text_sanitize.sanitizePrefix(gpa, &out, buf[0..n], false, @intCast(@min(left, std.math.maxInt(usize))));
        if (used == 0) return null;
        off += used;
        left -= out.items.len;
    }
    return off;
}

const Clean = struct { data: []u8, used: usize };

/// Legge fino a `len` byte da `off` e li pulisce. `skip_line` scarta la prima riga,
/// che comincia a metà. `used` conta i byte del file consumati, riga scartata
/// compresa. Il chiamante libera `data`.
fn readClean(io: std.Io, gpa: std.mem.Allocator, f: std.Io.File, off: u64, len: usize, skip_line: bool) !Clean {
    const raw = try gpa.alloc(u8, len);
    defer gpa.free(raw);
    const n = try f.readPositionalAll(io, raw, off);
    const start = if (skip_line) trimHeadOffset(raw[0..n]) else 0;
    const body = raw[start..n];
    if (!text_sanitize.needsSanitization(body)) return .{ .data = try gpa.dupe(u8, body), .used = n };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const used = try text_sanitize.sanitizePrefix(gpa, &out, body, false, std.math.maxInt(usize));
    return .{ .data = try out.toOwnedSlice(gpa), .used = start + used };
}

fn pollFileOnce(
    w: *Watcher,
    io: std.Io,
    gpa: std.mem.Allocator,
    expected_gen: u64,
    path: []const u8,
    seq: u32,
    max_bytes: usize,
    t: *Tracker,
    lw: *LinuxWatches,
) void {
    // File assente fra `mv` e creazione (logrotate): resta il watch sulla cartella.
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer f.close(io);
    const st = f.stat(io) catch return;
    if (st.kind != .file) return;

    if (t.shown_len) |shown| {
        if (!t.reload) {
            // Lettura fallita: si riprova al prossimo giro.
            if (rawOffsetFor(io, gpa, f, shown) catch return) |off| t.off = off else t.reload = true;
        }
        t.shown_len = null;
    }

    const kind = classifyChange(t.inode, t.off, st.inode, st.size, t.replaced);
    if (comptime is_linux) {
        if (kind == .rotated or lw.file_wd < 0) lw.attachFile(gpa, path);
    }
    t.inode = st.inode;
    t.replaced = false;
    if (kind == .rotated or kind == .truncated) t.reload = true;

    // Anche una coda arrivata tutta insieme può superare il tetto: si riparte da lì.
    if (t.reload or (kind == .append and st.size - t.off > max_bytes)) {
        t.reload = true;
        const head_cut = st.size > max_bytes;
        const from: u64 = if (head_cut) st.size - max_bytes else 0;
        // Memoria o lettura: `reload` resta vero e si riprova.
        const c = readClean(io, gpa, f, from, @intCast(st.size - from), head_cut) catch return;
        t.off = from + c.used;
        t.reload = !publishEvent(w, io, gpa, expected_gen, .{ .reset = .{
            .seq = seq,
            .data = c.data,
            .truncated_head = head_cut,
        } });
        return;
    }
    if (kind != .append) return;
    const c = readClean(io, gpa, f, t.off, @intCast(st.size - t.off), false) catch return;
    t.off += c.used;
    if (c.data.len == 0) return gpa.free(c.data);
    if (!publishEvent(w, io, gpa, expected_gen, .{ .append = .{ .seq = seq, .data = c.data } })) t.reload = true;
}

/// Consegna `ev_in` (di cui prende possesso) fondendolo con quello non ancora
/// ritirato. Ritorna false se è mancata la memoria: nell'evento in attesa ci sarebbe
/// un buco, quindi si butta e il chiamante deve ricaricare tutto.
fn publishEvent(w: *Watcher, io: std.Io, gpa: std.mem.Allocator, expected_gen: u64, ev_in: Event) bool {
    var ev = ev_in;
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    if (w.stop or w.target_gen != expected_gen) {
        ev.deinit(gpa);
        return true;
    }
    merge: {
        const added = switch (ev) {
            .append => |a| a,
            else => break :merge,
        };
        const old: []u8 = switch (w.pending) {
            .none => break :merge,
            .append => |a| a.data,
            .reset => |r| r.data,
        };
        // Un evento in attesa è sempre dello stesso bersaglio: `setTarget` lo svuota.
        defer gpa.free(added.data);
        if (old.len + added.data.len <= w.target_max_bytes) {
            const grown = gpa.realloc(old, old.len + added.data.len) catch return dropPending(w, gpa);
            @memcpy(grown[old.len..], added.data);
            switch (w.pending) {
                .append => |*a| a.data = grown,
                .reset => |*r| r.data = grown,
                .none => unreachable,
            }
        } else {
            const trimmed = trimHeadForCap(gpa, old, added.data, w.target_max_bytes) catch return dropPending(w, gpa);
            gpa.free(old);
            w.pending = .{ .reset = .{ .seq = added.seq, .data = trimmed, .truncated_head = true } };
        }
        w.has_event.store(true, .release);
        return true;
    }
    w.pending.deinit(gpa);
    w.pending = ev;
    w.has_event.store(true, .release);
    return true;
}

fn dropPending(w: *Watcher, gpa: std.mem.Allocator) bool {
    w.pending.deinit(gpa);
    w.has_event.store(false, .release);
    return false;
}

// ── Test unitari ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "classifyChange distingue invariato, append, troncamento e rotazione (anche con file più lungo)" {
    try testing.expectEqual(ChangeKind.unchanged, classifyChange(100, 50, 100, 50, false));
    try testing.expectEqual(ChangeKind.append, classifyChange(100, 50, 100, 80, false));
    try testing.expectEqual(ChangeKind.truncated, classifyChange(100, 50, 100, 10, false));
    // Rotazione per rinomina: il file nuovo è GIÀ più lungo del vecchio, ma ha inode diverso.
    try testing.expectEqual(ChangeKind.rotated, classifyChange(100, 50, 101, 500, false));
    // Anche a parità di inode (riuso FS), IN_MOVE_SELF/IN_DELETE_SELF segnala rotazione.
    try testing.expectEqual(ChangeKind.rotated, classifyChange(100, 50, 100, 500, true));
}

test "trimHeadForCap taglia sul limite senza spezzare righe né UTF-8" {
    const gpa = testing.allocator;
    const ex = "prima riga\nseconda riga\nterza riga caffè\n";
    const add = "quarta riga è ok\nquinta riga\n";
    const out = try trimHeadForCap(gpa, ex, add, 48);
    defer gpa.free(out);

    try testing.expect(out.len <= 48);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    try testing.expect(std.mem.endsWith(u8, out, "quinta riga\n"));
    // Non deve iniziare a metà di una riga precedente.
    try testing.expect(std.mem.startsWith(u8, out, "quarta ") or std.mem.startsWith(u8, out, "quinta "));
}

test "Watcher: append, rotazione per rinomina (file nuovo più lungo) e troncamento" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "app.log" });
    defer gpa.free(log_path);
    const rot_path = try std.fs.path.join(gpa, &.{ dir_path, "app.log.1" });
    defer gpa.free(rot_path);

    {
        var f = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "riga1\n");
    }

    var w: Watcher = .{};
    defer w.deinit(io, gpa);
    w.setTarget(io, gpa, log_path, 1, 6, 1024 * 1024, false);

    // Dai al watcher il tempo di agganciarsi al file iniziale.
    io.sleep(.fromMilliseconds(40), .awake) catch {};

    // 1) Append
    {
        var f = try std.Io.Dir.cwd().openFile(io, log_path, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "riga2\n", 6);
    }
    var got_append = false;
    for (0..60) |_| {
        if (w.hasPending()) {
            var ev = w.takeEvent(io);
            defer ev.deinit(gpa);
            if (ev == .append) {
                try testing.expectEqualStrings("riga2\n", ev.append.data);
                got_append = true;
                break;
            }
        }
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    try testing.expect(got_append);

    // 2) Rotazione per rinomina con file nuovo PIÙ LUNGO del vecchio (12 byte -> 43 byte):
    //    `IN_CREATE` può svegliare prima della `write`, quindi accettiamo sia un solo
    //    `.reset(new_content)` sia `.reset("")` + `.append(new_content)`.
    try std.Io.Dir.cwd().rename(log_path, std.Io.Dir.cwd(), rot_path, io);
    const new_content = "nuovo file dopo rotazione, molto piu lungo\n";
    {
        var f = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, new_content);
    }
    var got_rot = false;
    var rot_buf: std.ArrayList(u8) = .empty;
    defer rot_buf.deinit(gpa);
    for (0..60) |_| {
        if (w.hasPending()) {
            var ev = w.takeEvent(io);
            defer ev.deinit(gpa);
            switch (ev) {
                .reset => |r| {
                    got_rot = true;
                    rot_buf.clearRetainingCapacity();
                    try rot_buf.appendSlice(gpa, r.data);
                },
                .append => |a| try rot_buf.appendSlice(gpa, a.data),
                .none => {},
            }
            if (got_rot and std.mem.eql(u8, rot_buf.items, new_content)) break;
        }
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    try testing.expect(got_rot);
    try testing.expectEqualStrings(new_content, rot_buf.items);

    // 3) Troncamento in place (stesso inode, taglia minore): `O_TRUNC` può
    //    notificare inotify a taglia 0 prima della `write`, quindi la sequenza
    //    può arrivare come un solo `.reset("corto\n")` o `.reset("")` + `.append("corto\n")`.
    {
        var f = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "corto\n");
    }
    var got_trunc_reset = false;
    var trunc_buf: std.ArrayList(u8) = .empty;
    defer trunc_buf.deinit(gpa);
    for (0..60) |_| {
        if (w.hasPending()) {
            var ev = w.takeEvent(io);
            defer ev.deinit(gpa);
            switch (ev) {
                .reset => |r| {
                    got_trunc_reset = true;
                    trunc_buf.clearRetainingCapacity();
                    try trunc_buf.appendSlice(gpa, r.data);
                },
                .append => |a| try trunc_buf.appendSlice(gpa, a.data),
                .none => {},
            }
            if (got_trunc_reset and std.mem.eql(u8, trunc_buf.items, "corto\n")) break;
        }
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    try testing.expect(got_trunc_reset);
    try testing.expectEqualStrings("corto\n", trunc_buf.items);
}

test "Watcher: con ANSI e CRLF la coda non si ripete e arriva pulita" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const log_path = try std.fs.path.join(gpa, &.{ dir_path, "colori.log" });
    defer gpa.free(log_path);

    const first = "\x1b[32mINFO\x1b[0m uno\r\n\x1b[32mINFO\x1b[0m due\r\n";
    const shown = "INFO uno\nINFO due\n";
    // Il file ha già una riga in più di quella mostrata, e finisce a metà di «è».
    const more = "\x1b[31mERR\x1b[0m tre\r\ncaff\xc3";
    {
        var f = try std.Io.Dir.cwd().createFile(io, log_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, first ++ more);
    }
    var w: Watcher = .{};
    defer w.deinit(io, gpa);
    w.setTarget(io, gpa, log_path, 1, shown.len, 1024 * 1024, false);

    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const want = "ERR tre\ncaffè\n";
    var completed = false;
    for (0..80) |_| {
        var ev = w.takeEvent(io);
        defer ev.deinit(gpa);
        try testing.expect(ev != .reset);
        if (ev == .append) try got.appendSlice(gpa, ev.append.data);
        if (!completed and std.mem.eql(u8, got.items, "ERR tre\ncaff")) {
            completed = true;
            var f = try std.Io.Dir.cwd().openFile(io, log_path, .{ .mode = .read_write });
            defer f.close(io);
            try f.writePositionalAll(io, "\xa8\n", first.len + more.len);
        }
        if (std.mem.eql(u8, got.items, want)) break;
        io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
    try testing.expectEqualStrings(want, got.items);
}
