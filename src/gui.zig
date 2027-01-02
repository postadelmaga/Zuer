//! zuer-gui — viewer GPU a finestra basato su zrame.
//!
//! Decodifica il file con gli stessi plugin di zuer, poi presenta in una
//! finestra Wayland zrame: le mesh sono rasterizzate dal renderer Vulkan
//! offscreen condiviso (`gpu_renderer.zig`), le immagini e testi sono
//! compositati a CPU; il frame finale RGBA viene inviato a zrame per la presentazione.

const std = @import("std");
const builtin = @import("builtin");
const decoder_mod = @import("decoder.zig");
const scheduler = @import("scheduler.zig");
const table_render = @import("table_render.zig");
// The native video player (libav container/decoding + overlay controls) lives in its own
// module, imported as `videomod` (the local name `vid` is taken by a VideoState pointer in
// the input handler). It owns the conditional libav import; gui.zig calls into it only
// under `if (has_video)`.
const videomod = @import("video.zig");
// Content-kind classification (path/decode → WinKind) + initial window geometry/zoom.
const layout = @import("layout.zig");
const WinKind = layout.WinKind;
const ui_theme = @import("ui_theme.zig");
const theme_pref = @import("theme_pref.zig");
// Stato condiviso dell'app (GuiAppState raggruppato per lock + helper posseduti).
const gui_state_mod = @import("gui_state.zig");
const GuiAppState = gui_state_mod.GuiAppState;
// Navigazione/caricamento latest-wins (navigate/applyDecoded/loadWorker/prefetch).
const nav = @import("nav.zig");
// Callback input zrame (tastiera/rotella/mouse) + comandi di vista.
const input = @import("input.zig");
// Ciclo di rendering offscreen e compositing (thread dedicato).
const render_worker = @import("render_worker.zig");
// Ricerca YouTube (overlay tasto `y`): stato in `yt_state`, logica/yt-dlp in `yt_backend`, UI in `yt_search`.
const yt_state = @import("yt_state.zig");
const yt_backend = @import("yt_backend.zig");
const clipboard = @import("clipboard.zig");
const file_explorer = @import("file_explorer.zig");
const home_mod = @import("home.zig");
const recent_mod = @import("recent.zig");
const search_bar = @import("search_bar.zig");
const unicode_path = @import("unicode_path.zig");
const i18n = @import("i18n.zig");
const crash_log = @import("crash_log.zig");
const crash_report = @import("crash_report.zig");
const updater = @import("updater.zig");
const update_popup = @import("update_popup.zig");
const build_options = @import("build_options");

/// Su Windows l'exe è subsystem GUI: un panic non ha stderr e l'app sparisce
/// muta. Prima del panic di default, lascia una riga in crash.log.
pub const panic = std.debug.FullPanic(panicWithLog);

fn panicWithLog(msg: []const u8, first_trace_addr: ?usize) noreturn {
    crash_log.writeCrash(msg, first_trace_addr orelse @returnAddress());
    std.debug.defaultPanic(msg, first_trace_addr);
}
/// Vulkan mesh/text renderer available (Linux + Windows). Comptime so the GPU code links
/// only when enabled. Distinct from `has_video`: on Windows Vulkan is on but video is off.
const native = build_options.gpu;
/// libav-backed native video player available. Windows + Linux (needs vendored FFmpeg
/// import libs elsewhere). Gates every call into `videomod`'s real player API.
const has_video = build_options.video;
const zrame = @import("zrame");
const zicro = @import("zicro");

/// `on_open_file` di zrame (macOS: Finder/Dock, vedi `file_explorer.openFromSystem`).
/// Un percorso consegnato dal Finder all'avvio si può aprire come l'argomento della
/// riga di comando: un file che esiste (anche con gli accenti in un'altra forma
/// Unicode, se il corrispondente è uno solo) o una cartella con qualcosa da mostrare.
fn launchArgUsable(io: std.Io, gpa: std.mem.Allocator, path: []const u8) bool {
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |st| {
        if (st.kind == .file) return true;
        if (st.kind != .directory) return false;
        const first = nav.resolveInitialFile(io, gpa, path) catch return false;
        defer if (first) |f| gpa.free(f);
        return first != null;
    } else |_| {}
    const eq = unicode_path.findEquivalent(io, gpa, path) catch return false;
    gpa.free(eq);
    return true;
}

fn onKeyWake(win: *zrame.Window, key: u32, key_state: u32, user: ?*anyopaque) void {
    input.keyCallback(win, key, key_state, user);
    if (user) |u| {
        const state: *GuiAppState = @ptrCast(@alignCast(u));
        state.render_wake.notify();
    }
}

fn onTextWake(win: *zrame.Window, bytes: [4]u8, len: u8, user: ?*anyopaque) void {
    input.textCallback(win, bytes, len, user);
    if (user) |u| {
        const state: *GuiAppState = @ptrCast(@alignCast(u));
        state.render_wake.notify();
    }
}

