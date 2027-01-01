//! Rete e coordinamento per l'aggiornamento automatico (#90).
//!
//! Usa `curl` via `proc.zig`:
//! - Windows: `%SystemRoot%\System32\curl.exe` (via `GetSystemDirectoryW`);
//! - macOS: `/usr/bin/curl`;
//! - Linux: `curl` (o `/usr/bin/curl`).
//! Sempre con `-q` come primo argomento (ignora `.curlrc`), solo HTTPS anche nei
//! redirect (tranne nelle build di prova con `-Dupdate-test-url` su loopback),
//! tetto di byte e tempo, nessuna telemetria (nessuna versione né ID inviati).
//! Se `curl` manca: nessun avviso né errore.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const proc = @import("proc.zig");
const diskcache = @import("diskcache.zig");
const updater = @import("updater.zig");

/// Solo nelle build di prova: dice PERCHÉ un controllo è fallito (rete, curl, firma),
/// che nell'app vera resta silenzioso.
fn testLog(comptime fmt: []const u8, args: anytype) void {
    if (comptime build_options.update_test_hooks) std.debug.print("[update-test] " ++ fmt ++ "\n", args);
}

/// Risolve il percorso dell'eseguibile `curl` per la piattaforma corrente.
pub fn curlExePath(gpa: std.mem.Allocator) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, size: u32) callconv(.winapi) u32;
        };
        var wbuf: [320]u16 = undefined;
        const n = k32.GetSystemDirectoryW(&wbuf, wbuf.len);
        if (n > 0 and n < wbuf.len) {
            const sys_utf8 = try std.unicode.utf16LeToUtf8Alloc(gpa, wbuf[0..n]);
            defer gpa.free(sys_utf8);
            return std.fmt.allocPrint(gpa, "{s}\\curl.exe", .{sys_utf8});
        }
        if (diskcache.getEnvAlloc(gpa, "SystemRoot")) |sr| {
            defer gpa.free(sr);
            return std.fmt.allocPrint(gpa, "{s}\\System32\\curl.exe", .{sr});
        }
        return gpa.dupe(u8, "C:\\Windows\\System32\\curl.exe");
    } else if (comptime builtin.os.tag == .macos) {
        return gpa.dupe(u8, "/usr/bin/curl");
    } else {
        return gpa.dupe(u8, "curl");
    }
}

/// Vero solo in build di prova verso localhost/127.0.0.1. In produzione sempre
/// strettamente HTTPS (`=https`).
fn allowLocalHttpInTest(url: []const u8) bool {
    if (comptime !build_options.update_test_build) return false;
    return std.mem.startsWith(u8, url, "http://127.0.0.1:") or
        std.mem.startsWith(u8, url, "http://localhost:");
}

fn protoSpec(url: []const u8) []const u8 {
    return if (allowLocalHttpInTest(url)) "=http,https" else "=https";
}

/// Scarica in memoria un file piccolo (manifest o firma) con `curl`, entro
/// `max_bytes` e `timeout_ms`, annullabile.
pub fn fetchBytes(
    gpa: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    const curl = try curlExePath(gpa);
    defer gpa.free(curl);

    const proto = protoSpec(url);
    var max_time_buf: [16]u8 = undefined;
    const max_time_s = std.fmt.bufPrint(&max_time_buf, "{d}", .{@max(@as(u32, 1), timeout_ms / 1000)}) catch "30";
    var max_sz_buf: [24]u8 = undefined;
    const max_sz = std.fmt.bufPrint(&max_sz_buf, "{d}", .{max_bytes}) catch "65536";

    const argv = [_][]const u8{
        curl,
        "-q", // primo argomento: ignora qualsiasi .curlrc utente/sistema
        "-fsSL",
        "--proto",
        proto,
        "--proto-redir",
        proto,
        "--max-redirs",
        "5",
        "--connect-timeout",
        "15",
        "--max-time",
        max_time_s,
        "--max-filesize",
        max_sz,
        "-A",
        "Zuer", // costante fissa: nessuna versione né identificativo
        "--",
        url,
    };

    var res = try proc.runCaptureLimitCancel(gpa, &argv, timeout_ms + 2000, max_bytes, cancel);
    errdefer res.deinit(gpa);
    if (res.exit_code != 0) {
        testLog("curl rc={d}", .{res.exit_code});
        return error.HttpFailed;
    }
    return res.stdout;
}

