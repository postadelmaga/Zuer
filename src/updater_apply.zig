//! Applicazione dell'aggiornamento, controllo istanza singola e riapertura file (#90).
//!
//! - Istanza singola (comune): ogni finestra Zuer tiene un lock condiviso sul file
//!   legato alla propria installazione; prima di scaricare e di nuovo subito prima
//!   di sostituire, tenta il passaggio a lock esclusivo. Se un'altra finestra della
//!   stessa installazione è aperta, rifiuta l'installazione senza toccare nulla.
//! - Windows: verifica che la cartella dell'exe coincida con `HKCU\Software\Zuer\InstallDir`,
//!   tiene il setup aperto con solo `FILE_SHARE_READ` (niente write/delete) tra verifica
//!   SHA-256 e `CreateProcessW("<setup> /S /UPDATE=<pid>")`, poi chiude Zuer.
//! - macOS: verifica assenza `/AppTranslocation/`, bundle `.app` e cartella padre
//!   scrivibile; estrae con `/usr/bin/tar` sullo stesso volume, verifica `codesign`,
//!   `CFBundleIdentifier`, versione e architettura, scambia con `renamex_np(RENAME_SWAP)`
//!   (ripiego a due `rename` con rollback) e gestisce `EPERM`/`EACCES` (TCC Gestione app
//!   su macOS 13+) lasciando `Zuer.app` intatta e rimandando ad «Apri la pagina».

const std = @import("std");
const i18n_core = @import("i18n_core");
const builtin = @import("builtin");
const diskcache = @import("diskcache.zig");
const proc = @import("proc.zig");
const updater = @import("updater.zig");
const updater_net = @import("updater_net.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Esito di `downloadAndApply`.
pub const ApplyResult = union(enum) {
    /// Installazione avviata: il chiamante deve chiudere subito la finestra/processo.
    restarting,
    /// Altre finestre della stessa installazione sono aperte.
    blocked_instances,
    /// Annullato dall'utente durante il download.
    canceled,
    /// Errore da mostrare in una frase con ripiego «Apri la pagina».
    failed: struct {
        buf: [192]u8 = @splat(0),
        len: u8 = 0,
        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    },

    pub fn fail(msg: []const u8) ApplyResult {
        var r: ApplyResult = .{ .failed = .{} };
        const n = @min(msg.len, r.failed.buf.len);
        @memcpy(r.failed.buf[0..n], msg[0..n]);
        r.failed.len = @intCast(n);
        return r;
    }
};

// ── Idoneità piattaforma e percorso dell'installazione ──────────────────────

pub const Eligibility = struct {
    can_self_update: bool = false,
    /// Su Windows: cartella installazione; su macOS: percorso del bundle `.app`.
    install_root: ?[]u8 = null,

    pub fn deinit(self: *Eligibility, gpa: std.mem.Allocator) void {
        if (self.install_root) |r| gpa.free(r);
        self.install_root = null;
    }
};

/// Calcola se questa istanza può auto-aggiornarsi e la radice dell'installazione
/// (usata anche come chiave per il lock di istanza singola).
pub fn detectEligibility(gpa: std.mem.Allocator) Eligibility {
    if (comptime builtin.os.tag == .windows) {
        return detectWindowsEligibility(gpa);
    } else if (comptime builtin.os.tag == .macos) {
        return detectMacosEligibility(gpa);
    } else {
        // Linux: solo notifica con apertura della pagina release.
        return .{ .can_self_update = false, .install_root = getExeDirLinux(gpa) };
    }
}

fn getExeDirLinux(gpa: std.mem.Allocator) ?[]u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const c = struct {
        extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
    };
    var buf: [4096]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0) return null;
    const dir = std.fs.path.dirname(buf[0..@intCast(n)]) orelse return null;
    return gpa.dupe(u8, dir) catch null;
}

// ── Lock di istanza singola per installazione ───────────────────────────────

