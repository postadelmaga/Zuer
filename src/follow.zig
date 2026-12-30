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
//! Politica sul tetto di memoria (`defaultMaxSize` / `ZUER_MAX_MB`): se il file
//! supera il limite, si conserva la seconda metà del budget allineata al primo
//! `\n` (così non si spezzano né righe né caratteri UTF-8) e si segnala il taglio
//! in testa tramite il badge «incompleto».

const std = @import("std");
const builtin = @import("builtin");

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
    target_init_off: u64 = 0,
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
    /// `(path, seq)`). Avvia il thread dedicato al primo utilizzo.
    pub fn setTarget(
        self: *Watcher,
        io: std.Io,
        gpa: std.mem.Allocator,
        path: []const u8,
        seq: u32,
        init_off: u64,
        max_bytes: usize,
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
        if (self.target_seq == seq) {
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
        self.target_init_off = init_off;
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
    var tracked_inode: ?std.Io.File.INode = null;
    var tracked_off: u64 = 0;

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
                tracked_inode = null;
                tracked_off = w.target_init_off;
                new_target = true;
            }
        }
        if (should_stop) return;

        if (new_target) {
            if (cur_path) |p| {
                lw.attach(gpa, p);
                // Sonda subito (coglie byte arrivati fra il decode iniziale e
                // l'avvio del watcher e registra l'inode iniziale).
                pollFileOnce(w, io, gpa, cur_gen, p, cur_seq, cur_max_bytes, &tracked_inode, &tracked_off, false, &lw);
            } else {
                lw.clearWatches();
            }
        }

        const watch_replaced = waitForEvent(w, io, &lw, cur_path != null);
        if (cur_path) |p| {
            // Verifica di non essere stati fermati o cambiati di bersaglio prima di leggere.
            const still_same = blk: {
                w.mutex.lockUncancelable(io);
                defer w.mutex.unlock(io);
                break :blk !w.stop and w.target_gen == cur_gen;
            };
            if (!still_same) continue;
            pollFileOnce(w, io, gpa, cur_gen, p, cur_seq, cur_max_bytes, &tracked_inode, &tracked_off, watch_replaced, &lw);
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

fn pollFileOnce(
    w: *Watcher,
    io: std.Io,
    gpa: std.mem.Allocator,
    expected_gen: u64,
    path: []const u8,
    seq: u32,
    max_bytes: usize,
    tracked_inode: *?std.Io.File.INode,
    tracked_off: *u64,
    watch_replaced: bool,
    lw: *LinuxWatches,
) void {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch {
        // File temporaneamente assente fra `mv` e creazione (logrotate):
        // mantieni il watch sulla cartella e riprova al prossimo evento.
        return;
    };
    defer f.close(io);
    const st = f.stat(io) catch return;
    if (st.kind != .file) return;

    const kind = classifyChange(tracked_inode.*, tracked_off.*, st.inode, st.size, watch_replaced);
    if (tracked_inode.* == null) {
        tracked_inode.* = st.inode;
    }
    if (comptime is_linux) {
        if (kind == .rotated or lw.file_wd < 0) lw.attachFile(gpa, path);
    }

    switch (kind) {
        .unchanged => return,
        .rotated, .truncated => {
            tracked_inode.* = st.inode;
            var read_off: u64 = 0;
            var truncated_head = false;
            var to_read: usize = @intCast(@min(st.size, @as(u64, max_bytes)));
            if (st.size > max_bytes) {
                // Il file nuovo supera già il tetto di memoria: leggi solo la coda.
                read_off = st.size - max_bytes;
                to_read = max_bytes;
                truncated_head = true;
            }
            const raw = gpa.alloc(u8, to_read) catch return;
            const n = if (to_read > 0) (f.readPositionalAll(io, raw, read_off) catch {
                gpa.free(raw);
                return;
            }) else 0;
            var final_buf: []u8 = raw;
            if (truncated_head and n > 0) {
                const cut = trimHeadOffset(raw[0..n]);
                const kept = n - cut;
                if (gpa.alloc(u8, kept)) |aligned| {
                    @memcpy(aligned, raw[cut..n]);
                    gpa.free(raw);
                    final_buf = aligned;
                } else |_| {
                    final_buf = gpa.realloc(raw, n) catch raw;
                }
            } else if (n < raw.len) {
                final_buf = gpa.realloc(raw, n) catch raw;
            }
            tracked_off.* = read_off + n;
            publishEvent(w, io, gpa, expected_gen, .{ .reset = .{
                .seq = seq,
                .data = final_buf,
                .truncated_head = truncated_head,
            } });
        },
        .append => {
            const avail: u64 = st.size - tracked_off.*;
            // Se un'esplosione improvvisa supera da sola `max_bytes`, salta alla
            // coda (evita allocazioni fuori budget).
            if (avail > max_bytes) {
                const read_off = st.size - max_bytes;
                const raw = gpa.alloc(u8, max_bytes) catch return;
                const n = f.readPositionalAll(io, raw, read_off) catch {
                    gpa.free(raw);
                    return;
                };
                const cut = trimHeadOffset(raw[0..n]);
                const kept = n - cut;
                const aligned = gpa.alloc(u8, kept) catch {
                    gpa.free(raw);
                    return;
                };
                @memcpy(aligned, raw[cut..n]);
                gpa.free(raw);
                tracked_off.* = read_off + n;
                publishEvent(w, io, gpa, expected_gen, .{ .reset = .{
                    .seq = seq,
                    .data = aligned,
                    .truncated_head = true,
                } });
                return;
            }
            const add: usize = @intCast(avail);
            const buf = gpa.alloc(u8, add) catch return;
            const n = f.readPositionalAll(io, buf, tracked_off.*) catch {
                gpa.free(buf);
                return;
            };
            if (n == 0) {
                gpa.free(buf);
                return;
            }
            var final_buf = buf;
            if (n < add) {
                final_buf = gpa.realloc(buf, n) catch blk: {
                    const shrunk = gpa.alloc(u8, n) catch {
                        gpa.free(buf);
                        return;
                    };
                    @memcpy(shrunk, buf[0..n]);
                    gpa.free(buf);
                    break :blk shrunk;
                };
            }
            tracked_off.* += n;
            publishEvent(w, io, gpa, expected_gen, .{ .append = .{
                .seq = seq,
                .data = final_buf,
            } });
        },
    }
}

fn publishEvent(w: *Watcher, io: std.Io, gpa: std.mem.Allocator, expected_gen: u64, ev_in: Event) void {
    var ev = ev_in;
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    if (w.stop or w.target_gen != expected_gen) {
        ev.deinit(gpa);
        return;
    }
    switch (ev) {
        .none => return,
        .reset => {
            w.pending.deinit(gpa);
            w.pending = ev;
        },
        .append => |new_a| {
            switch (w.pending) {
                .none => w.pending = ev,
                .append => |*old_a| {
                    if (old_a.seq == new_a.seq) {
                        // Coalesci i chunk arrivati prima che il render worker li consumi.
                        if (old_a.data.len + new_a.data.len <= w.target_max_bytes) {
                            if (gpa.realloc(old_a.data, old_a.data.len + new_a.data.len)) |grown| {
                                @memcpy(grown[grown.len - new_a.data.len ..], new_a.data);
                                old_a.data = grown;
                                gpa.free(new_a.data);
                            } else |_| {
                                // OOM sulla coalescenza: tieni almeno la coda più recente.
                                gpa.free(old_a.data);
                                old_a.data = new_a.data;
                            }
                        } else {
                            if (trimHeadForCap(gpa, old_a.data, new_a.data, w.target_max_bytes)) |trimmed| {
                                gpa.free(old_a.data);
                                gpa.free(new_a.data);
                                w.pending = .{ .reset = .{ .seq = new_a.seq, .data = trimmed, .truncated_head = true } };
                            } else |_| {
                                gpa.free(new_a.data);
                            }
                        }
                    } else {
                        w.pending.deinit(gpa);
                        w.pending = ev;
                    }
                },
                .reset => |*old_r| {
                    if (old_r.seq == new_a.seq) {
                        if (old_r.data.len + new_a.data.len <= w.target_max_bytes) {
                            if (gpa.realloc(old_r.data, old_r.data.len + new_a.data.len)) |grown| {
                                @memcpy(grown[grown.len - new_a.data.len ..], new_a.data);
                                old_r.data = grown;
                                gpa.free(new_a.data);
                            } else |_| {
                                gpa.free(new_a.data);
                            }
                        } else {
                            if (trimHeadForCap(gpa, old_r.data, new_a.data, w.target_max_bytes)) |trimmed| {
                                gpa.free(old_r.data);
                                gpa.free(new_a.data);
                                old_r.data = trimmed;
                                old_r.truncated_head = true;
                            } else |_| {
                                gpa.free(new_a.data);
                            }
                        }
                    } else {
                        w.pending.deinit(gpa);
                        w.pending = ev;
                    }
                },
            }
        },
    }
    w.has_event.store(true, .release);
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
    w.setTarget(io, gpa, log_path, 1, 6, 1024 * 1024);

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
