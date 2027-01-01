//! Aggiornamento automatico firmato Ed25519 (#90).
//!
//! Verifica del manifest:
//! 1. Controlla lunghezza manifest (tetto 64 KiB) e firma (esattamente 64 byte).
//! 2. Verifica firma Ed25519 sui byte grezzi di `manifest.json` con la chiave
//!    pubblica attiva o quella di riserva PRIMA di interpretare il JSON.
//! 3. Controlla `name == "zuer"`, `schema == 1`, versione `std.SemanticVersion`
//!    strettamente maggiore di quella compilata (prerelease ignorate), e
//!    corrispondenza `os` + `arch` + nome file esattamente atteso (niente `/`,
//!    `\`, `..`).
//! 4. Verifica `size` e `Sha256` del pacchetto scaricato prima di installare.
//!
//! Chiave e URL di prova esistono SOLO come opzioni di build (`-Dupdate-test-*`),
//! mai da variabili d'ambiente.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const keys = @import("updater_keys.zig");
const diskcache = @import("diskcache.zig");

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const prod_manifest_base_url: []const u8 = "https://github.com/postadelmaga/Zuer/releases/latest/download/";
pub const prod_package_base_url: []const u8 = "https://github.com/postadelmaga/Zuer/releases/download/";
pub const prod_release_page_base: []const u8 = "https://github.com/postadelmaga/Zuer/releases/tag/v";
pub const prod_releases_latest_url: []const u8 = "https://github.com/postadelmaga/Zuer/releases/latest";

/// Tetti di sicurezza per manifest e pacchetti scaricati.
pub const max_manifest_bytes: usize = 64 * 1024;
pub const sig_len: usize = 64;
pub const max_package_bytes: u64 = 256 * 1024 * 1024;

/// Cadenze dei controlli automatici (secondi).
pub const check_interval_s: i64 = 24 * 3600;
pub const fail_retry_interval_s: i64 = 3600;

/// Marcatore della chiave pubblica compilata nel binario: controllato da
/// `release.yml` prima di pubblicare per garantire che i pacchetti abbiano la
/// chiave vera e non il segnaposto né una chiave di prova.
pub const embedded_active_key_tag: [16 + 32]u8 = "ZUER_UPD_PUBKEY:".* ++ compileActiveKey();
pub const embedded_backup_key: [32]u8 = compileHexKey(keys.backup_hex);
pub const embedded_test_marker: [19]u8 = if (build_options.update_test_build) "ZUER_UPD_TEST_BUILD".* else @splat(0);

pub const KeyPairSet = struct {
    active: [32]u8,
    backup: [32]u8 = @splat(0),
};

pub fn compiledKeys() KeyPairSet {
    // Lettura volatile sull'intero array da 48 byte così il compilatore/linker
    // non può mai spezzare né rimuovere il prefisso `ZUER_UPD_PUBKEY:` controllato
    // da `release.yml` prima della pubblicazione.
    const tag_ptr: *const volatile [48]u8 = &embedded_active_key_tag;
    var active: [32]u8 = undefined;
    for (0..32) |i| active[i] = tag_ptr[16 + i];
    if (comptime build_options.update_test_build) {
        const m_ptr: *const volatile [19]u8 = &embedded_test_marker;
        std.mem.doNotOptimizeAway(m_ptr[0]);
    }
    return .{
        .active = active,
        .backup = embedded_backup_key,
    };
}

fn compileActiveKey() [32]u8 {
    if (build_options.update_test_key.len > 0) {
        return compileHexKey(build_options.update_test_key);
    }
    return compileHexKey(keys.active_hex);
}

fn compileHexKey(comptime hex: []const u8) [32]u8 {
    if (hex.len != 64) @compileError("chiave pubblica Ed25519 non valida: attesi 64 caratteri hex");
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibbleComptime(hex[i * 2]);
        const lo = hexNibbleComptime(hex[i * 2 + 1]);
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibbleComptime(comptime c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => @compileError("carattere esadecimale non valido nella chiave pubblica Ed25519"),
    };
}

pub fn isZeroKey(k: [32]u8) bool {
    var acc: u8 = 0;
    for (k) |b| acc |= b;
    return acc == 0;
}

/// Vero se il binario ha almeno una chiave non-segnaposto e il controllo
/// aggiornamenti non è stato spento a build time (`-Dupdate-check=false`).
pub fn isCompiledEnabled() bool {
    if (!build_options.update_check) return false;
    const ks = compiledKeys();
    return !isZeroKey(ks.active) or !isZeroKey(ks.backup);
}

pub fn manifestBaseUrl() []const u8 {
    if (build_options.update_test_url.len > 0) return build_options.update_test_url;
    return prod_manifest_base_url;
}