pub const InstanceLock = struct {
    handle: if (builtin.os.tag == .windows) ?*anyopaque else c_int = if (builtin.os.tag == .windows) null else -1,
    exclusive: bool = false,

    /// Acquisisce il lock condiviso all'avvio dell'app per l'installazione data.
    pub fn acquireShared(gpa: std.mem.Allocator, install_root: ?[]const u8) InstanceLock {
        const root = install_root orelse return .{};
        const dir = updater.updateWorkDir(gpa) orelse return .{};
        defer gpa.free(dir);

        var norm_buf: [512]u8 = undefined;
        const norm = normalizeForKey(&norm_buf, root);
        var digest: [32]u8 = undefined;
        Sha256.hash(norm, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);

        const lock_path = std.fmt.allocPrintSentinel(gpa, "{s}{c}inst-{s}.lock", .{ dir, std.fs.path.sep, hex }, 0) catch return .{};
        defer gpa.free(lock_path);

        if (comptime builtin.os.tag == .windows) {
            var wbuf: [520]u16 = undefined;
            const w = diskcache.toW(lock_path, &wbuf) orelse return .{};
            const h = win.CreateFileW(
                w,
                win.GENERIC_READ | win.GENERIC_WRITE,
                win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
                null,
                win.OPEN_ALWAYS,
                win.FILE_ATTRIBUTE_NORMAL,
                null,
            );
            if (h == win.INVALID) return .{};
            const out: InstanceLock = .{ .handle = h };
            out.lockShared();
            return out;
        } else {
            const o_creat: c_int = if (builtin.os.tag.isDarwin()) 0x0200 else 0o100;
            // CLOEXEC: un processo figlio che sopravvive a Zuer terrebbe il lock, e
            // l'aggiornamento resterebbe fermo su «Chiudi le altre finestre».
            const o_cloexec: c_int = if (builtin.os.tag.isDarwin()) 0x1000000 else 0o2000000;
            const fd = posix.open(lock_path.ptr, posix.O_RDWR | o_creat | o_cloexec, @as(c_uint, 0o600));
            if (fd < 0) return .{};
            const out: InstanceLock = .{ .handle = fd };
            out.lockShared();
            return out;
        }
    }

    /// Prende il lock condiviso. Un'altra finestra può tenere l'esclusivo per un
    /// istante (`checkSingleInstance`): si riprova fino a 200 ms, altrimenti questa
    /// finestra resterebbe invisibile alle altre per tutta la sua vita.
    fn lockShared(self: *const InstanceLock) void {
        for (0..20) |i| {
            if (comptime builtin.os.tag == .windows) {
                const h = self.handle orelse return;
                var ov: win.OVERLAPPED = .{};
                if (win.LockFileEx(h, win.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov) != 0) return;
                if (i < 19) win.Sleep(10);
            } else {
                if (self.handle < 0) return;
                if (posix.flock(self.handle, posix.LOCK_SH | posix.LOCK_NB) == 0) return;
                if (i < 19) _ = posix.usleep(10_000);
            }
        }
    }

    /// Verifica se questa è l'UNICA finestra aperta della stessa installazione.
    /// Se `keep_exclusive` è true e riesce, mantiene il lock esclusivo fino a
    /// `downgradeToShared` o chiusura del processo.
    pub fn checkSingleInstance(self: *InstanceLock, keep_exclusive: bool) bool {
        if (self.exclusive) return true;
        if (comptime builtin.os.tag == .windows) {
            const h = self.handle orelse return false;
            var ov: win.OVERLAPPED = .{};
            _ = win.UnlockFileEx(h, 0, 1, 0, &ov);
            ov = .{};
            if (win.LockFileEx(h, win.LOCKFILE_EXCLUSIVE_LOCK | win.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov) != 0) {
                if (keep_exclusive) {
                    self.exclusive = true;
                } else {
                    ov = .{};
                    _ = win.UnlockFileEx(h, 0, 1, 0, &ov);
                    self.lockShared();
                }
                return true;
            }
            // Fallito: altra finestra aperta → ri-acquisisce subito il lock condiviso.
            self.lockShared();
            return false;
        } else {
            if (self.handle < 0) return false;
            if (posix.flock(self.handle, posix.LOCK_EX | posix.LOCK_NB) == 0) {
                if (keep_exclusive) {
                    self.exclusive = true;
                } else {
                    self.lockShared();
                }
                return true;
            }
            // flock() può aver rilasciato LOCK_SH prima di tentare LOCK_EX: lo riprendiamo.
            self.lockShared();
            return false;
        }
    }

    pub fn downgradeToShared(self: *InstanceLock) void {
        if (!self.exclusive) return;
        self.exclusive = false;
        if (comptime builtin.os.tag == .windows) {
            const h = self.handle orelse return;
            var ov: win.OVERLAPPED = .{};
            _ = win.UnlockFileEx(h, 0, 1, 0, &ov);
        }
        self.lockShared();
    }

    pub fn release(self: *InstanceLock) void {
        self.exclusive = false;
        if (comptime builtin.os.tag == .windows) {
            if (self.handle) |h| {
                _ = win.CloseHandle(h);
                self.handle = null;
            }
        } else {
            if (self.handle >= 0) {
                _ = posix.close(self.handle);
                self.handle = -1;
            }
        }
    }
};

fn normalizeForKey(buf: []u8, path: []const u8) []const u8 {
    var s = path;
    if (comptime builtin.os.tag == .windows) {
        if (std.mem.startsWith(u8, s, "\\\\?\\")) s = s[4..];
    }
    while (s.len > 1 and (s[s.len - 1] == '/' or s[s.len - 1] == '\\')) s = s[0 .. s.len - 1];
    const n = @min(s.len, buf.len);
    for (0..n) |i| {
        const ch = s[i];
        buf[i] = if (comptime builtin.os.tag == .windows)
            (if (ch == '/') '\\' else std.ascii.toLower(ch))
        else
            ch;
    }
    return buf[0..n];
}