/// Scarica il pacchetto in streaming su `dest_path_z` (scrivendo su un file
/// temporaneo poi rinominato atomicamente) aggiornando `progress_bytes`.
pub fn downloadFile(
    gpa: std.mem.Allocator,
    url: []const u8,
    dest_path_z: [:0]const u8,
    max_bytes: u64,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
    progress_bytes: ?*std.atomic.Value(u64),
) !void {
    const curl = try curlExePath(gpa);
    defer gpa.free(curl);

    const tmp_z = try std.fmt.allocPrintSentinel(gpa, "{s}.part.{d}", .{ dest_path_z, diskcache.processId() }, 0);
    defer gpa.free(tmp_z);
    errdefer diskcache.deletePath(tmp_z);

    const h = diskcache.openWriteMode(tmp_z, 0o600) orelse return error.OpenTempFailed;
    var h_open = true;
    defer if (h_open) diskcache.closeH(h);

    const SinkCtx = struct {
        handle: diskcache.Handle,
        progress: ?*std.atomic.Value(u64),
        written: u64 = 0,

        fn writeChunk(raw: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try diskcache.writeAll(self.handle, chunk);
            self.written += chunk.len;
            if (self.progress) |p| p.store(self.written, .release);
        }
    };
    var sctx = SinkCtx{ .handle = h, .progress = progress_bytes };
    if (progress_bytes) |p| p.store(0, .release);

    const proto = protoSpec(url);
    var max_time_buf: [16]u8 = undefined;
    const max_time_s = std.fmt.bufPrint(&max_time_buf, "{d}", .{@max(@as(u32, 5), timeout_ms / 1000)}) catch "300";
    var max_sz_buf: [24]u8 = undefined;
    const max_sz = std.fmt.bufPrint(&max_sz_buf, "{d}", .{max_bytes}) catch "268435456";

    const argv = [_][]const u8{
        curl,
        "-q",
        "-fsSL",
        "--proto",
        proto,
        "--proto-redir",
        proto,
        "--max-redirs",
        "5",
        "--connect-timeout",
        "15",
        "--max-time",
        max_time_s,
        "--max-filesize",
        max_sz,
        "-A",
        "Zuer",
        "--",
        url,
    };

    const exit_code = try proc.runStreamCancel(gpa, &argv, timeout_ms + 2000, max_bytes, cancel, .{
        .ctx = &sctx,
        .write_fn = SinkCtx.writeChunk,
    });
    diskcache.closeH(h);
    h_open = false;
    if (exit_code != 0) return error.HttpFailed;
    if (!diskcache.renamePath(tmp_z, dest_path_z)) return error.RenameFailed;
}