pub fn packageBaseUrl() []const u8 {
    if (build_options.update_test_url.len > 0) return build_options.update_test_url;
    return prod_package_base_url;
}

pub fn isTestBuild() bool {
    return build_options.update_test_build;
}

/// Piattaforma logica usata nel manifest.
pub const Target = struct {
    os: []const u8,
    arch: []const u8,
    suffix: []const u8,

    pub fn current() ?Target {
        return fromOsArch(builtin.os.tag, builtin.cpu.arch);
    }

    pub fn fromOsArch(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?Target {
        return switch (os) {
            .macos => switch (arch) {
                .aarch64 => .{ .os = "macos", .arch = "arm64", .suffix = "macos-arm64.tar.gz" },
                .x86_64 => .{ .os = "macos", .arch = "x86_64", .suffix = "macos-x86_64.tar.gz" },
                else => null,
            },
            .windows => switch (arch) {
                .x86_64 => .{ .os = "windows", .arch = "x86_64", .suffix = "windows-x64-setup.exe" },
                else => null,
            },
            .linux => switch (arch) {
                .x86_64 => .{ .os = "ubuntu-26.04", .arch = "x86_64", .suffix = "ubuntu26.04-amd64.deb" },
                else => null,
            },
            else => null,
        };
    }

    pub fn expectedFilename(self: Target, buf: []u8, version: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "zuer-{s}-{s}", .{ version, self.suffix });
    }
};

/// Informazioni verificate di un aggiornamento disponibile.
pub const UpdateInfo = struct {
    version_buf: [64]u8 = @splat(0),
    version_len: u8 = 0,
    file_buf: [128]u8 = @splat(0),
    file_len: u8 = 0,
    size: u64 = 0,
    sha256: [32]u8 = @splat(0),

    pub fn version(self: *const UpdateInfo) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn file(self: *const UpdateInfo) []const u8 {
        return self.file_buf[0..self.file_len];
    }

    /// Costruisce l'URL del pacchetto da base URL, versione e nome file già verificato.
    pub fn packageUrl(self: *const UpdateInfo, base_url: []const u8, buf: []u8) ![]const u8 {
        const sep = if (base_url.len > 0 and base_url[base_url.len - 1] == '/') "" else "/";
        return std.fmt.bufPrint(buf, "{s}{s}v{s}/{s}", .{ base_url, sep, self.version(), self.file() });
    }

    /// URL della pagina della release su GitHub (per «Novità» e «Apri la pagina»).
    pub fn releasePageUrl(self: *const UpdateInfo, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}{s}", .{ prod_release_page_base, self.version() });
    }
};

pub const VerifyError = error{
    ManifestEmpty,
    ManifestTooLarge,
    InvalidSignatureLength,
    NoPublicKeyConfigured,
    InvalidSignature,
    InvalidJson,
    WrongName,
    UnsupportedSchema,
    InvalidVersion,
    PrereleaseIgnored,
    NotNewer,
    NoMatchingArtifact,
    HostileFilename,
    InvalidArtifactSize,
    InvalidArtifactSha256,
    OutOfMemory,
};

/// Verifica la firma Ed25519 grezza (64 byte) sui byte esatti di `manifest_bytes`
/// usando la chiave attiva oppure la chiave di riserva.
pub fn verifyRawSignature(manifest_bytes: []const u8, sig_bytes: []const u8, kp: KeyPairSet) VerifyError!void {
    if (manifest_bytes.len == 0) return error.ManifestEmpty;
    if (manifest_bytes.len > max_manifest_bytes) return error.ManifestTooLarge;
    if (sig_bytes.len != sig_len) return error.InvalidSignatureLength;

    const has_active = !isZeroKey(kp.active);
    const has_backup = !isZeroKey(kp.backup);
    if (!has_active and !has_backup) return error.NoPublicKeyConfigured;

    const sig = Ed25519.Signature.fromBytes(sig_bytes[0..sig_len].*);
    if (has_active) {
        if (Ed25519.PublicKey.fromBytes(kp.active)) |pk| {
            if (sig.verify(manifest_bytes, pk)) |_| return else |_| {}
        } else |_| {}
    }
    if (has_backup) {
        if (Ed25519.PublicKey.fromBytes(kp.backup)) |pk| {
            if (sig.verify(manifest_bytes, pk)) |_| return else |_| {}
        } else |_| {}
    }
    return error.InvalidSignature;
}