// ── Pulizia residui all'avvio seguente ──────────────────────────────────────

/// Rimuove residui di aggiornamenti precedenti: file `.part.*` e setup vecchi in
/// `<cache>/aggiornamenti`, più eventuali `.Zuer.app.staging.*` / `.Zuer.app.backup.*`
/// su macOS accanto al bundle. Best-effort, chiamata su thread di sfondo all'avvio e
/// SOLO se non ci sono altre finestre: la cartella di staging può essere di una che
/// sta installando proprio ora, e svuotarla prima dello scambio romperebbe `Zuer.app`.
pub fn cleanupLeftovers(io: std.Io, gpa: std.mem.Allocator, install_root: ?[]const u8) void {
    if (updater.updateWorkDir(gpa)) |wdir| {
        defer gpa.free(wdir);
        if (std.Io.Dir.cwd().openDir(io, wdir, .{ .iterate = true })) |d0| {
            var d = d0;
            defer d.close(io);
            var it = d.iterate();
            while (it.next(io) catch null) |ent| {
                if (ent.kind != .file) continue;
                if (std.mem.startsWith(u8, ent.name, "zuer-") or std.mem.indexOf(u8, ent.name, ".part.") != null) {
                    const p = std.fmt.allocPrintSentinel(gpa, "{s}{c}{s}", .{ wdir, std.fs.path.sep, ent.name }, 0) catch continue;
                    defer gpa.free(p);
                    diskcache.deletePath(p);
                }
            }
        } else |_| {}
    }

    if (comptime builtin.os.tag == .macos) {
        if (install_root) |bundle| {
            if (std.fs.path.dirname(bundle)) |parent| {
                cleanupMacosStagingIn(io, gpa, parent);
            }
        }
    }
}

fn cleanupMacosStagingIn(io: std.Io, gpa: std.mem.Allocator, parent: []const u8) void {
    if (comptime builtin.os.tag != .macos) return;
    if (std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind != .directory) continue;
            if (!std.mem.startsWith(u8, ent.name, ".Zuer.app.staging.") and
                !std.mem.startsWith(u8, ent.name, ".Zuer.app.backup.")) continue;
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ parent, ent.name }) catch continue;
            defer gpa.free(full);
            removeTreeMacos(gpa, full);
        }
    } else |_| {}
}

fn removeTreeMacos(gpa: std.mem.Allocator, dir_path: []const u8) void {
    if (comptime builtin.os.tag != .macos) return;
    const argv = [_][]const u8{ "/bin/rm", "-rf", "--", dir_path };
    if (proc.runCaptureTimeout(gpa, &argv, 30_000)) |r0| {
        var r = r0;
        r.deinit(gpa);
    } else |_| {}
}

// ── Flusso completo: download → verifica → ricontrollo istanza → applica ────

pub const ApplyStage = enum { verifying, applying };
pub const StageCallback = *const fn (ctx: *anyopaque, phase: ApplyStage) void;

pub fn downloadAndApply(
    gpa: std.mem.Allocator,
    info: *const updater.UpdateInfo,
    elig: *const Eligibility,
    inst_lock: *InstanceLock,
    reopen_file: ?[]const u8,
    cancel: *const std.atomic.Value(bool),
    progress_bytes: *std.atomic.Value(u64),
    stage_ctx: ?*anyopaque,
    stage_cb: ?StageCallback,
) ApplyResult {
    if (!elig.can_self_update or elig.install_root == null) {
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Aggiornamento automatico non disponibile per questa installazione.",
            .en = "Automatic update is not available for this installation.",
        }));
    }

    // 1. Controllo iniziale istanza singola (prima ancora di scaricare).
    if (!inst_lock.checkSingleInstance(false)) return .blocked_instances;

    // 2. Costruzione URL pacchetto da versione e nome file già verificati.
    var url_buf: [512]u8 = undefined;
    const url = info.packageUrl(updater.packageBaseUrl(), &url_buf) catch {
        return ApplyResult.fail(i18n_core.tr(.{ .it = "Indirizzo del pacchetto non valido.", .en = "Invalid package address." }));
    };

    const wdir = updater.updateWorkDir(gpa) orelse {
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Impossibile creare la cartella temporanea.",
            .en = "Cannot create the temporary folder.",
        }));
    };
    defer gpa.free(wdir);

    const dest_z = std.fmt.allocPrintSentinel(gpa, "{s}{c}{s}", .{ wdir, std.fs.path.sep, info.file() }, 0) catch {
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Memoria insufficiente per il download.",
            .en = "Not enough memory for the download.",
        }));
    };
    defer gpa.free(dest_z);

    // 3. Download in streaming (annullabile, con avanzamento e tetto byte).
    updater_net.downloadFile(gpa, url, dest_z, info.size, 300_000, cancel, progress_bytes) catch |e| {
        if (e == error.Canceled or cancel.load(.acquire)) return .canceled;
        if (e == error.OutputTooLarge) return ApplyResult.fail(i18n_core.tr(.{
            .it = "Il pacchetto supera la dimensione attesa.",
            .en = "The package is larger than expected.",
        }));
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Download dell'aggiornamento non riuscito.",
            .en = "Could not download the update.",
        }));
    };
    if (cancel.load(.acquire)) {
        diskcache.deletePath(dest_z);
        return .canceled;
    }

    if (stage_cb) |cb| if (stage_ctx) |ctx| cb(ctx, .verifying);

    if (comptime builtin.os.tag == .windows) {
        return applyWindows(gpa, info, dest_z, inst_lock, reopen_file, stage_ctx, stage_cb);
    } else if (comptime builtin.os.tag == .macos) {
        return applyMacos(gpa, info, dest_z, elig.install_root.?, inst_lock, reopen_file, cancel, stage_ctx, stage_cb);
    } else {
        diskcache.deletePath(dest_z);
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Installazione automatica non supportata su questo sistema.",
            .en = "Automatic installation is not supported on this system.",
        }));
    }
}