/// Lock cross-processo non bloccante per far partire un solo controllo
/// aggiornamenti alla volta anche se l'utente apre più finestre di Zuer.
pub const CheckLock = struct {
    handle: if (builtin.os.tag == .windows) ?*anyopaque else c_int,

    pub fn tryAcquire(gpa: std.mem.Allocator) ?CheckLock {
        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                extern "kernel32" fn CreateMutexW(sec: ?*anyopaque, initial: i32, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
                extern "kernel32" fn WaitForSingleObject(h: ?*anyopaque, ms: u32) callconv(.winapi) u32;
                extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.winapi) i32;
            };
            var wname: [64]u16 = undefined;
            const w = diskcache.toW("Local\\ZuerUpdateCheckLock", &wname) orelse return null;
            const h = k32.CreateMutexW(null, 0, w) orelse return null;
            const rc = k32.WaitForSingleObject(h, 0);
            if (rc != 0 and rc != 0x00000080) { // WAIT_OBJECT_0 or WAIT_ABANDONED
                _ = k32.CloseHandle(h);
                return null;
            }
            return .{ .handle = h };
        } else {
            const c = struct {
                extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
                extern "c" fn close(fd: c_int) c_int;
                extern "c" fn flock(fd: c_int, operation: c_int) c_int;
            };
            const dir = updater.updateWorkDir(gpa) orelse return null;
            defer gpa.free(dir);
            const lock_path = std.fmt.allocPrintSentinel(gpa, "{s}/check.lock", .{dir}, 0) catch return null;
            defer gpa.free(lock_path);
            const o_creat: c_int = if (builtin.os.tag.isDarwin()) 0x0200 else 0o100;
            const o_cloexec: c_int = if (builtin.os.tag.isDarwin()) 0x1000000 else 0o2000000;
            const fd = c.open(lock_path.ptr, 1 | o_creat | o_cloexec, @as(c_uint, 0o600));
            if (fd < 0) return null;
            const LOCK_EX: c_int = 2;
            const LOCK_NB: c_int = 4;
            if (c.flock(fd, LOCK_EX | LOCK_NB) != 0) {
                _ = c.close(fd);
                return null;
            }
            return .{ .handle = fd };
        }
    }

    pub fn release(self: *CheckLock) void {
        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                extern "kernel32" fn ReleaseMutex(h: ?*anyopaque) callconv(.winapi) i32;
                extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.winapi) i32;
            };
            if (self.handle) |h| {
                _ = k32.ReleaseMutex(h);
                _ = k32.CloseHandle(h);
                self.handle = null;
            }
        } else {
            const c = struct {
                extern "c" fn close(fd: c_int) c_int;
            };
            if (self.handle >= 0) {
                _ = c.close(self.handle);
                self.handle = -1;
            }
        }
    }
};

pub const CheckOutcome = union(enum) {
    up_to_date,
    available: updater.UpdateInfo,
    skipped_check, // disabilitato, recente, o altro processo in corso
    network_error, // silenzioso: riprova dopo 1 ora
    curl_missing, // silenzioso: nessun errore né riprova forzata
};

pub fn nowUnixSeconds(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}

/// Esegue il controllo completo (lock cross-processo, cadenza 24h/1h, fetch
/// manifest + firma, verifica Ed25519 + SemVer + target, salvataggio atomico).
pub fn runCheckOnce(
    io: std.Io,
    gpa: std.mem.Allocator,
    force: bool,
    cancel: ?*const std.atomic.Value(bool),
) CheckOutcome {
    if (!updater.isCompiledEnabled()) return .skipped_check;
    const target = updater.Target.current() orelse return .skipped_check;

    var lock = CheckLock.tryAcquire(gpa) orelse return .skipped_check;
    defer lock.release();

    const state_path = updater.defaultStatePath(gpa) orelse return .skipped_check;
    defer gpa.free(state_path);

    const now_s = nowUnixSeconds(io);
    const st0 = updater.loadStateFromPath(gpa, state_path);
    // Controllato da poco: l'avviso già trovato vale anche per questa finestra, che
    // altrimenti non lo mostrerebbe fino al controllo del giorno dopo.
    if (!force and !updater.shouldAutoCheck(st0, now_s)) return if (st0.enabled) cachedOutcome(gpa, target, st0) else .skipped_check;

    const base = updater.manifestBaseUrl();
    const sep = if (base.len > 0 and base[base.len - 1] == '/') "" else "/";
    var m_url_buf: [512]u8 = undefined;
    var s_url_buf: [512]u8 = undefined;
    const m_url = std.fmt.bufPrint(&m_url_buf, "{s}{s}manifest.json", .{ base, sep }) catch return .network_error;
    const s_url = std.fmt.bufPrint(&s_url_buf, "{s}{s}manifest.json.sig", .{ base, sep }) catch return .network_error;

    const manifest_bytes = fetchBytes(gpa, m_url, updater.max_manifest_bytes, 30_000, cancel) catch |e| {
        if (e == error.CommandNotFound) return .curl_missing;
        if (e == error.Canceled) return .skipped_check;
        testLog("causa={s} (manifest)", .{@errorName(e)});
        _ = recordCheck(gpa, state_path, now_s, false);
        return .network_error;
    };
    defer gpa.free(manifest_bytes);

    const sig_bytes = fetchBytes(gpa, s_url, updater.sig_len, 30_000, cancel) catch |e| {
        if (e == error.CommandNotFound) return .curl_missing;
        if (e == error.Canceled) return .skipped_check;
        testLog("causa={s} (firma)", .{@errorName(e)});
        _ = recordCheck(gpa, state_path, now_s, false);
        return .network_error;
    };
    defer gpa.free(sig_bytes);

    const info = updater.verifyAndParseManifest(
        gpa,
        manifest_bytes,
        sig_bytes,
        updater.compiledKeys(),
        build_options.version,
        target,
    ) catch |e| {
        switch (e) {
            error.NotNewer, error.PrereleaseIgnored, error.NoMatchingArtifact => {
                // Risposta valida e autentica, ma nessun aggiornamento applicabile.
                _ = recordCheck(gpa, state_path, now_s, true);
                return .up_to_date;
            },
            else => {
                // Firma non valida, manifest corrotto o ostile: trattato come errore silenzioso.
                testLog("causa={s}", .{@errorName(e)});
                _ = recordCheck(gpa, state_path, now_s, false);
                return .network_error;
            },
        }
    };

    saveCached(gpa, cached_manifest, manifest_bytes);
    saveCached(gpa, cached_sig, sig_bytes);
    const st = recordCheck(gpa, state_path, now_s, true);
    if (st.isSkipped(info.version())) return .up_to_date;
    return .{ .available = info };
}