fn parseHexSha256(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibble(hex[i * 2]) orelse return null;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Rifiuta qualunque nome file con separatori, traversal, controlli o diverso
/// dal nome canonico atteso per `(version, target)`.
pub fn isSafeExpectedFilename(filename: []const u8, version: []const u8, target: Target) bool {
    if (filename.len == 0 or filename.len > 128) return false;
    for (filename) |c| {
        if (c == '/' or c == '\\' or c < 0x20 or c == 0x7f) return false;
    }
    if (std.mem.indexOf(u8, filename, "..") != null) return false;
    var exp_buf: [128]u8 = undefined;
    const exp = target.expectedFilename(&exp_buf, version) catch return false;
    return std.mem.eql(u8, filename, exp);
}

const RawArtifact = struct {
    file: []const u8,
    os: []const u8,
    arch: []const u8,
    size: u64,
    sha256: []const u8,
};

const RawManifest = struct {
    schema: u32,
    name: []const u8,
    version: []const u8,
    artifacts: []const RawArtifact,
};

/// Verifica in ordine stretto:
/// 1) dimensione manifest e firma + firma Ed25519 sui byte grezzi PRIMA del JSON;
/// 2) `name == "zuer"`, `schema == 1`;
/// 3) versione `SemanticVersion` valida, non prerelease, strettamente > `current_version`;
/// 4) artefatto corrispondente a `target`, nome file esatto, `size` e `sha256` validi.
pub fn verifyAndParseManifest(
    gpa: std.mem.Allocator,
    manifest_bytes: []const u8,
    sig_bytes: []const u8,
    kp: KeyPairSet,
    current_version_str: []const u8,
    target: Target,
) VerifyError!UpdateInfo {
    // 1. Firma sui byte grezzi PRIMA di interpretare il JSON.
    try verifyRawSignature(manifest_bytes, sig_bytes, kp);

    // 2. Parsing JSON.
    const parsed = std.json.parseFromSlice(RawManifest, gpa, manifest_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidJson;
    defer parsed.deinit();
    const m = parsed.value;

    if (!std.mem.eql(u8, m.name, "zuer")) return error.WrongName;
    if (m.schema != 1) return error.UnsupportedSchema;

    // 3. Versione SemVer strettamente maggiore, prerelease ignorate.
    if (m.version.len == 0 or m.version.len > 64) return error.InvalidVersion;
    const new_ver = std.SemanticVersion.parse(m.version) catch return error.InvalidVersion;
    if (new_ver.pre != null) return error.PrereleaseIgnored;
    const cur_ver = std.SemanticVersion.parse(current_version_str) catch return error.InvalidVersion;
    if (new_ver.order(cur_ver) != .gt) return error.NotNewer;

    // 4. Ricerca artefatto per os + arch.
    for (m.artifacts) |a| {
        if (!std.mem.eql(u8, a.os, target.os) or !std.mem.eql(u8, a.arch, target.arch)) continue;
        if (!isSafeExpectedFilename(a.file, m.version, target)) return error.HostileFilename;
        if (a.size == 0 or a.size > max_package_bytes) return error.InvalidArtifactSize;
        const sha = parseHexSha256(a.sha256) orelse return error.InvalidArtifactSha256;

        var info: UpdateInfo = .{
            .size = a.size,
            .sha256 = sha,
        };
        @memcpy(info.version_buf[0..m.version.len], m.version);
        info.version_len = @intCast(m.version.len);
        @memcpy(info.file_buf[0..a.file.len], a.file);
        info.file_len = @intCast(a.file.len);
        return info;
    }
    return error.NoMatchingArtifact;
}

/// Verifica dimensione esatta e SHA-256 di un buffer in memoria.
pub fn verifyDownloadedBytes(data: []const u8, expected_size: u64, expected_sha256: [32]u8) bool {
    if (@as(u64, data.len) != expected_size) return false;
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return std.crypto.timing_safe.eql([32]u8, digest, expected_sha256);
}

/// Verifica dimensione esatta e SHA-256 leggendo in streaming da un `diskcache.Handle`
/// già aperto (usabile anche su un handle Windows aperto senza `FILE_SHARE_WRITE`).
pub fn verifyOpenHandle(h: diskcache.Handle, expected_size: u64, expected_sha256: [32]u8) bool {
    const sz = diskcache.fileSize(h);
    if (sz < 0 or @as(u64, @intCast(sz)) != expected_size) return false;
    var hasher = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < expected_size) {
        const chunk: usize = @intCast(@min(@as(u64, buf.len), expected_size - off));
        if (!diskcache.readExact(h, buf[0..chunk], off)) return false;
        hasher.update(buf[0..chunk]);
        off += chunk;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.crypto.timing_safe.eql([32]u8, digest, expected_sha256);
}

// ── Stato persistente (`<cache>/aggiornamento`, scrittura atomica 0600) ──────

pub const PersistedState = struct {
    enabled: bool = true,
    last_check_s: i64 = 0,
    last_fail_s: i64 = 0,
    skipped_buf: [64]u8 = @splat(0),
    skipped_len: u8 = 0,

    pub fn skippedVersion(self: *const PersistedState) []const u8 {
        return self.skipped_buf[0..self.skipped_len];
    }

    pub fn setSkippedVersion(self: *PersistedState, ver: []const u8) void {
        if (ver.len == 0 or ver.len > self.skipped_buf.len) {
            self.skipped_len = 0;
            return;
        }
        @memcpy(self.skipped_buf[0..ver.len], ver);
        self.skipped_len = @intCast(ver.len);
    }

    pub fn isSkipped(self: *const PersistedState, ver: []const u8) bool {
        return self.skipped_len > 0 and std.mem.eql(u8, self.skippedVersion(), ver);
    }
};

const max_state_bytes: usize = 1024;

/// Decodifica il file di stato; righe sconosciute o rovinate sono ignorate.
pub fn decodeState(bytes: []const u8) PersistedState {
    var out: PersistedState = .{};
    if (bytes.len > max_state_bytes) return out;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line0| {
        const line = std.mem.trim(u8, line0, " \t\r");
        if (std.mem.startsWith(u8, line, "enabled=")) {
            const v = line["enabled=".len..];
            if (std.mem.eql(u8, v, "0")) out.enabled = false else if (std.mem.eql(u8, v, "1")) out.enabled = true;
        } else if (std.mem.startsWith(u8, line, "last_check=")) {
            if (std.fmt.parseInt(i64, line["last_check=".len..], 10)) |ts| {
                if (ts >= 0) out.last_check_s = ts;
            } else |_| {}
        } else if (std.mem.startsWith(u8, line, "last_fail=")) {
            if (std.fmt.parseInt(i64, line["last_fail=".len..], 10)) |ts| {
                if (ts >= 0) out.last_fail_s = ts;
            } else |_| {}
        } else if (std.mem.startsWith(u8, line, "skip=")) {
            const v = line["skip=".len..];
            if (v.len > 0 and v.len <= out.skipped_buf.len) {
                if (std.SemanticVersion.parse(v)) |_| out.setSkippedVersion(v) else |_| {}
            }
        }
    }
    return out;
}

pub fn encodeState(buf: []u8, st: PersistedState) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("enabled={d}\n", .{@intFromBool(st.enabled)}) catch {};
    if (st.last_check_s > 0) w.print("last_check={d}\n", .{st.last_check_s}) catch {};
    if (st.last_fail_s > 0) w.print("last_fail={d}\n", .{st.last_fail_s}) catch {};
    if (st.skipped_len > 0) w.print("skip={s}\n", .{st.skippedVersion()}) catch {};
    return buf[0..w.end];
}

/// Decide se far partire il controllo automatico al timestamp `now_s`.
/// Un orologio spostato indietro rispetto a un timestamp salvato nel futuro
/// (`saved > now_s`) NON blocca i controlli per sempre: viene trattato come scaduto.
pub fn shouldAutoCheck(st: PersistedState, now_s: i64) bool {
    if (!st.enabled) return false;
    if (st.last_check_s > 0 and st.last_check_s <= now_s) {
        if (now_s - st.last_check_s < check_interval_s) return false;
    }
    if (st.last_fail_s > 0 and st.last_fail_s <= now_s) {
        if (now_s - st.last_fail_s < fail_retry_interval_s) return false;
    }
    return true;
}

pub fn defaultStatePath(gpa: std.mem.Allocator) ?[:0]u8 {
    const dir = diskcache.baseCacheDir(gpa) orelse return null;
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}{c}aggiornamento", .{ dir, std.fs.path.sep }, 0) catch null;
}