fn onMouseWake(win: *zrame.Window, event: zrame.MouseEvent, user: ?*anyopaque) bool {
    const consumed = input.mouseCallback(win, event, user);
    if (user) |u| {
        const state: *GuiAppState = @ptrCast(@alignCast(u));
        state.render_wake.notify();
    }
    return consumed;
}

fn openFileFromSystem(_: *zrame.Window, path: []const u8, user: ?*anyopaque) void {
    const state: *GuiAppState = @ptrCast(@alignCast(user orelse return));
    file_explorer.openFromSystem(state, path);
    state.render_wake.notify();
}

/// Callback `on_before_compose` sul thread finestra: applica `win.setStyle`
/// prima della composizione quando il render worker o il rilevamento del tema
/// di sistema hanno segnato `style_dirty` (lasciando `on_draw = null` così
/// zrame può usare il passaggio unico vetro+fotogramma).
fn syncStyleBeforeCompose(win: *zrame.Window, user: ?*anyopaque) void {
    const state: *GuiAppState = @ptrCast(@alignCast(user orelse return));
    if (!state.style_dirty.swap(false, .acq_rel)) return;
    gui_state_mod.applyWindowStyle(state, win);
}

/// Rileva il tema di sistema una volta all'avvio fuori dal thread finestra.
/// Se l'utente segue il sistema e il valore differisce da quello iniziale in
/// cache, aggiorna `theme_mode`, segna `style_dirty` e forza il ridisegno.
fn detectThemeWorker(state: *GuiAppState) void {
    const detected = theme_pref.detectSystemTheme(state.gpa) orelse return;
    state.setSystemTheme(detected);
    const eff = theme_pref.recordSystemDefault(state.io, state.gpa, detected);
    if (eff != state.themeMode()) {
        state.theme_mode.store(@backingInt(eff), .release);
        state.style_dirty.store(true, .release);
        state.shared.mutex.lockUncancelable(state.io);
        state.shared.file_changed = true;
        state.shared.mutex.unlock(state.io);
    }
}

/// Presenter dei frame video GPU: il piano dmabuf della finestra. Gli slot 4..7 di
/// zicro (lo 0 è della mesh). Chiamato dal thread del motore video.
fn presentGpuFrame(ctx: *anyopaque, f: *const videomod.GpuFrame) bool {
    const w: *zrame.Window = @ptrCast(@alignCast(ctx));
    return w.presentDmabuf(4 + f.slot, f.fd, f.width, f.height, f.stride, f.fourcc, f.modifier);
}

fn gpuSupports(ctx: *anyopaque, fourcc: u32, modifier: u64) bool {
    const w: *zrame.Window = @ptrCast(@alignCast(ctx));
    return w.dmabufSupported(fourcc, modifier);
}

fn gpuSlotFree(ctx: *anyopaque, slot: u8) bool {
    const w: *zrame.Window = @ptrCast(@alignCast(ctx));
    return w.videoSlotFree(4 + slot);
}

fn hideGpuVideo(ctx: *anyopaque) void {
    const w: *zrame.Window = @ptrCast(@alignCast(ctx));
    w.hideVideo();
}

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// Set a process env var so decoder plugins (loaded in-process) can read it via getenv.
/// `setenv` is POSIX; Windows' CRT spells it `_putenv_s` (which updates the CRT env that
/// `getenv` reads).
fn setEnvVar(name: [*:0]const u8, value: [*:0]const u8) void {
    if (builtin.os.tag == .windows) {
        const putenv_s = struct {
            extern "c" fn _putenv_s(n: [*:0]const u8, v: [*:0]const u8) c_int;
        };
        _ = putenv_s._putenv_s(name, value);
    } else {
        const setenv = struct {
            extern "c" fn setenv(n: [*:0]const u8, v: [*:0]const u8, overwrite: c_int) c_int;
        };
        _ = setenv.setenv(name, value, 1);
    }
}

/// Finestra da chiudere su SIGTERM/SIGINT/SIGHUP (logout, `kill`, Ctrl+C dal
/// terminale): stesso percorso di Esc (fine del loop, `process.exit(0)`)
/// invece della morte per segnale con exit 143.
var term_window: std.atomic.Value(?*zrame.Window) = .init(null);

fn onTermSignal(sig: std.posix.SIG) callconv(.c) void {
    // I processi esterni in corso (pdftoppm, magick, yt-dlp…) stanno in gruppi
    // loro e il segnale del terminale non li raggiunge: li si termina qui.
    // Letture atomiche e `kill`: async-signal-safe.
    decoder_mod.proc.killAll();
    // `requestClose` = un flag e una `write` su eventfd: async-signal-safe.
    if (term_window.load(.acquire)) |w| return w.requestClose();
    // Finestra non ancora creata (il primo decode parte prima): il segnale fa il
    // suo corso. `RESETHAND` ha già rimesso il default, quindi `raise` termina.
    const c = struct {
        extern "c" fn raise(sig: c_int) c_int;
    };
    _ = c.raise(@intCast(@backingInt(sig)));
}