// ── Windows (sezione 6) ─────────────────────────────────────────────────────

fn detectWindowsEligibility(gpa: std.mem.Allocator) Eligibility {
    if (comptime builtin.os.tag != .windows) return .{};
    const exe_dir = windowsExeDir(gpa) orelse return .{};
    const reg_dir = windowsRegInstallDir(gpa) orelse {
        return .{ .can_self_update = false, .install_root = exe_dir };
    };
    defer gpa.free(reg_dir);

    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const n1 = normalizeForKey(&b1, exe_dir);
    const n2 = normalizeForKey(&b2, reg_dir);
    const matches = n1.len > 0 and std.mem.eql(u8, n1, n2);
    return .{ .can_self_update = matches, .install_root = exe_dir };
}

fn windowsExeDir(gpa: std.mem.Allocator) ?[]u8 {
    if (comptime builtin.os.tag != .windows) return null;
    var wbuf: [1024]u16 = undefined;
    const n = win.GetModuleFileNameW(null, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return null;
    const full = std.unicode.utf16LeToUtf8Alloc(gpa, wbuf[0..n]) catch return null;
    defer gpa.free(full);
    const dir = std.fs.path.dirname(full) orelse return null;
    return gpa.dupe(u8, dir) catch null;
}

fn windowsRegInstallDir(gpa: std.mem.Allocator) ?[]u8 {
    if (comptime builtin.os.tag != .windows) return null;
    var sub_w: [64]u16 = undefined;
    var val_w: [32]u16 = undefined;
    const sub = diskcache.toW("Software\\Zuer", &sub_w) orelse return null;
    const val = diskcache.toW("InstallDir", &val_w) orelse return null;
    var hkey: ?*anyopaque = null;
    if (win.RegOpenKeyExW(win.HKEY_CURRENT_USER, sub, 0, win.KEY_READ, &hkey) != 0 or hkey == null) return null;
    defer _ = win.RegCloseKey(hkey.?);

    var data: [520]u16 = undefined;
    var typ: u32 = 0;
    var cb: u32 = @sizeOf(@TypeOf(data));
    if (win.RegQueryValueExW(hkey.?, val, null, &typ, @ptrCast(&data), &cb) != 0) return null;
    if (typ != win.REG_SZ and typ != win.REG_EXPAND_SZ) return null;
    var n_u16: usize = cb / 2;
    while (n_u16 > 0 and data[n_u16 - 1] == 0) n_u16 -= 1;
    if (n_u16 == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, data[0..n_u16]) catch null;
}

fn applyWindows(
    gpa: std.mem.Allocator,
    info: *const updater.UpdateInfo,
    setup_path_z: [:0]const u8,
    inst_lock: *InstanceLock,
    reopen_file: ?[]const u8,
    stage_ctx: ?*anyopaque,
    stage_cb: ?StageCallback,
) ApplyResult {
    if (comptime builtin.os.tag != .windows) unreachable;

    // Apre il setup con SOLO FILE_SHARE_READ (niente write/delete) e verifica
    // dimensione + SHA-256 su quell'handle aperto: elimina la finestra TOCTOU
    // tra la verifica dell'hash e CreateProcessW.
    var wpath: [520]u16 = undefined;
    const wp = diskcache.toW(setup_path_z, &wpath) orelse return ApplyResult.fail(i18n_core.tr(.{ .it = "Percorso del setup non valido.", .en = "Invalid installer path." }));
    const h = win.CreateFileW(wp, win.GENERIC_READ, win.FILE_SHARE_READ, null, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, null);
    if (h == win.INVALID) return ApplyResult.fail(i18n_core.tr(.{
        .it = "Impossibile aprire l'installer scaricato.",
        .en = "Cannot open the downloaded installer.",
    }));
    var keep_handle = false;
    defer if (!keep_handle) {
        _ = win.CloseHandle(h);
    };

    if (!updater.verifyOpenHandle(h, info.size, info.sha256)) {
        _ = win.CloseHandle(h);
        keep_handle = true;
        diskcache.deletePath(setup_path_z);
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Verifica crittografica del pacchetto fallita.",
            .en = "The package failed its signature check.",
        }));
    }

    // Ricontrollo istanza singola subito prima di avviare l'installer.
    if (!inst_lock.checkSingleInstance(true)) {
        return .blocked_instances;
    }

    if (stage_cb) |cb| if (stage_ctx) |ctx| cb(ctx, .applying);

    // Salva il file aperto in reopen.txt prima di avviare NSIS.
    if (reopen_file) |rf| {
        if (updater.reopenStatePath(gpa)) |rp| {
            defer gpa.free(rp);
            _ = updater.writeReopenPathAt(gpa, rp, rf);
        }
    }

    // Avvia direttamente l'installer verificato con `/S /UPDATE=<pid>` (niente
    // script d'appoggio, niente `"/D=..."` perché NSIS usa InstallDirRegKey).
    const pid = diskcache.processId();
    const cmd_utf8 = std.fmt.allocPrint(gpa, "\"{s}\" /S /UPDATE={d}", .{ setup_path_z, pid }) catch {
        inst_lock.downgradeToShared();
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Memoria insufficiente per avviare l'installer.",
            .en = "Not enough memory to start the installer.",
        }));
    };
    defer gpa.free(cmd_utf8);
    const cmd_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, cmd_utf8) catch {
        inst_lock.downgradeToShared();
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Conversione percorso installer fallita.",
            .en = "Could not convert the installer path.",
        }));
    };
    defer gpa.free(cmd_w);

    var si: win.STARTUPINFOW = .{ .cb = @sizeOf(win.STARTUPINFOW) };
    var pi: win.PROCESS_INFORMATION = undefined;
    if (win.CreateProcessW(wp, cmd_w, null, null, 0, 0, null, null, &si, &pi) == 0) {
        inst_lock.downgradeToShared();
        return ApplyResult.fail(i18n_core.tr(.{ .it = "Impossibile avviare l'installer.", .en = "Cannot start the installer." }));
    }
    _ = win.CloseHandle(pi.hProcess);
    _ = win.CloseHandle(pi.hThread);
    // Il processo Zuer esce subito dopo: lasciamo l'handle aperto fino all'uscita
    // così nessun altro processo può toccare il setup mentre NSIS parte.
    keep_handle = true;
    return .restarting;
}