pub fn loadStateFromPath(gpa: std.mem.Allocator, path_z: [:0]const u8) PersistedState {
    const h = diskcache.openRead(path_z) orelse return .{};
    defer diskcache.closeH(h);
    const sz = diskcache.fileSize(h);
    if (sz <= 0 or sz > @as(i64, @intCast(max_state_bytes))) return .{};
    const buf = gpa.alloc(u8, @intCast(sz)) catch return .{};
    defer gpa.free(buf);
    if (!diskcache.readExact(h, buf, 0)) return .{};
    return decodeState(buf);
}

pub fn saveStateToPath(gpa: std.mem.Allocator, path_z: [:0]const u8, st: PersistedState) bool {
    var buf: [256]u8 = undefined;
    const data = encodeState(&buf, st);
    var w = diskcache.AtomicWriter.beginMode(gpa, path_z, 0o600) orelse return false;
    w.write(data);
    return w.commit();
}

/// Cartella per file temporanei di aggiornamento (`<cache>/aggiornamenti`).
pub fn updateWorkDir(gpa: std.mem.Allocator) ?[:0]u8 {
    const dir = diskcache.cacheDir(gpa, "aggiornamenti") orelse return null;
    defer gpa.free(dir);
    return gpa.dupeSentinel(u8, dir, 0) catch null;
}