/// Con `null` (all'avvio, prima del primo decode) il segnale termina i processi
/// esterni e poi il processo; con la finestra, la chiude come farebbe Esc.
fn installTermHandlers(win: ?*zrame.Window) void {
    if (comptime builtin.os.tag == .windows) return;
    term_window.store(win, .release);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onTermSignal },
        .mask = std.posix.sigemptyset(),
        // Un secondo segnale torna al comportamento di default: se il loop non
        // risponde, il processo muore comunque.
        .flags = std.posix.SA.RESETHAND,
    };
    inline for (.{ .TERM, .INT, .HUP }) |sig| std.posix.sigaction(sig, &act, null);
}

extern "c" fn mallopt(param: c_int, value: c_int) c_int;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // glibc alza da sé la soglia mmap dopo il primo buffer grande liberato (fino a
    // 32 MB): da lì i buffer di decodifica (pixel, pagine, entry ZIP) finiscono
    // nelle arene dei thread worker, frammentate da allocazioni piccole che restano
    // vive, e la memoria liberata non torna al sistema. Misurato navigando una
    // cartella mista: RSS a regime 88 MB invece di 52. Soglia fissa: i blocchi
    // oltre 256 KB vanno sempre in mmap e tornano al sistema alla free.
    if (comptime builtin.os.tag == .linux and builtin.abi.isGnu()) {
        const M_MMAP_THRESHOLD = -3;
        _ = mallopt(M_MMAP_THRESHOLD, 256 * 1024);
    }

    // Ignora SIGPIPE (solo POSIX): la write libc verso un processo morto (es.
    // `wl-copy` della clipboard) altrimenti ucciderebbe l'intera GUI. Con
    // SIG_IGN la write fallisce con EPIPE e il chiamante la gestisce.
    if (comptime builtin.os.tag != .windows) {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.PIPE, &act, null);
    }

    // Lingua dell'interfaccia decisa UNA volta all'avvio, prima di thread e finestra.
    i18n.init();

    // Comunica ai plugin decoder che siamo in modalità GUI (quindi vogliamo la massima risoluzione possibile)
    setEnvVar("ZUER_GUI", "1");

    // I flussi audio di Zicro (AudioPlayer del tasto `v`, MIDI) si presentano come
    // quelli di mpv (`audio-client-name=zuer`): il volume ricordato dal mixer di
    // sistema è uno solo e non salta passando da un motore all'altro.
    zicro.audio_device.setAppId("zuer");

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Worker condivisi per il lavoro CPU (texture GLB, miniature, scritture di
    // cache): partono pigri al primo task. Il deinit gira PRIMA della chiusura
    // dei plugin (defer in ordine inverso), così nessun worker esegue codice
    // di un .so già chiuso. In pratica l'uscita è `process.exit(0)`.
    installTermHandlers(null);
    scheduler.initGlobal(io, .{});
    defer decoder_mod.closePluginCache(gpa);
    defer scheduler.deinitGlobal();

    // Se l'avvio precedente è finito in panic, propone l'issue GitHub
    // precompilata aprendo il browser (vedi crash_report.zig). Su thread:
    // legge il crash log e fa l'handoff al browser, mai bloccare l'avvio.
    if (std.Thread.spawn(.{}, crash_report.maybeReport, .{ io, gpa })) |t| t.detach() else |_| {}

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.skip();
    // -f/--follow: modalità "tail -f" — sorveglia la crescita del file di testo
    // e tiene lo scroll agganciato al fondo (vedi followPoll).
    var follow = false;
    var test_auto_apply = false;
    var arg_path_opt: ?[]const u8 = null;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            std.debug.print("zuer-gui {s}\n", .{build_options.version});
            return;
        } else if (std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "--follow")) {
            follow = true;
        } else if (build_options.update_test_hooks and std.mem.eql(u8, a, "--test-update-apply")) {
            test_auto_apply = true;
        } else if (builtin.os.tag == .macos and std.mem.startsWith(u8, a, "-psn_")) {
            // Numero di processo che i macOS più vecchi passano ai lanci dal Finder.
        } else if (builtin.os.tag == .macos and std.mem.startsWith(u8, a, "-NS")) {
            // `-NSChiave valore`: dominio argomenti di NSUserDefaults, letto da AppKit
            // (`-NSOpen <file>` arriva poi a `on_open_file`), non un file da aprire.
            _ = args.next();
        } else if (arg_path_opt == null) {
            arg_path_opt = a;
        }
    }
    // macOS, lancio dal Finder (doppio clic, "Apri con", trascinamento sull'icona):
    // il file non è in argv, arriva come Apple Event a lancio finito. Lo si chiede a
    // Zicro PRIMA di creare la finestra, così l'avvio è uguale a quello con un
    // argomento: finestra già della forma del file, niente ricerca YouTube aperta e
    // poi sostituita. Gli altri file (più di uno, o arrivati dopo) li apre
    // `on_open_file` come prima.
    var launch_files: [][]u8 = &.{};
    defer {
        for (launch_files) |f| gpa.free(f);
        gpa.free(launch_files);
    }
    // Un file che non si apre come un argomento (inesistente, nome ambiguo, cartella
    // vuota, il bundle .app che Darling consegna se si lancia l'app senza file) passa
    // invece, a finestra creata, da `on_open_file`: lì il caso ha il suo messaggio.
    var launch_deferred: ?[]const u8 = null;
    if (comptime builtin.os.tag == .macos) {
        if (arg_path_opt == null) {
            launch_files = zicro.window.Window.launchFiles(gpa, 1500);
            if (launch_files.len > 0) {
                if (launchArgUsable(io, gpa, launch_files[0])) arg_path_opt = launch_files[0] else launch_deferred = launch_files[0];
            }
        }
    }
    // Riapertura del file aperto dopo un aggiornamento in-app (#90): il percorso
    // passa dal file di stato nella cartella degli aggiornamenti, mai da argv.
    // Consumato sempre all'avvio così un residuo non sorprende un lancio successivo.
    var reopen_after_update: ?[]u8 = null;
    defer if (reopen_after_update) |p| gpa.free(p);
    if (updater.reopenStatePath(gpa)) |rp| {
        defer gpa.free(rp);
        reopen_after_update = updater.consumeReopenPathAt(gpa, rp);
    }
    if (arg_path_opt == null) {
        if (reopen_after_update) |p| {
            if (launchArgUsable(io, gpa, p)) arg_path_opt = p;
        }
    }

    // Senza argomenti (scorciatoia di sistema, lancio dal menu: KDE non espande
    // %f): parte sempre la schermata iniziale (#88), sia con sia senza player
    // video. Con `launch_deferred` (macOS Finder su un percorso non apribile)
    // non si mostra la schermata iniziale per evitare un lampeggio prima del
    // messaggio di `openFromSystem`.
    const empty_start = arg_path_opt == null;
    const home_start = arg_path_opt == null and launch_deferred == null;
    const arg_path = arg_path_opt orelse "";
    // Link YouTube come argomento: niente risoluzione file — si apre
    // direttamente lo stream nel player nativo (yt-dlp risolve titolo e URL su
    // un thread mentre il worker mostra lo spinner, vedi openById più sotto).
    const yt_id: ?[]const u8 = if (has_video and !empty_start) yt_state.videoIdFromUrl(arg_path) else null;
    const arg_stat_kind: ?std.Io.File.Kind = if (!empty_start and yt_id == null) blk: {
        if (std.Io.Dir.cwd().statFile(io, arg_path, .{})) |st| break :blk st.kind else |_| break :blk null;
    } else null;
    const arg_is_dir = arg_stat_kind == .directory;
    const arg_is_regular = arg_stat_kind == .file;
    // Se l'argomento è una cartella, apri il primo file: la navigazione con le
    // frecce (e il prefetch) permette di sfogliare tutti i file della cartella.
    const file_path = if (empty_start or yt_id != null)
        try gpa.dupe(u8, arg_path)
    else
        (nav.resolveInitialFile(io, gpa, arg_path) catch |e| {
            std.debug.print("Impossibile accedere a '{s}': {s}\n", .{ arg_path, @errorName(e) });
            std.process.exit(1);
        }) orelse {
            std.debug.print("La cartella '{s}' non contiene file da mostrare.\n", .{arg_path});
            std.process.exit(1);
        };
    defer gpa.free(file_path);

    // Decodifica differita: la finestra deve apparire SUBITO. I file grandi (o i
    // PDF, che lanciano processi esterni) si decodificano su un thread di
    // background mentre il worker mostra uno spinner; i file piccoli si
    // decodificano qui sotto in modo sincrono, così la finestra può ancora
    // dimensionarsi sull'immagine (nessuna regressione di sizing).
    const clean_path = decoder_mod.stripFragment(file_path);
    var loader_threshold_mb: u64 = 4;
    if (getenv("ZUER_LOADER_MB")) |v| {
        if (std.fmt.parseInt(u64, std.mem.span(v), 10)) |mb| {
            loader_threshold_mb = mb;
        } else |_| {}
    }
    // Un link YouTube resta in "loading" (spinner) finché openWorker non
    // installa lo stream (o mostra l'errore nell'overlay di ricerca).
    var loading = yt_id != null or gui_state_mod.isPdfPath(file_path);
    if (std.Io.Dir.cwd().statFile(io, clean_path, .{})) |st| {
        if (st.size >= loader_threshold_mb * 1024 * 1024) loading = true;
    } else |_| {}
    // Immagini, video e mesh: SEMPRE in background, la finestra deve apparire
    // subito. La forma giusta la si conosce comunque: per le immagini si leggono
    // le dimensioni dal solo header (PNG/JPEG/GIF/BMP/WebP), per video e mesh
    // basta la stima per tipo (il decode poi chiama `resizeToContent`). Prima
    // un JPEG piccolo teneva lo schermo vuoto per tutto il decode e un MP4 per
    // dlopen di libav + probe + primo frame (~440 ms), tutto sul thread main.
    // I MIDI suonano nel player solo-audio come gli mp3: stessa forma di finestra.
    const ext_kind: WinKind = layout.winKindFromExt(file_path);
    var header_dims: ?layout.ImageDims = null;
    if (!empty_start and yt_id == null and (ext_kind == .image or ext_kind == .video or (has_video and ext_kind == .audio) or ext_kind == .mesh)) {
        loading = true;
        if (ext_kind == .image) header_dims = layout.imageDimsFromFile(gpa, clean_path);
    }

    // Tema iniziale sincrono da `<cache>/tema` (<0,1 ms): la finestra nasce già
    // nel tema giusto senza lampeggiare da scuro a chiaro.
    const initial_theme = theme_pref.initialMode(io, gpa);

    // Stato dell'app posseduto da un'unica struct (vedi gui_state.zig): i campi
    // partono dai default dichiarati lì; qui si impostano solo quelli calcolati
    // (percorso iniziale, spinner iniziale, motore di resa testo). I worker e i
    // callback ricevono `*GuiAppState`.
    var gui_state = GuiAppState{
        .gpa = gpa,
        .io = io,
        .follow = follow,
        .theme_mode = .init(@backingInt(initial_theme)),
        .glass_mode = .init(@backingInt(initial_theme)),
        .shared = .{
            .loading = loading,
            .opened_as_dir = arg_is_dir,
        },
    };
    if (file_path.len > 0) {
        gui_state.shared.setSourceLocked(gpa, .{ .file = try gpa.dupe(u8, file_path) });
    }
    if (empty_start) {
        gui_state.shared.is_text = false;
    }
    // Contenuto decodificato: parte come testo vuoto (placeholder, deinit no-op)
    // e viene sostituito da `applyDecoded` — sul thread di decodifica o qui sotto.
    defer gui_state.shared.decoded.deinit(gpa);
    defer gui_state_mod.restoreFollowBackingLocked(&gui_state);
    defer gui_state.follow_watcher.deinit(io, gpa);
    defer gui_state_mod.freeRetiredDecoded(gpa, &gui_state.shared.decoded_retired);
    defer gui_state.shared.static_pin_pool.deinit(gpa);
    defer search_bar.deinit(&gui_state);
    defer gui_state_mod.deinitLinkState(&gui_state);
    defer gpa.free(gui_state.shared.tab_bar.rgba);
    defer if (gui_state.shared.stage_opt) |*s| s.buffer.deinit(gpa);

    // Renderer Vulkan Offscreen (nessuna estensione swapchain WSI richiesta): init
    // LAZY alla prima mesh/voxel/testo-GPU (`ensureRendererLocked`) — instance,
    // device e pipeline non pesano più sull'avvio di testo/immagini CPU.
    defer if (native and gui_state.renderer_ready) {
        if (gui_state.image_gpu.ready) gui_state.image_gpu.deinit(&gui_state.renderer);
        gui_state.renderer.deinit();
    };

    defer gpa.free(gui_state.shared.static_rgba);
    defer gui_state.shared.mips.deinit(gpa);
    // Registrata PRIMA di freeTextDoc (LIFO): i layout prendono in prestito i
    // Raster dalla cache, che va liberata dopo di loro.
    defer gui_state.raster_cache.deinit(gpa);
    defer gui_state.md_parsed.deinit();
    defer gui_state_mod.freeTextDoc(&gui_state);
    defer if (has_video) gui_state.video.deinit();
    defer gui_state.shared.yt.deinit(gpa);
    defer file_explorer.deinit(&gui_state);
    defer home_mod.deinit(&gui_state);
    defer if (gui_state.shared.av_src_video) |s| gpa.free(s);
    defer if (gui_state.shared.av_src_audio) |s| gpa.free(s);

    defer {
        gui_state.shared.source.deinit(gpa);
        gpa.free(gui_state.list_dir);
        for (gui_state.file_list.items) |f| gpa.free(f);
        gui_state.file_list.deinit(gpa);
        for (gui_state.shared.text_lines.items) |l| gpa.free(l);
        gui_state.shared.text_lines.deinit(gpa);
        // Svuota la cache di prefetch e i percorsi desiderati.
        var pit = gui_state.pf.cache.iterator();
        while (pit.next()) |e| {
            gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(gpa);
        }
        gui_state.pf.cache.deinit(gpa);
        for (gui_state.pf.want) |w| if (w) |x| gpa.free(x);
    }
    // Con un URL (o all'avvio "da zero") non c'è cartella da sfogliare.
    if (yt_id == null and !empty_start) try nav.initFileList(&gui_state);

    // File piccolo: decodifica sincrona prima di creare la finestra, così può
    // dimensionarsi sull'immagine. I file grandi restano placeholder (spinner)
    // e vengono decodificati sul thread di background più sotto.
    if (!empty_start and !gui_state.shared.loading) {
        var d = decoder_mod.decode(file_path, io, gpa);
        if (d == .err) {
            std.debug.print("Errore: {s}\n", .{d.err});
            d.deinit(gpa);
            std.process.exit(1);
        }
        nav.applyDecoded(&gui_state, d, .{}, file_path, null) catch |e| {
            std.debug.print("Errore inizializzazione file: {s}\n", .{@errorName(e)});
            std.process.exit(1);
        };
    }

    var composited_rgba: []align(4) u8 = &.{};
    defer gpa.free(composited_rgba);

    // File iniziale pesante (immagini, video, PDF, file grandi): la decodifica parte
    // SUBITO su un thread, prima della finestra, e main aspetta un attimo che ne
    // esca la forma (`nav.awaitWindow`). Se arriva in tempo la finestra nasce già
    // della taglia giusta e col contenuto pronto, senza spinner né ridimensionamento
    // visibile; altrimenti nasce sulla stima e si adatta dopo, come prima.
    // Il thread installa il contenuto solo a finestra creata (`nav.windowReady`).
    // Va gioinato prima dei defer che liberano lo stato.
    const initial_loading = gui_state.shared.loading;
    var decode_thread: ?std.Thread = null;
    defer if (decode_thread) |t| t.join();
    var early_size: u64 = 0;
    if (yt_id == null and !empty_start and initial_loading) {
        decode_thread = try std.Thread.spawn(.{}, nav.decodeInitial, .{ &gui_state, file_path, gui_state.nav.gen });
        var wait_ms: u32 = 600;
        if (getenv("ZUER_SHOW_WAIT_MS")) |v| wait_ms = std.fmt.parseInt(u32, std.mem.span(v), 10) catch wait_ms;
        var waited: u32 = 0;
        while (waited < wait_ms) : (waited += 4) {
            early_size = gui_state.startup.size.load(.acquire);
            if (early_size != 0) break;
            io.sleep(.fromMilliseconds(4), .awake) catch {};
        }
    }

    // Proporzioni intelligenti per tipo di contenuto: nel percorso sincrono il
    // tipo è già noto dal decoded; in quello async (spinner) si stima
    // dall'estensione, così la finestra nasce già con la forma giusta.
    // Le estensioni video usano SEMPRE il player nativo: l'union `Decoded` non ha
    // variante video (il decoder media ritorna solo un poster `.image`), quindi
    // `winKindFromDecoded` classificherebbe un video come immagine e `setupVideo`
    // non partirebbe mai (video fermo sul poster). L'estensione ha la priorità.
    const win_kind: WinKind = if (empty_start)
        .generic // finestra widescreen neutra per la schermata iniziale
    else if (yt_id != null or ext_kind == .video)
        .video
    else if (has_video and ext_kind == .audio)
        .audio
    else if (initial_loading)
        layout.winKindFromExt(file_path)
    else
        layout.winKindFromDecoded(&gui_state.shared.decoded);

    // Video: il container libav si apre sul thread di decode iniziale
    // (`decodeInitial` → `prepareFor`, fuori lock) e `applyDecoded` lo installa;
    // qui la finestra nasce subito con lo spinner. (Per i link YouTube lo fa
    // openWorker dopo la risoluzione yt-dlp.)
    // Per le tabelle (percorso sincrono) la finestra si dimensiona sulla larghezza
    // reale delle colonne, non su un valore fisso.
    var tbl_w: u32 = 0;
    var tbl_h: u32 = 0;
    if (!initial_loading and (gui_state.shared.decoded == .csv or gui_state.shared.decoded == .workbook)) {
        const csv0 = switch (gui_state.shared.decoded) {
            .csv => |c| c,
            .workbook => |w| w.activeCsv(),
            else => unreachable,
        };
        if (table_render.naturalSize(gpa, csv0, 14)) |ns| {
            tbl_w = @intCast(ns.w);
            tbl_h = @intCast(ns.h);
        } else |_| {}
    }
    const size_w = if (win_kind == .table) tbl_w else if (header_dims) |hd| hd.w else gui_state.shared.static_w;
    const size_h = if (win_kind == .table) tbl_h else if (header_dims) |hd| hd.h else gui_state.shared.static_h;
    // Dimensioni certe già usate per la finestra → `decodeInitial` non deve
    // ridimensionarla di nuovo dopo l'apply (niente salto visibile).
    // (Documenti di testo: la forma A4 è già quella definitiva. I PDF invece si
    // adattano all'aspetto reale della pagina appena decodificata, come le immagini.)
    gui_state.initial_size_known = header_dims != null or !initial_loading or
        (ext_kind != .image and ext_kind != .video and ext_kind != .mesh and !gui_state_mod.isPdfPath(file_path));
    // Contenuto piccolo → zoom iniziale un po' più grande, finestra aderente al
    // contenuto zoomato (stessa euristica della navigazione).
    const az0 = layout.autoZoomForContent(win_kind, size_w, size_h);
    // Immagini: la finestra è già dimensionata sul contenuto ingrandito e il
    // compose scala rispetto al FIT della finestra → passare anche `zoom = az`
    // raddoppierebbe l'ingrandimento (≈ az², immagine croppata all'apertura).
    // Il fit sulla finestra ingrandita realizza da solo l'auto-zoom.
    gui_state.shared.zoom = if (win_kind == .image) 1.0 else az0;
    var win_size = layout.initialWindowSize(win_kind, layout.scaleDim(size_w, az0), layout.scaleDim(size_h, az0));
    // Forma reale già pubblicata dal decode iniziale: vince sulla stima.
    if (early_size != 0) {
        win_size = .{ .w = @intCast(early_size >> 32), .h = @truncate(early_size) };
        gui_state.shared.zoom = @bitCast(gui_state.startup.zoom_bits.load(.acquire));
        gui_state.initial_size_known = true;
    }
    if (getenv("ZUER_TRACE") != null)
        std.debug.print("[trace] finestra {d}x{d} ({s})\n", .{ win_size.w, win_size.h, if (early_size != 0) "forma del contenuto" else if (gui_state.initial_size_known) "dimensioni note" else "stima" });
    // Anche se la finestra non si crea, il thread di decode non deve restare
    // fermo ad aspettarla (il join qui sopra non tornerebbe più).
    errdefer nav.windowReady(&gui_state);
    const win = try zrame.Window.init(gpa, .{
        .title = "zuer-gui",
        .app_id = "it.zuer.gui",
        .width = win_size.w,
        .height = win_size.h,
        .on_before_compose = syncStyleBeforeCompose,
        .on_key = onKeyWake,
        .on_text = onTextWake,
        .on_mouse = onMouseWake,
        .on_open_file = openFileFromSystem,
        .user = &gui_state,
        .style = gui_state_mod.minimalFrame(zrame.Style.fluent(), ui_theme.get(initial_theme)),
        // Esc lo gestisce Zuer (`input.keyCallback`): chiude prima popup, overlay,
        // schermo intero e voce d'archivio, e solo alla fine la finestra.
        .close_on_esc = false,
        // Il menu del tasto destro lo disegna Zuer (`context_menu.zig`).
        .context_menu = false,
        // Il piano video (dmabuf) è scalato dal compositor al fit-rect, centrato:
        // coincide col frame che la GUI compone sopra (controlli, overlay) anche
        // quando la sua taglia di render è minore (sorgente piccola a schermo intero).
        .video_fit = .contain,
    });
    defer win.deinit();
    // `ZUER_VIDEO_PLANE=0`: niente piano dmabuf, frame video sul percorso CPU
    // (diagnostica, o un compositor che lo accetta ma lo mostra male).
    if (comptime has_video) {
        const off = if (getenv("ZUER_VIDEO_PLANE")) |v| v[0] == '0' else false;
        if (!off) videomod.setPresenter(.{ .ctx = win, .present = presentGpuFrame, .slot_free = gpuSlotFree, .hide = hideGpuVideo, .supports = gpuSupports });
    }
    // La navigazione con le frecce usa la finestra per animare il resize sul
    // contenuto. Impostata prima di `win.run()` (dove partono le callback).
    gui_state.win = win;
    nav.windowReady(&gui_state);
    // Aggiornamento automatico (#90): lock istanza, pulizia residui, controllo ritardato.
    update_popup.initStartup(&gui_state, test_auto_apply);
    defer update_popup.deinit(&gui_state);
    // Rilevamento del tema di sistema fuori dal thread finestra (scadenza breve).
    if (std.Thread.spawn(.{}, detectThemeWorker, .{&gui_state})) |t| t.detach() else |_| {}
    if (home_start) {
        home_mod.open(&gui_state);
    } else if (launch_deferred) |p| {
        file_explorer.openFromSystem(&gui_state, p);
    } else if (yt_id == null and (arg_is_dir or arg_is_regular)) {
        // Registra nei recenti l'argomento aperto di proposito (file regolare
        // o cartella, mai FIFO/dispositivi) in background, senza rallentare l'avvio.
        home_mod.recordAsync(&gui_state, if (arg_is_dir) arg_path else file_path, arg_is_dir);
    }

    // Spawna il thread lavoratore per il rendering offscreen e compositing
    const thread = try std.Thread.spawn(.{}, render_worker.renderWorker, .{ win, &gui_state, &composited_rgba });
    defer thread.join();
    defer gui_state.render_wake.notify();

    if (yt_id) |vid| {
        // Link YouTube: risoluzione yt-dlp + apertura container su un thread
        // detached (stesso percorso di Invio nell'overlay di ricerca); un
        // eventuale errore compare nell'overlay al posto dello spinner.
        gui_state.shared.mutex.lockUncancelable(io);
        yt_backend.openById(&gui_state, vid);
        gui_state.shared.mutex.unlock(io);
    }

    // Thread di prefetch dei file adiacenti (navigazione istantanea). Il suo
    // defer è registrato DOPO quello che libera la cache → viene eseguito PRIMA:
    // il thread è fermato e gioinato prima che la cache venga distrutta.
    const prefetch_thread = try std.Thread.spawn(.{}, nav.prefetchWorker, .{&gui_state});
    defer {
        gui_state.pf.mutex.lockUncancelable(io);
        gui_state.pf.stop = true;
        gui_state.pf.mutex.unlock(io);
        gui_state.pf.cond.signal(io);
        prefetch_thread.join();
    }

    // Loader thread della navigazione async (cache-miss): fermato e gioinato prima
    // che lo stato condiviso venga distrutto (defer registrato dopo → esegue prima).
    const load_thread = try std.Thread.spawn(.{}, nav.loadWorker, .{&gui_state});
    defer {
        gui_state.nav.mutex.lockUncancelable(io);
        gui_state.nav.stop = true;
        gui_state.nav.mutex.unlock(io);
        gui_state.nav.cond.signal(io);
        load_thread.join();
        if (gui_state.nav.req) |x| gpa.free(x);
    }
    // Percorso sincrono: il file iniziale è già pronto → precarica subito i
    // vicini. (Nel percorso async lo fa `decodeInitial` dopo aver installato
    // il contenuto, per non decodificare in parallelo al decode iniziale.)
    if (!empty_start and !initial_loading) nav.schedulePrefetchAround(&gui_state);

    installTermHandlers(win);
    // Un errore della connessione col compositor (anche uno di protocollo, che
    // libwayland ha già stampato) non è una chiusura dell'utente: si dice e si
    // esce con 1, non con 0 come prima.
    var code: u8 = 0;
    win.run() catch |e| {
        std.log.err("zuer: la finestra si è chiusa per un errore ({s})", .{@errorName(e)});
        code = 1;
    };
    // Registra nei recenti il file mostrato alla chiusura (solo file reali su
    // disco, mai YouTube/errori/schermata iniziale; per una cartella aperta come
    // tale senza navigare altrove resta registrata la sola cartella).
    {
        gui_state.shared.mutex.lockUncancelable(io);
        const exit_path: ?[]u8 = if (gui_state.shared.source == .file and
            !gui_state.shared.home.isActive() and
            !gui_state.shared.opened_as_dir and
            gui_state.shared.current_file_path.len > 0)
            (gpa.dupe(u8, gui_state.shared.current_file_path) catch null)
        else
            null;
        gui_state.shared.mutex.unlock(io);
        if (exit_path) |p| {
            defer gpa.free(p);
            recent_mod.recordDefault(io, gpa, p, false);
        }
    }
    // Esc/chiusura: esci SUBITO. NON aspettare il join dei thread di decode: possono
    // essere dentro una decodifica non interrompibile in un plugin .so, e attenderli
    // renderebbe Esc lento. Un viewer non ha stato da salvare; il SO libera
    // memoria/GPU/fd e la disconnessione Wayland fa sparire la finestra all'istante.
    // `_exit`, non `exit`: `exit` esegue i distruttori delle librerie (mesa, libmpv)
    // mentre i loro thread stanno ancora lavorando, e chiudendo con un video in
    // riproduzione uno di quei thread andava in segfault. Non c'è nulla da salvare,
    // quindi niente distruttori.
    // Unica attesa: una copia negli appunti appena chiesta (Ctrl+C e subito Esc).
    clipboard.waitCopies(io);
    // Ferma il thread di eventuali immagini animate prima di chiudere il processo.
    // Quello di `-f` no: può essere fermo su un disco di rete, e finisce col processo.
    gui_state.anim.stop(io, gpa);
    // Ferma subito qualsiasi controllo/download di aggiornamento prima di killAll.
    gui_state.update_rt.stop.store(true, .release);
    gui_state.update_rt.cancel.store(true, .release);
    // Un decode ancora in corso può avere un processo esterno vivo: non deve
    // sopravvivere alla finestra.
    decoder_mod.proc.killAll();
    if (comptime builtin.link_libc and builtin.os.tag != .windows) std.c._exit(code);
    std.process.exit(code);
}