// ── macOS (sezione 7) ───────────────────────────────────────────────────────

fn detectMacosEligibility(gpa: std.mem.Allocator) Eligibility {
    if (comptime builtin.os.tag != .macos) return .{};
    const exe_path = macosRealExePath(gpa) orelse return .{};
    defer gpa.free(exe_path);

    // App Translocation (quarantena in sola lettura): solo notifica.
    if (std.mem.indexOf(u8, exe_path, "/AppTranslocation/") != null) return .{ .can_self_update = false };

    // Deve trovarsi dentro `<qualcosa>.app/Contents/MacOS/<eseguibile>`.
    const macos_dir = std.fs.path.dirname(exe_path) orelse return .{};
    if (!std.mem.eql(u8, std.fs.path.basename(macos_dir), "MacOS")) return .{};
    const contents_dir = std.fs.path.dirname(macos_dir) orelse return .{};
    if (!std.mem.eql(u8, std.fs.path.basename(contents_dir), "Contents")) return .{};
    const bundle_dir = std.fs.path.dirname(contents_dir) orelse return .{};
    if (!std.mem.endsWith(u8, bundle_dir, ".app")) return .{};
    const parent_dir = std.fs.path.dirname(bundle_dir) orelse return .{};

    const bundle_copy = gpa.dupe(u8, bundle_dir) catch return .{};
    const parent_z = gpa.dupeSentinel(u8, parent_dir, 0) catch return .{ .can_self_update = false, .install_root = bundle_copy };
    defer gpa.free(parent_z);

    // Verifica scrivibilità della cartella padre (permessi POSIX; TCC su /Applications
    // può comunque negare EPERM allo scambio ed è gestito in applyMacos).
    const writable = posix.access(parent_z.ptr, posix.W_OK | posix.X_OK) == 0;
    return .{ .can_self_update = writable, .install_root = bundle_copy };
}

fn macosRealExePath(gpa: std.mem.Allocator) ?[]u8 {
    if (comptime builtin.os.tag != .macos) return null;
    const mach = struct {
        extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
        extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
    };
    var raw: [4096]u8 = undefined;
    var sz: u32 = raw.len;
    if (mach._NSGetExecutablePath(&raw, &sz) != 0) return null;
    var resolved: [4096]u8 = undefined;
    const r = mach.realpath(@ptrCast(&raw), &resolved) orelse return null;
    return gpa.dupe(u8, std.mem.span(r)) catch null;
}