/// File di stato per riaprire il file corrente dopo il riavvio post-aggiornamento.
pub fn reopenStatePath(gpa: std.mem.Allocator) ?[:0]u8 {
    const dir = updateWorkDir(gpa) orelse return null;
    defer gpa.free(dir);
    return std.fmt.allocPrintSentinel(gpa, "{s}{c}reopen.txt", .{ dir, std.fs.path.sep }, 0) catch null;
}

pub fn writeReopenPathAt(gpa: std.mem.Allocator, state_path_z: [:0]const u8, file_path: []const u8) bool {
    if (file_path.len == 0 or file_path.len > 4096) return false;
    var w = diskcache.AtomicWriter.beginMode(gpa, state_path_z, 0o600) orelse return false;
    w.write(file_path);
    return w.commit();
}

/// Legge e rimuove il file di riapertura. Ritorna il percorso posseduto o null.
pub fn consumeReopenPathAt(gpa: std.mem.Allocator, state_path_z: [:0]const u8) ?[]u8 {
    const h = diskcache.openRead(state_path_z) orelse return null;
    const sz = diskcache.fileSize(h);
    var out: ?[]u8 = null;
    if (sz > 0 and sz <= 4096) {
        if (gpa.alloc(u8, @intCast(sz))) |buf| {
            if (diskcache.readExact(h, buf, 0)) {
                const trimmed = std.mem.trim(u8, buf, "\r\n");
                if (trimmed.len > 0) out = gpa.dupe(u8, trimmed) catch null;
            }
            gpa.free(buf);
        } else |_| {}
    }
    diskcache.closeH(h);
    diskcache.deletePath(state_path_z);
    return out;
}

// ── Scambio atomico cartelle (macOS `renamex_np` + ripiego a due `rename`) ───

pub const SwapError = error{
    MoveCurrentFailed,
    MoveStagedRolledBack,
    RollbackFailed,
};

pub const SwapOps = struct {
    rename_fn: *const fn (ctx: ?*anyopaque, old_path: [:0]const u8, new_path: [:0]const u8) bool,
    ctx: ?*anyopaque = null,
};

/// Ripiego a due `rename` con rollback:
/// 1) `cur -> backup` (se fallisce, `cur` è intatta);
/// 2) `staged -> cur` (se fallisce, ripristina `backup -> cur`).
pub fn twoStepSwapWithOps(
    cur_path: [:0]const u8,
    staged_path: [:0]const u8,
    backup_path: [:0]const u8,
    ops: SwapOps,
) SwapError!void {
    if (!ops.rename_fn(ops.ctx, cur_path, backup_path)) return error.MoveCurrentFailed;
    if (!ops.rename_fn(ops.ctx, staged_path, cur_path)) {
        if (ops.rename_fn(ops.ctx, backup_path, cur_path)) {
            return error.MoveStagedRolledBack;
        }
        return error.RollbackFailed;
    }
}

fn posixRenameOp(_: ?*anyopaque, old_path: [:0]const u8, new_path: [:0]const u8) bool {
    if (comptime builtin.os.tag == .windows) return false;
    const c = struct {
        extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    };
    return c.rename(old_path.ptr, new_path.ptr) == 0;
}

pub fn twoStepSwapPosix(cur_path: [:0]const u8, staged_path: [:0]const u8, backup_path: [:0]const u8) SwapError!void {
    return twoStepSwapWithOps(cur_path, staged_path, backup_path, .{ .rename_fn = posixRenameOp });
}

// ── Test unitari (#90, sezione 8) ────────────────────────────────────────────

fn testKeyPair(seed_byte: u8) Ed25519.KeyPair {
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(seed_byte);
    return Ed25519.KeyPair.generateDeterministic(seed) catch unreachable;
}

fn makeValidManifest(buf: []u8, ver: []const u8, file: []const u8, os: []const u8, arch: []const u8, size: u64, sha: []const u8) []const u8 {
    return std.fmt.bufPrint(buf,
        \\{{
        \\  "schema": 1,
        \\  "name": "zuer",
        \\  "version": "{s}",
        \\  "tag": "v{s}",
        \\  "artifacts": [
        \\    {{"file": "{s}", "os": "{s}", "arch": "{s}", "size": {d}, "sha256": "{s}", "signed": false}}
        \\  ]
        \\}}
    , .{ ver, ver, file, os, arch, size, sha }) catch unreachable;
}