/// Salva l'esito del controllo rileggendo lo stato: durante la rete l'utente può aver
/// spento il controllo o saltato una versione, anche da un'altra finestra.
fn recordCheck(gpa: std.mem.Allocator, state_path: [:0]const u8, now_s: i64, ok: bool) updater.PersistedState {
    var st = updater.loadStateFromPath(gpa, state_path);
    if (ok) {
        st.last_check_s = now_s;
        st.last_fail_s = 0;
    } else {
        st.last_fail_s = now_s;
    }
    _ = updater.saveStateToPath(gpa, state_path, st);
    return st;
}

const cached_manifest = "manifest.json";
const cached_sig = "manifest.json.sig";

fn cachedPath(gpa: std.mem.Allocator, name: []const u8) ?[:0]u8 {
    const dir = updater.updateWorkDir(gpa) orelse return null;
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}{c}{s}", .{ dir, std.fs.path.sep, name }, 0) catch null;
}

fn saveCached(gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) void {
    const path = cachedPath(gpa, name) orelse return;
    defer gpa.free(path);
    var w = diskcache.AtomicWriter.beginMode(gpa, path, 0o600) orelse return;
    w.write(bytes);
    _ = w.commit();
}

fn loadCached(gpa: std.mem.Allocator, name: []const u8, max_bytes: usize) ?[]u8 {
    const path = cachedPath(gpa, name) orelse return null;
    defer gpa.free(path);
    const h = diskcache.openRead(path) orelse return null;
    defer diskcache.closeH(h);
    const sz = diskcache.fileSize(h);
    if (sz <= 0 or sz > @as(i64, @intCast(max_bytes))) return null;
    const buf = gpa.alloc(u8, @intCast(sz)) catch return null;
    if (!diskcache.readExact(h, buf, 0)) {
        gpa.free(buf);
        return null;
    }
    return buf;
}

/// L'ultimo manifest con un aggiornamento, riletto dal disco e verificato da capo
/// (firma compresa): il file non va creduto più della rete. Dopo l'aggiornamento la
/// sua versione non è più maggiore e non dà avvisi.
fn cachedOutcome(gpa: std.mem.Allocator, target: updater.Target, st: updater.PersistedState) CheckOutcome {
    const m = loadCached(gpa, cached_manifest, updater.max_manifest_bytes) orelse return .skipped_check;
    defer gpa.free(m);
    const s = loadCached(gpa, cached_sig, updater.sig_len) orelse return .skipped_check;
    defer gpa.free(s);
    const info = updater.verifyAndParseManifest(gpa, m, s, updater.compiledKeys(), build_options.version, target) catch return .skipped_check;
    if (st.isSkipped(info.version())) return .up_to_date;
    return .{ .available = info };
}