fn applyMacos(
    gpa: std.mem.Allocator,
    info: *const updater.UpdateInfo,
    tar_path_z: [:0]const u8,
    cur_bundle: []const u8,
    inst_lock: *InstanceLock,
    reopen_file: ?[]const u8,
    cancel: *const std.atomic.Value(bool),
    stage_ctx: ?*anyopaque,
    stage_cb: ?StageCallback,
) ApplyResult {
    if (comptime builtin.os.tag != .macos) unreachable;

    // 1. Verifica dimensione + SHA-256 del tarball scaricato.
    const h = diskcache.openRead(tar_path_z) orelse return ApplyResult.fail(i18n_core.tr(.{
        .it = "Impossibile aprire il pacchetto scaricato.",
        .en = "Cannot open the downloaded package.",
    }));
    const ok_hash = updater.verifyOpenHandle(h, info.size, info.sha256);
    diskcache.closeH(h);
    if (!ok_hash) {
        diskcache.deletePath(tar_path_z);
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Verifica crittografica del pacchetto fallita.",
            .en = "The package failed its signature check.",
        }));
    }

    const parent_dir = std.fs.path.dirname(cur_bundle) orelse return ApplyResult.fail(i18n_core.tr(.{ .it = "Percorso del bundle non valido.", .en = "Invalid bundle path." }));
    const pid = diskcache.processId();

    // 2. Cartella di staging sullo stesso volume (accanto a Zuer.app).
    const staging_z = std.fmt.allocPrintSentinel(gpa, "{s}/.Zuer.app.staging.{d}", .{ parent_dir, pid }, 0) catch {
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Memoria insufficiente per l'estrazione.",
            .en = "Not enough memory for the extraction.",
        }));
    };
    defer gpa.free(staging_z);

    if (posix.mkdir(staging_z.ptr, 0o700) != 0) {
        const e = std.posix.errno(-1);
        _ = e;
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Permesso negato nella cartella dell'app (Gestione app macOS).",
            .en = "Permission denied in the app folder (macOS App Management).",
        }));
    }
    var cleanup_staging = true;
    defer if (cleanup_staging) removeTreeMacos(gpa, staging_z);

    // 3. Estrazione con /usr/bin/tar.
    const tar_argv = [_][]const u8{ "/usr/bin/tar", "-xzf", tar_path_z, "-C", staging_z, "--no-same-owner", "--no-same-permissions" };
    if (proc.runCaptureCancel(gpa, &tar_argv, 120_000, cancel)) |r0| {
        var r = r0;
        defer r.deinit(gpa);
        if (r.exit_code != 0) return ApplyResult.fail(i18n_core.tr(.{
            .it = "Estrazione del pacchetto macOS non riuscita.",
            .en = "Could not extract the macOS package.",
        }));
    } else |e| {
        if (e == error.Canceled) return .canceled;
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Estrazione del pacchetto macOS non riuscita.",
            .en = "Could not extract the macOS package.",
        }));
    }

    const staged_app_z = std.fmt.allocPrintSentinel(gpa, "{s}/Zuer.app", .{staging_z}, 0) catch {
        return ApplyResult.fail(i18n_core.tr(.{ .it = "Memoria insufficiente.", .en = "Not enough memory." }));
    };
    defer gpa.free(staged_app_z);

    // 4. Verifica del bundle estratto: codesign, Bundle ID, versione e architettura.
    if (!verifyMacosBundle(gpa, staged_app_z, info.version())) {
        return ApplyResult.fail(i18n_core.tr(.{
            .it = "Verifica del nuovo bundle macOS non superata.",
            .en = "The new macOS bundle failed its check.",
        }));
    }

    // 5. Ricontrollo istanza singola subito prima dello scambio.
    if (!inst_lock.checkSingleInstance(true)) {
        return .blocked_instances;
    }

    if (stage_cb) |cb| if (stage_ctx) |ctx| cb(ctx, .applying);

    const cur_z = gpa.dupeSentinel(u8, cur_bundle, 0) catch {
        inst_lock.downgradeToShared();
        return ApplyResult.fail(i18n_core.tr(.{ .it = "Memoria insufficiente.", .en = "Not enough memory." }));
    };
    defer gpa.free(cur_z);

    // 6. Salva il file aperto prima dello scambio.
    if (reopen_file) |rf| {
        if (updater.reopenStatePath(gpa)) |rp| {
            defer gpa.free(rp);
            _ = updater.writeReopenPathAt(gpa, rp, rf);
        }
    }

    // 7. Scambio atomico `renamex_np(RENAME_SWAP)` con ripiego a due `rename` + rollback.
    // Su macOS 13+ (TCC Gestione app / kTCCServiceSystemPolicyAppBundles) su /Applications
    // un'app firmata ad-hoc può ricevere EPERM: in quel caso Zuer.app resta intatta e
    // l'interfaccia rimanda ad «Apri la pagina».
    const RENAME_SWAP: c_uint = 0x00000002;
    const rc = macos_c.renamex_np(cur_z.ptr, staged_app_z.ptr, RENAME_SWAP);
    if (rc != 0) {
        const err_no = macos_c.__error().*;
        // EPERM (1) o EACCES (13): permesso negato dal sistema (TCC / permessi cartella).
        if (err_no == 1 or err_no == 13) {
            inst_lock.downgradeToShared();
            return ApplyResult.fail(i18n_core.tr(.{
                .it = "Permesso negato da macOS (Gestione app): aggiorna dalla pagina.",
                .en = "Permission denied by macOS (App Management): update from the page.",
            }));
        }
        // Ripiego su FS senza RENAME_SWAP (ENOTSUP=45, EINVAL=22, ecc.): due rename con rollback.
        const backup_z = std.fmt.allocPrintSentinel(gpa, "{s}/.Zuer.app.backup.{d}", .{ parent_dir, pid }, 0) catch {
            inst_lock.downgradeToShared();
            return ApplyResult.fail(i18n_core.tr(.{
                .it = "Memoria insufficiente per lo scambio.",
                .en = "Not enough memory for the swap.",
            }));
        };
        defer gpa.free(backup_z);
        updater.twoStepSwapPosix(cur_z, staged_app_z, backup_z) catch |e| {
            inst_lock.downgradeToShared();
            if (e == error.RollbackFailed) {
                // Zuer.app manca: non si cancella nulla e si dice dove sono le copie.
                cleanup_staging = false;
                return ApplyResult.fail(i18n_core.tr(.{
                    .it = "Zuer.app è rimasta con un altro nome: rinomina .Zuer.app.backup in Zuer.app.",
                    .en = "Zuer.app was left under another name: rename .Zuer.app.backup to Zuer.app.",
                }));
            }
            return ApplyResult.fail(i18n_core.tr(.{
                .it = "Sostituzione del bundle non riuscita: versione precedente intatta.",
                .en = "Could not replace the bundle: the previous version is intact.",
            }));
        };
    }

    // Scambio riuscito: il vecchio bundle ora sta dentro staging_z (o backup_z) e verrà
    // ripulito al prossimo avvio, così non tocchiamo il binario attualmente in esecuzione.
    cleanup_staging = false;
    diskcache.deletePath(tar_path_z);

    // 8. Avvia la nuova app e chiude la vecchia. Il lock si lascia prima: la nuova
    // finestra parte mentre questa è ancora viva e deve poter prendere il suo.
    inst_lock.release();
    const open_argv = [_][]const u8{ "/usr/bin/open", "-n", cur_bundle };
    _ = proc.runDetached(gpa, &open_argv, 1500);
    return .restarting;
}