test "manifest valido e verifica pacchetto" {
    const gpa = std.testing.allocator;
    const kp = testKeyPair(0x11);
    const payload = "contenuto pacchetto di prova";
    var sha_bytes: [32]u8 = undefined;
    Sha256.hash(payload, &sha_bytes, .{});
    const sha_hex = std.fmt.bytesToHex(sha_bytes, .lower);

    var mbuf: [1024]u8 = undefined;
    const manifest = makeValidManifest(&mbuf, "1.2.0", "zuer-1.2.0-windows-x64-setup.exe", "windows", "x86_64", payload.len, &sha_hex);
    const sig = (kp.sign(manifest, null) catch unreachable).toBytes();

    const tgt = Target.fromOsArch(.windows, .x86_64).?;
    const info = try verifyAndParseManifest(gpa, manifest, &sig, .{ .active = kp.public_key.toBytes() }, "1.1.5", tgt);
    try std.testing.expectEqualStrings("1.2.0", info.version());
    try std.testing.expectEqualStrings("zuer-1.2.0-windows-x64-setup.exe", info.file());
    try std.testing.expectEqual(@as(u64, payload.len), info.size);
    try std.testing.expect(verifyDownloadedBytes(payload, info.size, info.sha256));

    // URL costruito da Zuer
    var ubuf: [256]u8 = undefined;
    const url = try info.packageUrl(prod_package_base_url, &ubuf);
    try std.testing.expectEqualStrings("https://github.com/postadelmaga/Zuer/releases/download/v1.2.0/zuer-1.2.0-windows-x64-setup.exe", url);

    // Dimensione e SHA-256 errati rifiutati
    try std.testing.expect(!verifyDownloadedBytes(payload[0 .. payload.len - 1], info.size, info.sha256));
    var bad_payload: [payload.len]u8 = payload.*;
    bad_payload[0] ^= 0x01;
    try std.testing.expect(!verifyDownloadedBytes(&bad_payload, info.size, info.sha256));
}

test "firma manomessa, corta, assente, un byte cambiato e chiave di riserva" {
    const gpa = std.testing.allocator;
    const kp1 = testKeyPair(0x21);
    const kp2 = testKeyPair(0x22);
    const sha_hex = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var mbuf: [1024]u8 = undefined;
    const manifest = makeValidManifest(&mbuf, "2.0.0", "zuer-2.0.0-macos-arm64.tar.gz", "macos", "arm64", 1234, sha_hex);
    const tgt = Target.fromOsArch(.macos, .aarch64).?;

    // Firma assente e corta
    try std.testing.expectError(error.InvalidSignatureLength, verifyAndParseManifest(gpa, manifest, "", .{ .active = kp1.public_key.toBytes() }, "1.0.0", tgt));
    const short_sig: [63]u8 = @splat(0x42);
    try std.testing.expectError(error.InvalidSignatureLength, verifyAndParseManifest(gpa, manifest, &short_sig, .{ .active = kp1.public_key.toBytes() }, "1.0.0", tgt));

    // Firma manomessa
    var sig1 = (kp1.sign(manifest, null) catch unreachable).toBytes();
    sig1[10] ^= 0x80;
    try std.testing.expectError(error.InvalidSignature, verifyAndParseManifest(gpa, manifest, &sig1, .{ .active = kp1.public_key.toBytes() }, "1.0.0", tgt));

    // Un byte cambiato nel manifest (con firma originale)
    const good_sig1 = (kp1.sign(manifest, null) catch unreachable).toBytes();
    var flipped: [1024]u8 = undefined;
    @memcpy(flipped[0..manifest.len], manifest);
    flipped[manifest.len - 2] ^= 0x01;
    try std.testing.expectError(error.InvalidSignature, verifyAndParseManifest(gpa, flipped[0..manifest.len], &good_sig1, .{ .active = kp1.public_key.toBytes() }, "1.0.0", tgt));

    // Chiave di riserva valida quando attiva non coincide
    const sig2 = (kp2.sign(manifest, null) catch unreachable).toBytes();
    const info = try verifyAndParseManifest(gpa, manifest, &sig2, .{
        .active = kp1.public_key.toBytes(),
        .backup = kp2.public_key.toBytes(),
    }, "1.0.0", tgt);
    try std.testing.expectEqualStrings("2.0.0", info.version());

    // Segnaposto (tutti zeri) rifiutato
    try std.testing.expectError(error.NoPublicKeyConfigured, verifyAndParseManifest(gpa, manifest, &good_sig1, .{ .active = @splat(0), .backup = @splat(0) }, "1.0.0", tgt));
}

test "versione uguale, minore, prerelease, malformata e os/arch sbagliati" {
    const gpa = std.testing.allocator;
    const kp = testKeyPair(0x33);
    const sha_hex = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const tgt = Target.fromOsArch(.macos, .x86_64).?;
    const kset = KeyPairSet{ .active = kp.public_key.toBytes() };
    var mbuf: [1024]u8 = undefined;

    // Versione uguale
    {
        const m = makeValidManifest(&mbuf, "1.1.5", "zuer-1.1.5-macos-x86_64.tar.gz", "macos", "x86_64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.NotNewer, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // Versione minore
    {
        const m = makeValidManifest(&mbuf, "1.1.4", "zuer-1.1.4-macos-x86_64.tar.gz", "macos", "x86_64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.NotNewer, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // Prerelease ignorata anche se maggiore
    {
        const m = makeValidManifest(&mbuf, "2.0.0-rc.1", "zuer-2.0.0-rc.1-macos-x86_64.tar.gz", "macos", "x86_64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.PrereleaseIgnored, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // Versione malformata
    {
        const m = makeValidManifest(&mbuf, "v1.2", "zuer-v1.2-macos-x86_64.tar.gz", "macos", "x86_64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.InvalidVersion, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // 0.0.1-test si aggiorna a 1.1.5 stabile
    {
        const m = makeValidManifest(&mbuf, "1.1.5", "zuer-1.1.5-macos-x86_64.tar.gz", "macos", "x86_64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        const info = try verifyAndParseManifest(gpa, m, &s, kset, "0.0.1-test", tgt);
        try std.testing.expectEqualStrings("1.1.5", info.version());
    }
    // os/arch sbagliati
    {
        const m = makeValidManifest(&mbuf, "1.2.0", "zuer-1.2.0-macos-arm64.tar.gz", "macos", "arm64", 100, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.NoMatchingArtifact, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
}

test "nome file ostile, JSON troncato, JSON enorme, size/sha256 errati nel manifest" {
    const gpa = std.testing.allocator;
    const kp = testKeyPair(0x44);
    const kset = KeyPairSet{ .active = kp.public_key.toBytes() };
    const tgt = Target.fromOsArch(.windows, .x86_64).?;
    const sha_hex = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    var mbuf: [1024]u8 = undefined;

    // Nomi ostili
    inline for (.{
        "../zuer-1.2.0-windows-x64-setup.exe",
        "dir/zuer-1.2.0-windows-x64-setup.exe",
        "dir\\\\zuer-1.2.0-windows-x64-setup.exe",
        "altro-setup.exe",
    }) |bad_name| {
        const m = makeValidManifest(&mbuf, "1.2.0", bad_name, "windows", "x86_64", 500, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.HostileFilename, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }

    // Size 0 o oltre il tetto
    {
        const m = makeValidManifest(&mbuf, "1.2.0", "zuer-1.2.0-windows-x64-setup.exe", "windows", "x86_64", 0, sha_hex);
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.InvalidArtifactSize, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // Sha256 non hex / corto
    {
        const m = makeValidManifest(&mbuf, "1.2.0", "zuer-1.2.0-windows-x64-setup.exe", "windows", "x86_64", 500, "not-a-sha256");
        const s = (kp.sign(m, null) catch unreachable).toBytes();
        try std.testing.expectError(error.InvalidArtifactSha256, verifyAndParseManifest(gpa, m, &s, kset, "1.1.5", tgt));
    }
    // JSON troncato (firmato!) → rifiutato
    {
        const trunc = "{\"schema\":1,\"name\":\"zuer\",\"version\":\"1.2.0\"";
        const s = (kp.sign(trunc, null) catch unreachable).toBytes();
        try std.testing.expectError(error.InvalidJson, verifyAndParseManifest(gpa, trunc, &s, kset, "1.1.5", tgt));
    }
    // JSON enorme → rifiutato PRIMA di verifica/parsing
    {
        const huge = try gpa.alloc(u8, max_manifest_bytes + 1);
        defer gpa.free(huge);
        @memset(huge, ' ');
        const dummy_sig: [64]u8 = @splat(0);
        try std.testing.expectError(error.ManifestTooLarge, verifyAndParseManifest(gpa, huge, &dummy_sig, kset, "1.1.5", tgt));
    }
}

test "stato persistente: data futura, file rovinato, cadenza 24h e 1h" {
    // Orologio nel passato rispetto al timestamp salvato: non blocca per sempre
    const future_st = PersistedState{ .enabled = true, .last_check_s = 2_000_000_000, .last_fail_s = 2_000_000_000 };
    try std.testing.expect(shouldAutoCheck(future_st, 1_700_000_000));

    // Controllo recente (< 24h): non ricontrolla
    const recent_st = PersistedState{ .enabled = true, .last_check_s = 1_700_000_000 };
    try std.testing.expect(!shouldAutoCheck(recent_st, 1_700_000_000 + 3600));
    try std.testing.expect(shouldAutoCheck(recent_st, 1_700_000_000 + check_interval_s));

    // Fallimento recente (< 1h): non riprova prima di 1h
    const fail_st = PersistedState{ .enabled = true, .last_fail_s = 1_700_000_000 };
    try std.testing.expect(!shouldAutoCheck(fail_st, 1_700_000_000 + 600));
    try std.testing.expect(shouldAutoCheck(fail_st, 1_700_000_000 + fail_retry_interval_s));

    // Disabilitato dall'utente
    try std.testing.expect(!shouldAutoCheck(.{ .enabled = false }, 1_700_000_000));

    // File rovinato → valori sicuri di default
    const corrupt = decodeState("enabled=boh\nlast_check=-999\nlast_fail=abc\nskip=non-semver\n\x00\xffspazzatura");
    try std.testing.expect(corrupt.enabled);
    try std.testing.expectEqual(@as(i64, 0), corrupt.last_check_s);
    try std.testing.expectEqual(@as(i64, 0), corrupt.last_fail_s);
    try std.testing.expectEqual(@as(u8, 0), corrupt.skipped_len);

    // Round-trip encode/decode
    var orig = PersistedState{ .enabled = false, .last_check_s = 1_700_000_123, .last_fail_s = 1_700_000_456 };
    orig.setSkippedVersion("1.3.0");
    var ebuf: [256]u8 = undefined;
    const dec = decodeState(encodeState(&ebuf, orig));
    try std.testing.expectEqual(false, dec.enabled);
    try std.testing.expectEqual(@as(i64, 1_700_000_123), dec.last_check_s);
    try std.testing.expectEqual(@as(i64, 1_700_000_456), dec.last_fail_s);
    try std.testing.expect(dec.isSkipped("1.3.0"));
}

test "scambio cartelle con guasto a metà ripristina la versione originale" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);

    // Crea cur/marker ("old") e staged/marker ("new")
    try tmp.dir.createDirPath(io, "Zuer.app");
    try tmp.dir.writeFile(io, .{ .sub_path = "Zuer.app/version.txt", .data = "old" });
    try tmp.dir.createDirPath(io, "staged.app");
    try tmp.dir.writeFile(io, .{ .sub_path = "staged.app/version.txt", .data = "new" });

    const cur_z = try std.fmt.allocPrintSentinel(gpa, "{s}/Zuer.app", .{root_abs}, 0);
    defer gpa.free(cur_z);
    const staged_z = try std.fmt.allocPrintSentinel(gpa, "{s}/staged.app", .{root_abs}, 0);
    defer gpa.free(staged_z);
    const backup_z = try std.fmt.allocPrintSentinel(gpa, "{s}/Zuer.app.backup", .{root_abs}, 0);
    defer gpa.free(backup_z);

    // Inietta fallimento al secondo rename: il rollback deve rimettere Zuer.app ("old") al suo posto.
    const FaultCtx = struct {
        calls: u32 = 0,
        fn op(raw: ?*anyopaque, old_p: [:0]const u8, new_p: [:0]const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == 2) return false;
            return posixRenameOp(null, old_p, new_p);
        }
    };
    var fctx: FaultCtx = .{};
    try std.testing.expectError(error.MoveStagedRolledBack, twoStepSwapWithOps(cur_z, staged_z, backup_z, .{
        .rename_fn = FaultCtx.op,
        .ctx = &fctx,
    }));
    try std.testing.expectEqual(@as(u32, 3), fctx.calls);

    // Zuer.app esiste ancora e contiene "old"
    var rbuf: [16]u8 = undefined;
    const after_fail = try tmp.dir.readFile(io, "Zuer.app/version.txt", &rbuf);
    try std.testing.expectEqualStrings("old", after_fail);

    // Ora lo scambio normale riesce: Zuer.app contiene "new" e backup contiene "old"
    try twoStepSwapPosix(cur_z, staged_z, backup_z);
    const after_ok = try tmp.dir.readFile(io, "Zuer.app/version.txt", &rbuf);
    try std.testing.expectEqualStrings("new", after_ok);
    const backup_ver = try tmp.dir.readFile(io, "Zuer.app.backup/version.txt", &rbuf);
    try std.testing.expectEqualStrings("old", backup_ver);

    // Round-trip file reopen.txt (scrittura e consumo che lo cancella)
    const reopen_z = try std.fmt.allocPrintSentinel(gpa, "{s}/reopen.txt", .{root_abs}, 0);
    defer gpa.free(reopen_z);
    try std.testing.expect(writeReopenPathAt(gpa, reopen_z, "/percorso/di/prova.pdf"));
    const got = consumeReopenPathAt(gpa, reopen_z).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("/percorso/di/prova.pdf", got);
    try std.testing.expect(consumeReopenPathAt(gpa, reopen_z) == null);
}