fn verifyMacosBundle(gpa: std.mem.Allocator, app_path: []const u8, expected_version: []const u8) bool {
    if (comptime builtin.os.tag != .macos) return false;

    // 1. codesign --verify --strict --deep
    {
        const argv = [_][]const u8{ "/usr/bin/codesign", "--verify", "--strict", "--deep", app_path };
        var r = proc.runCaptureTimeout(gpa, &argv, 30_000) catch return false;
        defer r.deinit(gpa);
        if (r.exit_code != 0) return false;
    }

    const plist = std.fmt.allocPrint(gpa, "{s}/Contents/Info.plist", .{app_path}) catch return false;
    defer gpa.free(plist);

    // 2. CFBundleIdentifier == dev.zuer.viewer
    {
        const argv = [_][]const u8{ "/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier", plist };
        var r = proc.runCaptureTimeout(gpa, &argv, 15_000) catch return false;
        defer r.deinit(gpa);
        if (r.exit_code != 0) return false;
        const id = std.mem.trim(u8, r.stdout, " \t\r\n");
        if (!std.mem.eql(u8, id, "dev.zuer.viewer")) return false;
    }

    // 3. CFBundleShortVersionString == expected_version
    {
        const argv = [_][]const u8{ "/usr/libexec/PlistBuddy", "-c", "Print :CFBundleShortVersionString", plist };
        var r = proc.runCaptureTimeout(gpa, &argv, 15_000) catch return false;
        defer r.deinit(gpa);
        if (r.exit_code != 0) return false;
        const ver = std.mem.trim(u8, r.stdout, " \t\r\n");
        if (!std.mem.eql(u8, ver, expected_version)) return false;
    }

    // 4. Architettura dell'eseguibile nel bundle corrispondente a quella corrente
    const exe = std.fmt.allocPrint(gpa, "{s}/Contents/MacOS/zuer-gui", .{app_path}) catch return false;
    defer gpa.free(exe);
    {
        const expected_arch = if (builtin.cpu.arch == .aarch64) "arm64" else "x86_64";
        const argv = [_][]const u8{ "/usr/bin/lipo", "-archs", exe };
        var r = proc.runCaptureTimeout(gpa, &argv, 15_000) catch return false;
        defer r.deinit(gpa);
        if (r.exit_code != 0) return false;
        const archs = std.mem.trim(u8, r.stdout, " \t\r\n");
        if (!std.mem.eql(u8, archs, expected_arch)) return false;
    }
    return true;
}

// ── Dichiarazioni OS grezze ─────────────────────────────────────────────────

const posix = if (builtin.os.tag != .windows) struct {
    const O_RDWR: c_int = 2;
    const LOCK_SH: c_int = 1;
    const LOCK_EX: c_int = 2;
    const LOCK_NB: c_int = 4;
    const W_OK: c_int = 2;
    const X_OK: c_int = 1;
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn usleep(usec: c_uint) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
} else struct {};

const macos_c = if (builtin.os.tag == .macos) struct {
    extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
    extern "c" fn __error() *c_int;
} else struct {};

const win = if (builtin.os.tag == .windows) struct {
    const HANDLE = *anyopaque;
    const INVALID: HANDLE = @ptrFromInt(std.math.maxInt(usize));
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const FILE_SHARE_READ: u32 = 0x1;
    const FILE_SHARE_WRITE: u32 = 0x2;
    const OPEN_EXISTING: u32 = 3;
    const OPEN_ALWAYS: u32 = 4;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x1;
    const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x2;
    const HKEY_CURRENT_USER: *anyopaque = @ptrFromInt(0x80000001);
    const KEY_READ: u32 = 0x20019;
    const REG_SZ: u32 = 1;
    const REG_EXPAND_SZ: u32 = 2;

    const OVERLAPPED = extern struct {
        Internal: usize = 0,
        InternalHigh: usize = 0,
        Offset: u32 = 0,
        OffsetHigh: u32 = 0,
        hEvent: ?*anyopaque = null,
    };
    const STARTUPINFOW = extern struct {
        cb: u32,
        lpReserved: ?[*:0]u16 = null,
        lpDesktop: ?[*:0]u16 = null,
        lpTitle: ?[*:0]u16 = null,
        dwX: u32 = 0,
        dwY: u32 = 0,
        dwXSize: u32 = 0,
        dwYSize: u32 = 0,
        dwXCountChars: u32 = 0,
        dwYCountChars: u32 = 0,
        dwFillAttribute: u32 = 0,
        dwFlags: u32 = 0,
        wShowWindow: u16 = 0,
        cbReserved2: u16 = 0,
        lpReserved2: ?*u8 = null,
        hStdInput: ?*anyopaque = null,
        hStdOutput: ?*anyopaque = null,
        hStdError: ?*anyopaque = null,
    };
    const PROCESS_INFORMATION = extern struct {
        hProcess: HANDLE,
        hThread: HANDLE,
        dwProcessId: u32,
        dwThreadId: u32,
    };

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sec: ?*anyopaque, disp: u32, flags: u32, tmpl: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn LockFileEx(h: HANDLE, flags: u32, reserved: u32, low: u32, high: u32, ov: *OVERLAPPED) callconv(.winapi) i32;
    extern "kernel32" fn UnlockFileEx(h: HANDLE, reserved: u32, low: u32, high: u32, ov: *OVERLAPPED) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleFileNameW(mod: ?*anyopaque, buf: [*]u16, size: u32) callconv(.winapi) u32;
    extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *const STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) i32;

    extern "advapi32" fn RegOpenKeyExW(key: *anyopaque, sub: [*:0]const u16, opts: u32, sam: u32, out: *?*anyopaque) callconv(.winapi) i32;
    extern "advapi32" fn RegQueryValueExW(key: *anyopaque, name: [*:0]const u16, res: ?*u32, typ: ?*u32, data: ?[*]u8, cb: ?*u32) callconv(.winapi) i32;
    extern "advapi32" fn RegCloseKey(key: *anyopaque) callconv(.winapi) i32;
} else struct {};

test "InstanceLock blocca se due istanze sono aperte sulla stessa installazione" {
    const gpa = std.testing.allocator;
    const fake_root = "/zuer/test/install/root/lotto16";
    var a = InstanceLock.acquireShared(gpa, fake_root);
    defer a.release();
    try std.testing.expect(a.checkSingleInstance(false));

    var b = InstanceLock.acquireShared(gpa, fake_root);
    defer b.release();
    // Due istanze aperte sulla stessa installazione: entrambe rilevano l'altra.
    try std.testing.expect(!a.checkSingleInstance(false));
    try std.testing.expect(!b.checkSingleInstance(false));

    // Chiusa la seconda, la prima torna unica e può prendere il lock esclusivo.
    b.release();
    try std.testing.expect(a.checkSingleInstance(true));
    a.downgradeToShared();
    try std.testing.expect(a.checkSingleInstance(false));
}
