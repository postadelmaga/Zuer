//! Percorso GPU 2D per immagini opache e pagine PDF su Linux/Wayland (#81).
//!
//! Carica l'immagine sorgente e i suoi livelli `MipChain` in una texture Vulkan
//! `R8G8B8A8_UNORM` (una volta per `TexKey`), poi disegna zoom, pan, rotazione,
//! angoli arrotondati e margini vetro in uno slot dmabuf libero (slot 1..3 di
//! `zrame.Window`, mai uno slot ancora in lettura dal compositor). Il piano è
//! grande quanto l'area contenuto: KWin sfoca lo sfondo anche dietro il piano
//! dmabuf, quindi i margini restano coerenti col vetro senza ridipingere il parent.
//!
//! Sincronizzazione Vulkan (`r.cmd_pool` e `r.queue`):
//! - `r.cmd_pool` e `r.queue` NON sono thread-safe in Vulkan: ogni chiamata che
//!   li tocca (`ImageGpu.init`, `commitUpload`, `render`, `deinit`, così come
//!   `Renderer.setMesh`/`render`/`renderVoxel` per le mesh) gira ESCLUSIVAMENTE
//!   sotto `state.renderer_mutex` (e MAI con `state.shared.mutex`).
//! - `prepareUpload` esegue allocazioni `VkDevice` e `@memcpy` sullo staging
//!   buffer FUORI da `renderer_mutex`, protetto da `state.renderer_device_users`
//!   così `r.device` non viene mai distrutto durante lo staging; non tocca mai
//!   `r.cmd_pool` né `r.queue`.
//! Un guasto qui non spegne mai il 3D: il chiamante ripiega silenziosamente su `composeFrame`.

const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu_renderer.zig");
const vk = @import("renderer/vk.zig");
const vk_loader = @import("renderer/vk_loader.zig");
const vk_pipelines = @import("renderer/vk_pipelines.zig");
const compose = @import("compose.zig");
const aspect_fit = @import("aspect_fit.zig");
const zrame = @import("zrame");

const vert_spv = @embedFile("image2d_vert_spv");
const frag_spv = @embedFile("image2d_frag_spv");

/// Primo slot zrame dedicato alle immagini GPU (0 = mesh, 4..7 = mpv).
pub const slot_base: u8 = 1;
pub const slot_count: usize = 3;
/// Maschera bit degli slot dedicati alle immagini GPU (bit 1..3 = 0b0000_1110),
/// passata a `zrame.Window.releaseVideoSlots` per distruggere solo i `wl_buffer`
/// delle immagini nel compositor senza toccare mesh (0) né mpv (4..7).
pub const slot_mask: u8 = ((@as(u8, 1) << slot_count) - 1) << slot_base;

/// Tetto di memoria per la texture sorgente + mip (128 MiB): oltre si resta su CPU.
pub const max_tex_bytes: u64 = 128 * 1024 * 1024;

/// Soglia di attivazione predefinita: finestra ≥ 1 MP (es. 1080p/4K) oppure
/// sorgente ≥ 4 MP. Sotto soglia le finestre piccole su foto piccole restano
/// in CPU senza inizializzare Vulkan né allocare VRAM.
pub const min_win_px: u64 = 1_000_000;
pub const min_src_px: u64 = 4_000_000;

pub fn meetsThreshold(win_w: u32, win_h: u32, src_w: u32, src_h: u32) bool {
    return @as(u64, win_w) * win_h >= min_win_px or @as(u64, src_w) * src_h >= min_src_px;
}

/// Chiave della texture residente in VRAM, analoga a `MipChain`: cambia al cambio
/// file, pagina PDF, hi-res (#73) e riallocazione anche allo stesso indirizzo.
pub const TexKey = struct {
    serial: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    ptr: usize = 0,

    pub fn eql(a: TexKey, b: TexKey) bool {
        return a.serial == b.serial and a.w == b.w and a.h == b.h and a.ptr == b.ptr;
    }
};

/// Buffer `static_rgba` o `MipChain` parcheggiato finché un upload GPU fuori
/// lock tiene un pin attivo sui pixel dell'immagine.
pub const RetiredStatic = struct {
    rgba: []align(4) u8 = &.{},
    mips: compose.MipChain = .{},
};

/// Coda di parcheggio per `static_rgba`/`mips` pinnati fuori da `shared.mutex`:
/// `pin` riserva in anticipo i 2 posti (`rgba` + `mips`) in `retired`, così
/// `retireOrFreeRgba` e `retireOrReleaseMips` non possono mai fallire su OOM
/// né perdere buffer. I buffer non pinnati vengono liberati subito.
pub const StaticPinPool = struct {
    const Entry = struct {
        rgba_ptr: usize = 0,
        mips_ptr: usize = 0,
    };

    count: u32 = 0,
    pins: std.ArrayList(Entry) = .empty,
    retired: std.ArrayList(RetiredStatic) = .empty,

    pub fn deinit(self: *StaticPinPool, gpa: std.mem.Allocator) void {
        self.pins.deinit(gpa);
        freeRetiredList(gpa, &self.retired);
    }

    pub fn pin(self: *StaticPinPool, gpa: std.mem.Allocator, rgba: []const u8, mips: *const compose.MipChain) !void {
        const rgba_ptr: usize = if (rgba.len > 0) @intFromPtr(rgba.ptr) else 0;
        const mips_ptr: usize = if (mips.n > 1) @intFromPtr(mips.levels[1].ptr) else 0;
        // Riserva i posti prima di toccare lo stato: su OOM non lascia pin appesi.
        try self.retired.ensureUnusedCapacity(gpa, 2);
        try self.pins.append(gpa, .{ .rgba_ptr = rgba_ptr, .mips_ptr = mips_ptr });
        self.count += 1;
    }

    pub fn retireOrFreeRgba(self: *StaticPinPool, gpa: std.mem.Allocator, buf: []align(4) u8) void {
        if (buf.len == 0) return;
        const ptr = @intFromPtr(buf.ptr);
        var pinned = false;
        for (self.pins.items) |*p| {
            if (p.rgba_ptr == ptr) {
                p.rgba_ptr = 0;
                pinned = true;
            }
        }
        if (pinned) {
            self.retired.appendAssumeCapacity(.{ .rgba = buf });
        } else {
            gpa.free(buf);
        }
    }

    pub fn retireOrReleaseMips(self: *StaticPinPool, gpa: std.mem.Allocator, mips: *compose.MipChain) void {
        if (mips.n <= 1) {
            mips.release(gpa);
            return;
        }
        const ptr = @intFromPtr(mips.levels[1].ptr);
        var pinned = false;
        for (self.pins.items) |*p| {
            if (p.mips_ptr == ptr) {
                p.mips_ptr = 0;
                pinned = true;
            }
        }
        if (pinned) {
            self.retired.appendAssumeCapacity(.{ .mips = mips.* });
            mips.* = .{};
        } else {
            mips.release(gpa);
        }
    }

    pub fn unpinTakeRetired(self: *StaticPinPool) std.ArrayList(RetiredStatic) {
        std.debug.assert(self.count > 0);
        self.count -= 1;
        if (self.count == 0) {
            self.pins.clearRetainingCapacity();
            if (self.retired.items.len > 0) {
                const taken = self.retired;
                self.retired = .empty;
                return taken;
            }
        }
        return .empty;
    }

    pub fn freeRetiredList(gpa: std.mem.Allocator, list: *std.ArrayList(RetiredStatic)) void {
        for (list.items) |*item| {
            if (item.rgba.len > 0) gpa.free(item.rgba);
            item.mips.deinit(gpa);
        }
        list.deinit(gpa);
    }
};

/// Selezione round-robin pura fra gli slot dmabuf `slot_base .. slot_base + slot_count - 1`:
/// sceglie solo uno slot libero (mai due scrittori o riscrittura di un buffer tenuto
/// dal compositor), e consente il rilascio incrementale dei soli slot già liberati.
pub const SlotRing = struct {
    next_hint: usize = 0,

    pub fn pickFree(self: *SlotRing, ctx: anytype, isFreeFn: fn (@TypeOf(ctx), u8) bool) ?usize {
        for (0..slot_count) |k| {
            const idx = (self.next_hint + k) % slot_count;
            if (isFreeFn(ctx, @intCast(slot_base + idx))) {
                self.next_hint = (idx + 1) % slot_count;
                return idx;
            }
        }
        return null;
    }
};

pub const ImagePush = extern struct {
    win_w: u32,
    win_h: u32,
    fit_x: i32,
    fit_y: i32,
    fit_w: u32,
    fit_h: u32,
    mip_w: u32,
    mip_h: u32,
    mip_level: i32,
    rotation: u32,
    nearest: u32,
    corner_radius: f32,
    glass_r: f32,
    glass_g: f32,
    glass_b: f32,
    glass_a: f32,
    sheen: f32,
    _pad: u32 = 0,
};

pub const RenderParams = struct {
    win_w: u32,
    win_h: u32,
    src_w: u32,
    src_h: u32,
    rotation: u2,
    view_zoom: f32,
    pan_x: f32,
    pan_y: f32,
    corner_radius: f32,
    glass_r: f32,
    glass_g: f32,
    glass_b: f32,
    glass_a: f32,
    sheen: f32,
};

pub const MipSnapshot = struct {
    key: TexKey,
    levels: [compose.MipChain.max_levels][]const u8 = @splat(&.{}),
    ws: [compose.MipChain.max_levels]u32 = @splat(0),
    hs: [compose.MipChain.max_levels]u32 = @splat(0),
    n: u8 = 0,

    pub fn fromMipChain(src: []const u8, w: u32, h: u32, serial: u32, mc: *const compose.MipChain) MipSnapshot {
        var s = MipSnapshot{
            .key = .{ .serial = serial, .w = w, .h = h, .ptr = @intFromPtr(src.ptr) },
        };
        if (mc.n > 0 and mc.src_ptr == src.ptr and mc.ws[0] == w and mc.hs[0] == h) {
            s.levels = mc.levels;
            s.ws = mc.ws;
            s.hs = mc.hs;
            s.n = mc.n;
        } else {
            s.levels[0] = src;
            s.ws[0] = w;
            s.hs[0] = h;
            s.n = 1;
        }
        return s;
    }

    pub fn totalBytes(self: *const MipSnapshot) u64 {
        var tot: u64 = 0;
        var i: usize = 0;
        while (i < self.n) : (i += 1) {
            tot += @as(u64, self.ws[i]) * self.hs[i] * 4;
        }
        return tot;
    }
};

pub const RenderResult = union(enum) {
    /// Nessuno dei 3 slot è libero: il compositor sta ancora leggendo tutti.
    busy,
    /// Render completato e fence attesa: pronto per `presentDmabuf`.
    ready: struct {
        slot: u8,
        fd: i32,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        modifier: u64,
        gpu_ns: u64,
    },
};

/// Risorse Vulkan preparate fuori da `renderer_mutex` da `prepareUpload` e
/// pronte per la sola copia su coda GPU in `commitUpload` (sotto `renderer_mutex`).
pub const StagedUpload = struct {
    key: TexKey = .{},
    ws: [compose.MipChain.max_levels]u32 = @splat(0),
    hs: [compose.MipChain.max_levels]u32 = @splat(0),
    offsets: [compose.MipChain.max_levels]u64 = @splat(0),
    valid_n: u8 = 0,
    stg_buf: vk.VkBuffer = vk.VK_NULL,
    stg_mem: vk.VkDeviceMemory = vk.VK_NULL,
    img: vk.VkImage = vk.VK_NULL,
    img_mem: vk.VkDeviceMemory = vk.VK_NULL,
    img_view: vk.VkImageView = vk.VK_NULL,
    img_alloc_bytes: u64 = 0,
    t0_ns: i96 = 0,

    pub fn destroy(self: *StagedUpload, device: vk.VkDevice) void {
        if (self.stg_buf != vk.VK_NULL) vk.vkDestroyBuffer(device, self.stg_buf, null);
        if (self.stg_mem != vk.VK_NULL) vk.vkFreeMemory(device, self.stg_mem, null);
        if (self.img_view != vk.VK_NULL) vk.vkDestroyImageView(device, self.img_view, null);
        if (self.img != vk.VK_NULL) vk.vkDestroyImage(device, self.img, null);
        if (self.img_mem != vk.VK_NULL) vk.vkFreeMemory(device, self.img_mem, null);
        self.* = .{};
    }
};

fn findMemoryTypeProps(mem_props: *const vk.VkPhysicalDeviceMemoryProperties, type_bits: u32, required: u32) ?u32 {
    for (mem_props.memoryTypes[0..mem_props.memoryTypeCount], 0..) |mt, i| {
        const bit = @as(u32, 1) << @intCast(i);
        if (type_bits & bit != 0 and mt.propertyFlags & required == required) {
            return @intCast(i);
        }
    }
    return null;
}

/// Fase 1 dell'upload texture (FUORI da `renderer_mutex`): crea staging buffer e
/// `VkImage`/`VkImageView` e copia i mip in blocchi da 2 MiB controllando
/// `cancel_counter` fra un blocco e l'altro (< 2 ms su cambio file o chiusura).
/// Usa SOLO chiamate `VkDevice` thread-safe; NON tocca `r.cmd_pool` né `r.queue`.
/// Il chiamante deve tenere `renderer_device_users > 0` finché `StagedUpload`
/// non viene consegnato a `commitUpload` o distrutto con `StagedUpload.destroy`.
pub fn prepareUpload(
    io: std.Io,
    device: vk.VkDevice,
    mem_props: *const vk.VkPhysicalDeviceMemoryProperties,
    max_image_dim_2d: u32,
    snap: *const MipSnapshot,
    cancel_counter: *const std.atomic.Value(u64),
    cancel_snap: u64,
) !StagedUpload {
    const w = snap.key.w;
    const h = snap.key.h;
    if (w == 0 or h == 0 or snap.n == 0) return error.InvalidSize;
    if (w > max_image_dim_2d or h > max_image_dim_2d) return error.TooLarge;

    var valid_n: u8 = 1;
    while (valid_n < snap.n) : (valid_n += 1) {
        const ew = @max(@as(u32, 1), w >> @intCast(valid_n));
        const eh = @max(@as(u32, 1), h >> @intCast(valid_n));
        if (snap.ws[valid_n] != ew or snap.hs[valid_n] != eh) break;
        if (snap.levels[valid_n].len < @as(usize, ew) * eh * 4) break;
    }
    if (snap.levels[0].len < @as(usize, w) * h * 4) return error.InvalidSize;

    var total_bytes: u64 = 0;
    var offsets: [compose.MipChain.max_levels]u64 = @splat(0);
    for (0..valid_n) |i| {
        offsets[i] = total_bytes;
        total_bytes += @as(u64, snap.ws[i]) * snap.hs[i] * 4;
    }
    if (total_bytes > max_tex_bytes) return error.TooLarge;
    if (cancel_counter.load(.acquire) != cancel_snap) return error.Canceled;

    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    var out = StagedUpload{
        .key = snap.key,
        .ws = snap.ws,
        .hs = snap.hs,
        .offsets = offsets,
        .valid_n = valid_n,
        .t0_ns = t0,
    };
    errdefer out.destroy(device);

    try vk.check(vk.vkCreateBuffer(device, &.{
        .size = total_bytes,
        .usage = vk.BUFFER_USAGE_TRANSFER_SRC,
    }, null, &out.stg_buf));

    var stg_req: vk.VkMemoryRequirements = undefined;
    vk.vkGetBufferMemoryRequirements(device, out.stg_buf, &stg_req);
    const stg_type = findMemoryTypeProps(mem_props, stg_req.memoryTypeBits, vk.MEM_HOST_VISIBLE | vk.MEM_HOST_COHERENT) orelse return error.NoMemoryType;
    try vk.check(vk.vkAllocateMemory(device, &.{
        .allocationSize = stg_req.size,
        .memoryTypeIndex = stg_type,
    }, null, &out.stg_mem));
    try vk.check(vk.vkBindBufferMemory(device, out.stg_buf, out.stg_mem, 0));

    var raw_ptr: *anyopaque = undefined;
    try vk.check(vk.vkMapMemory(device, out.stg_mem, 0, total_bytes, 0, &raw_ptr));
    const stg_dst: [*]u8 = @ptrCast(raw_ptr);
    const chunk_bytes: usize = 2 * 1024 * 1024;
    for (0..valid_n) |i| {
        const sz: usize = @as(usize, snap.ws[i]) * snap.hs[i] * 4;
        const base: usize = @intCast(offsets[i]);
        var pos: usize = 0;
        while (pos < sz) {
            if (cancel_counter.load(.acquire) != cancel_snap) return error.Canceled;
            const n = @min(chunk_bytes, sz - pos);
            @memcpy(stg_dst[base + pos ..][0..n], snap.levels[i][pos .. pos + n]);
            pos += n;
        }
    }
    if (cancel_counter.load(.acquire) != cancel_snap) return error.Canceled;

    try vk.check(vk.vkCreateImage(device, &.{
        .format = vk.FORMAT_R8G8B8A8_UNORM,
        .extent = .{ .width = w, .height = h, .depth = 1 },
        .mipLevels = valid_n,
        .usage = vk.IMAGE_USAGE_TRANSFER_DST | vk.IMAGE_USAGE_SAMPLED,
    }, null, &out.img));

    var img_req: vk.VkMemoryRequirements = undefined;
    vk.vkGetImageMemoryRequirements(device, out.img, &img_req);
    if (img_req.size > max_tex_bytes + max_tex_bytes / 4) return error.TooLarge;
    const img_type = findMemoryTypeProps(mem_props, img_req.memoryTypeBits, vk.MEM_DEVICE_LOCAL) orelse
        findMemoryTypeProps(mem_props, img_req.memoryTypeBits, 0) orelse return error.NoMemoryType;
    try vk.check(vk.vkAllocateMemory(device, &.{
        .allocationSize = img_req.size,
        .memoryTypeIndex = img_type,
    }, null, &out.img_mem));
    try vk.check(vk.vkBindImageMemory(device, out.img, out.img_mem, 0));

    try vk.check(vk.vkCreateImageView(device, &.{
        .image = out.img,
        .format = vk.FORMAT_R8G8B8A8_UNORM,
        .subresourceRange = .{ .aspectMask = vk.ASPECT_COLOR, .baseMipLevel = 0, .levelCount = valid_n },
    }, null, &out.img_view));
    out.img_alloc_bytes = img_req.size;
    return out;
}

const Slot = struct {
    bundle: gpu.Renderer.ImageBundle = .{ .image = vk.VK_NULL, .mem = vk.VK_NULL, .view = vk.VK_NULL },
    fb: vk.VkFramebuffer = vk.VK_NULL,
    cmd: vk.VkCommandBuffer = null,
    fence: vk.VkFence = vk.VK_NULL,
    fd: i32 = -1,
    stride: u32 = 0,
    modifier: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    alloc_bytes: u64 = 0,
};

pub const ImageGpu = struct {
    ready: bool = false,
    render_pass: vk.VkRenderPass = vk.VK_NULL,
    dsl: vk.VkDescriptorSetLayout = vk.VK_NULL,
    dpool: vk.VkDescriptorPool = vk.VK_NULL,
    ds_linear: vk.VkDescriptorSet = vk.VK_NULL,
    ds_nearest: vk.VkDescriptorSet = vk.VK_NULL,
    sampler_linear: vk.VkSampler = vk.VK_NULL,
    sampler_nearest: vk.VkSampler = vk.VK_NULL,
    pipe_layout: vk.VkPipelineLayout = vk.VK_NULL,
    pipeline: vk.VkPipeline = vk.VK_NULL,
    vert_mod: vk.VkShaderModule = vk.VK_NULL,
    frag_mod: vk.VkShaderModule = vk.VK_NULL,
    upload_cmd: vk.VkCommandBuffer = null,
    upload_fence: vk.VkFence = vk.VK_NULL,

    // Texture sorgente corrente (con mipmap).
    tex_key: TexKey = .{},
    tex_bundle: gpu.Renderer.ImageBundle = .{ .image = vk.VK_NULL, .mem = vk.VK_NULL, .view = vk.VK_NULL },
    tex_mip_ws: [compose.MipChain.max_levels]u32 = @splat(0),
    tex_mip_hs: [compose.MipChain.max_levels]u32 = @splat(0),
    tex_mip_n: u8 = 0,
    tex_alloc_bytes: u64 = 0,
    last_upload_ns: u64 = 0,

    // 3 slot dmabuf (zrame slot 1..3), allocati pigramente e liberati lasciando le immagini.
    slots: [slot_count]Slot = @splat(.{}),
    ring: SlotRing = .{},

    pub fn init(r: *gpu.Renderer) !ImageGpu {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        if (!r.dmabuf_capable) return error.DmabufUnavailable;

        var self = ImageGpu{};
        errdefer self.deinit(r);

        self.render_pass = try createColorRenderPass(r.device);
        self.vert_mod = try vk_pipelines.createShaderModule(r.gpa, r.device, vert_spv);
        self.frag_mod = try vk_pipelines.createShaderModule(r.gpa, r.device, frag_spv);

        try vk.check(vk.vkCreateSampler(r.device, &.{
            .magFilter = vk.FILTER_LINEAR,
            .minFilter = vk.FILTER_LINEAR,
            .mipmapMode = vk.FILTER_NEAREST,
            .minLod = 0,
            .maxLod = 16,
        }, null, &self.sampler_linear));
        try vk.check(vk.vkCreateSampler(r.device, &.{
            .magFilter = vk.FILTER_NEAREST,
            .minFilter = vk.FILTER_NEAREST,
            .mipmapMode = vk.FILTER_NEAREST,
            .minLod = 0,
            .maxLod = 16,
        }, null, &self.sampler_nearest));

        const binding = vk.VkDescriptorSetLayoutBinding{
            .binding = 0,
            .descriptorType = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptorCount = 1,
            .stageFlags = vk.SHADER_STAGE_FRAGMENT,
        };
        try vk.check(vk.vkCreateDescriptorSetLayout(r.device, &.{
            .bindingCount = 1,
            .pBindings = @ptrCast(&binding),
        }, null, &self.dsl));

        const pool_sz = vk.VkDescriptorPoolSize{
            .type = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptorCount = 2,
        };
        try vk.check(vk.vkCreateDescriptorPool(r.device, &.{
            .maxSets = 2,
            .poolSizeCount = 1,
            .pPoolSizes = @ptrCast(&pool_sz),
        }, null, &self.dpool));

        try vk.check(vk.vkAllocateDescriptorSets(r.device, &.{
            .descriptorPool = self.dpool,
            .descriptorSetCount = 1,
            .pSetLayouts = @ptrCast(&self.dsl),
        }, &self.ds_linear));
        try vk.check(vk.vkAllocateDescriptorSets(r.device, &.{
            .descriptorPool = self.dpool,
            .descriptorSetCount = 1,
            .pSetLayouts = @ptrCast(&self.dsl),
        }, &self.ds_nearest));

        const push_range = vk.VkPushConstantRange{
            .stageFlags = vk.SHADER_STAGE_FRAGMENT,
            .offset = 0,
            .size = @sizeOf(ImagePush),
        };
        try vk.check(vk.vkCreatePipelineLayout(r.device, &.{
            .setLayoutCount = 1,
            .pSetLayouts = @ptrCast(&self.dsl),
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = @ptrCast(&push_range),
        }, null, &self.pipe_layout));

        self.pipeline = try createImagePipeline(r.device, self.render_pass, self.pipe_layout, self.vert_mod, self.frag_mod);

        try vk.check(vk.vkAllocateCommandBuffers(r.device, &.{
            .commandPool = r.cmd_pool,
            .commandBufferCount = 1,
        }, @ptrCast(&self.upload_cmd)));
        try vk.check(vk.vkCreateFence(r.device, &.{}, null, &self.upload_fence));

        for (&self.slots) |*sl| {
            try vk.check(vk.vkAllocateCommandBuffers(r.device, &.{
                .commandPool = r.cmd_pool,
                .commandBufferCount = 1,
            }, @ptrCast(&sl.cmd)));
            try vk.check(vk.vkCreateFence(r.device, &.{}, null, &sl.fence));
        }

        self.ready = true;
        return self;
    }

    pub fn deinit(self: *ImageGpu, r: *gpu.Renderer) void {
        if (!self.ready and self.render_pass == vk.VK_NULL and self.vert_mod == vk.VK_NULL) return;
        _ = vk.vkDeviceWaitIdle(r.device);
        self.releaseTexture(r);
        self.releaseSlots(r);
        for (&self.slots) |*sl| {
            if (sl.fence != vk.VK_NULL) {
                vk.vkDestroyFence(r.device, sl.fence, null);
                sl.fence = vk.VK_NULL;
            }
            sl.cmd = null;
        }
        if (self.upload_fence != vk.VK_NULL) {
            vk.vkDestroyFence(r.device, self.upload_fence, null);
            self.upload_fence = vk.VK_NULL;
        }
        if (self.pipeline != vk.VK_NULL) vk.vkDestroyPipeline(r.device, self.pipeline, null);
        if (self.pipe_layout != vk.VK_NULL) vk.vkDestroyPipelineLayout(r.device, self.pipe_layout, null);
        if (self.dpool != vk.VK_NULL) vk.vkDestroyDescriptorPool(r.device, self.dpool, null);
        if (self.dsl != vk.VK_NULL) vk.vkDestroyDescriptorSetLayout(r.device, self.dsl, null);
        if (self.sampler_nearest != vk.VK_NULL) vk.vkDestroySampler(r.device, self.sampler_nearest, null);
        if (self.sampler_linear != vk.VK_NULL) vk.vkDestroySampler(r.device, self.sampler_linear, null);
        if (self.frag_mod != vk.VK_NULL) vk.vkDestroyShaderModule(r.device, self.frag_mod, null);
        if (self.vert_mod != vk.VK_NULL) vk.vkDestroyShaderModule(r.device, self.vert_mod, null);
        if (self.render_pass != vk.VK_NULL) vk.vkDestroyRenderPass(r.device, self.render_pass, null);
        self.* = .{};
    }

    pub fn hasTexture(self: *const ImageGpu, key: TexKey) bool {
        return self.tex_bundle.image != vk.VK_NULL and self.tex_key.eql(key);
    }

    pub fn releaseTexture(self: *ImageGpu, r: *gpu.Renderer) void {
        if (self.tex_bundle.image != vk.VK_NULL) {
            r.destroyImage(self.tex_bundle);
            self.tex_bundle = .{ .image = vk.VK_NULL, .mem = vk.VK_NULL, .view = vk.VK_NULL };
        }
        self.tex_key = .{};
        self.tex_mip_n = 0;
        self.tex_alloc_bytes = 0;
    }

    pub fn releaseSlots(self: *ImageGpu, r: *gpu.Renderer) void {
        for (&self.slots) |*sl| {
            destroySlotSurface(r, sl);
        }
    }

    /// Libera solo gli slot dmabuf già rilasciati dal compositor (`win.videoSlotFree`),
    /// così i buffer 4K tornano subito al sistema appena si lascia un'immagine senza
    /// mai toccare uno slot ancora in lettura. Ritorna true quando nessuno slot resta vivo.
    pub fn releaseFreeSlots(self: *ImageGpu, r: *gpu.Renderer, win: *zrame.Window) bool {
        var remaining = false;
        for (&self.slots, 0..) |*sl, i| {
            if (sl.bundle.image == vk.VK_NULL) continue;
            if (win.videoSlotFree(@intCast(slot_base + i))) {
                destroySlotSurface(r, sl);
            } else {
                remaining = true;
            }
        }
        return !remaining;
    }

    pub fn hasLiveSlots(self: *const ImageGpu) bool {
        for (&self.slots) |*sl| {
            if (sl.bundle.image != vk.VK_NULL) return true;
        }
        return false;
    }

    pub fn slotsAllocBytes(self: *const ImageGpu) u64 {
        var tot: u64 = 0;
        for (&self.slots) |*sl| tot += sl.alloc_bytes;
        return tot;
    }

    /// Fase 2 dell'upload texture (SOTTO `state.renderer_mutex`): registra
    /// `self.upload_cmd` (dal pool `r.cmd_pool`), invia su `r.queue`, attende
    /// `self.upload_fence` e aggiorna i descriptor set. Consuma e distrugge
    /// sempre `staged` (staging buffer liberato prima di tornare; su errore
    /// libera anche `img`/`img_mem`/`img_view`).
    pub fn commitUpload(self: *ImageGpu, io: std.Io, r: *gpu.Renderer, staged: *StagedUpload) !void {
        defer staged.destroy(r.device);
        if (!self.ready) return error.NotReady;
        const valid_n = staged.valid_n;

        try vk.check(vk.vkResetFences(r.device, 1, @ptrCast(&self.upload_fence)));
        try vk.check(vk.vkBeginCommandBuffer(self.upload_cmd, &.{}));
        const to_dst = vk.VkImageMemoryBarrier{
            .srcAccessMask = 0,
            .dstAccessMask = vk.ACCESS_TRANSFER_WRITE,
            .oldLayout = vk.IMAGE_LAYOUT_UNDEFINED,
            .newLayout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .image = staged.img,
            .subresourceRange = .{ .aspectMask = vk.ASPECT_COLOR, .baseMipLevel = 0, .levelCount = valid_n },
        };
        vk.vkCmdPipelineBarrier(self.upload_cmd, vk.STAGE_TOP, vk.STAGE_TRANSFER, 0, 0, null, 0, null, 1, @ptrCast(&to_dst));

        var copies: [compose.MipChain.max_levels]vk.VkBufferImageCopy = undefined;
        for (0..valid_n) |i| {
            copies[i] = .{
                .bufferOffset = staged.offsets[i],
                .imageSubresource = .{ .aspectMask = vk.ASPECT_COLOR, .mipLevel = @intCast(i) },
                .imageExtent = .{ .width = staged.ws[i], .height = staged.hs[i], .depth = 1 },
            };
        }
        vk.vkCmdCopyBufferToImage(self.upload_cmd, staged.stg_buf, staged.img, vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, valid_n, &copies);

        const to_read = vk.VkImageMemoryBarrier{
            .srcAccessMask = vk.ACCESS_TRANSFER_WRITE,
            .dstAccessMask = vk.ACCESS_SHADER_READ,
            .oldLayout = vk.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
            .newLayout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            .image = staged.img,
            .subresourceRange = .{ .aspectMask = vk.ASPECT_COLOR, .baseMipLevel = 0, .levelCount = valid_n },
        };
        vk.vkCmdPipelineBarrier(self.upload_cmd, vk.STAGE_TRANSFER, vk.STAGE_FRAGMENT_SHADER, 0, 0, null, 0, null, 1, @ptrCast(&to_read));
        try vk.check(vk.vkEndCommandBuffer(self.upload_cmd));

        const sub = vk.VkSubmitInfo{ .pCommandBuffers = @ptrCast(&self.upload_cmd) };
        try vk.check(vk.vkQueueSubmit(r.queue, 1, @ptrCast(&sub), self.upload_fence));
        try vk.waitFence(r.device, &self.upload_fence);

        // Trasferisce la proprietà di `img`/`img_mem`/`img_view` a `self`:
        // il defer `staged.destroy` distruggerà solo `stg_buf`/`stg_mem`.
        const img = staged.img;
        const img_mem = staged.img_mem;
        const img_view = staged.img_view;
        staged.img = vk.VK_NULL;
        staged.img_mem = vk.VK_NULL;
        staged.img_view = vk.VK_NULL;

        self.releaseTexture(r);
        self.tex_bundle = .{ .image = img, .mem = img_mem, .view = img_view };
        self.tex_key = staged.key;
        self.tex_mip_ws = staged.ws;
        self.tex_mip_hs = staged.hs;
        self.tex_mip_n = valid_n;
        self.tex_alloc_bytes = staged.img_alloc_bytes;

        const img_lin = vk.VkDescriptorImageInfo{
            .sampler = self.sampler_linear,
            .imageView = img_view,
            .imageLayout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const img_near = vk.VkDescriptorImageInfo{
            .sampler = self.sampler_nearest,
            .imageView = img_view,
            .imageLayout = vk.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        };
        const writes = [_]vk.VkWriteDescriptorSet{
            .{
                .dstSet = self.ds_linear,
                .dstBinding = 0,
                .descriptorType = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .pImageInfo = &img_lin,
            },
            .{
                .dstSet = self.ds_nearest,
                .dstBinding = 0,
                .descriptorType = vk.DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
                .pImageInfo = &img_near,
            },
        };
        vk.vkUpdateDescriptorSets(r.device, writes.len, &writes, 0, null);
        self.last_upload_ns = @intCast(@max(0, std.Io.Clock.awake.now(io).nanoseconds - staged.t0_ns));
    }

    fn windowSlotFree(win: *zrame.Window, slot: u8) bool {
        return win.videoSlotFree(slot);
    }

    /// Sceglie uno slot dmabuf libero (`win.videoSlotFree`), renderizza il frame
    /// e attende la fence prima di restituire l'fd pronto per `presentDmabuf`.
    pub fn render(self: *ImageGpu, io: std.Io, r: *gpu.Renderer, win: *zrame.Window, p: RenderParams) !RenderResult {
        if (!self.ready or self.tex_bundle.image == vk.VK_NULL or self.tex_mip_n == 0) return error.NotReady;
        if (p.win_w == 0 or p.win_h == 0 or p.src_w == 0 or p.src_h == 0) return error.InvalidSize;
        if (vk_loader.testDeviceLost()) return error.VulkanDeviceLost;

        const idx = self.ring.pickFree(win, windowSlotFree) orelse return .busy;
        const sl = &self.slots[idx];

        // Geometria e scelta mip/filtro condivise con `compose.composeFrame`.
        const log = compose.rotatedDims(p.src_w, p.src_h, p.rotation);
        const fit_base = aspect_fit.sizePx(log[0], log[1], p.win_w, p.win_h) orelse return error.InvalidSize;
        const zs = aspect_fit.pixels(fit_base, p.view_zoom);
        const fit_w_zoomed = zs[0];
        const fit_h_zoomed = zs[1];
        const fit_x = @divFloor(@as(i32, @intCast(p.win_w)) - @as(i32, @intCast(fit_w_zoomed)), 2) + @as(i32, @intFromFloat(p.pan_x));
        const fit_y = @divFloor(@as(i32, @intCast(p.win_h)) - @as(i32, @intCast(fit_h_zoomed)), 2) + @as(i32, @intFromFloat(p.pan_y));

        if (sl.width != p.win_w or sl.height != p.win_h or sl.fd < 0) {
            try self.ensureSlotSurface(r, sl, p.win_w, p.win_h);
        }

        const choice = compose.chooseMipAndFilter(
            self.tex_mip_ws[0..self.tex_mip_n],
            self.tex_mip_hs[0..self.tex_mip_n],
            p.rotation,
            fit_w_zoomed,
            fit_h_zoomed,
        );

        const push = ImagePush{
            .win_w = p.win_w,
            .win_h = p.win_h,
            .fit_x = fit_x,
            .fit_y = fit_y,
            .fit_w = fit_w_zoomed,
            .fit_h = fit_h_zoomed,
            .mip_w = choice.w,
            .mip_h = choice.h,
            .mip_level = @intCast(choice.level),
            .rotation = p.rotation,
            .nearest = if (choice.bilinear) 0 else 1,
            .corner_radius = p.corner_radius,
            .glass_r = p.glass_r,
            .glass_g = p.glass_g,
            .glass_b = p.glass_b,
            .glass_a = p.glass_a,
            .sheen = p.sheen,
        };

        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        try vk.check(vk.vkResetFences(r.device, 1, @ptrCast(&sl.fence)));
        try vk.check(vk.vkBeginCommandBuffer(sl.cmd, &.{}));

        const dummy_clear = vk.VkClearValue{ .color = .{ 0, 0, 0, 0 } };
        vk.vkCmdBeginRenderPass(sl.cmd, &.{
            .renderPass = self.render_pass,
            .framebuffer = sl.fb,
            .renderArea = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = p.win_w, .height = p.win_h } },
            .clearValueCount = 0,
            .pClearValues = @ptrCast(&dummy_clear),
        }, 0);
        vk.vkCmdBindPipeline(sl.cmd, 0, self.pipeline);
        const vp = vk.VkViewport{ .x = 0, .y = 0, .width = @floatFromInt(p.win_w), .height = @floatFromInt(p.win_h) };
        const sc = vk.VkRect2D{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = p.win_w, .height = p.win_h } };
        vk.vkCmdSetViewport(sl.cmd, 0, 1, @ptrCast(&vp));
        vk.vkCmdSetScissor(sl.cmd, 0, 1, @ptrCast(&sc));
        const ds = if (choice.bilinear) self.ds_linear else self.ds_nearest;
        vk.vkCmdBindDescriptorSets(sl.cmd, 0, self.pipe_layout, 0, 1, @ptrCast(&ds), 0, null);
        vk.vkCmdPushConstants(sl.cmd, self.pipe_layout, vk.SHADER_STAGE_FRAGMENT, 0, @sizeOf(ImagePush), &push);
        vk.vkCmdDraw(sl.cmd, 3, 1, 0, 0);
        vk.vkCmdEndRenderPass(sl.cmd);
        try vk.check(vk.vkEndCommandBuffer(sl.cmd));

        const sub = vk.VkSubmitInfo{ .pCommandBuffers = @ptrCast(&sl.cmd) };
        try vk.check(vk.vkQueueSubmit(r.queue, 1, @ptrCast(&sub), sl.fence));
        try vk.waitFence(r.device, &sl.fence);
        const gpu_ns: u64 = @intCast(@max(0, std.Io.Clock.awake.now(io).nanoseconds - t0));

        return .{ .ready = .{
            .slot = @intCast(slot_base + idx),
            .fd = sl.fd,
            .width = p.win_w,
            .height = p.win_h,
            .stride = sl.stride,
            .fourcc = vk.DRM_FORMAT_ABGR8888,
            .modifier = sl.modifier,
            .gpu_ns = gpu_ns,
        } };
    }

    fn ensureSlotSurface(self: *ImageGpu, r: *gpu.Renderer, sl: *Slot, width: u32, height: u32) !void {
        destroySlotSurface(r, sl);
        const res = try r.createImageDmabuf(
            width,
            height,
            vk.FORMAT_R8G8B8A8_UNORM,
            vk.IMAGE_USAGE_COLOR_ATTACHMENT,
            vk.ASPECT_COLOR,
        );
        errdefer {
            r.destroyImage(res.bundle);
            if (comptime builtin.os.tag == .linux) _ = std.c.close(res.dmabuf.fd);
        }

        var req: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(r.device, res.bundle.image, &req);

        var fb: vk.VkFramebuffer = vk.VK_NULL;
        try vk.check(vk.vkCreateFramebuffer(r.device, &.{
            .renderPass = self.render_pass,
            .attachmentCount = 1,
            .pAttachments = @ptrCast(&res.bundle.view),
            .width = width,
            .height = height,
        }, null, &fb));

        sl.bundle = res.bundle;
        sl.fb = fb;
        sl.fd = res.dmabuf.fd;
        sl.stride = res.dmabuf.stride;
        sl.modifier = res.dmabuf.modifier;
        sl.width = width;
        sl.height = height;
        sl.alloc_bytes = req.size;
    }

    fn destroySlotSurface(r: *gpu.Renderer, sl: *Slot) void {
        if (sl.fb != vk.VK_NULL) {
            vk.vkDestroyFramebuffer(r.device, sl.fb, null);
            sl.fb = vk.VK_NULL;
        }
        if (sl.bundle.image != vk.VK_NULL) {
            r.destroyImage(sl.bundle);
            sl.bundle = .{ .image = vk.VK_NULL, .mem = vk.VK_NULL, .view = vk.VK_NULL };
        }
        if (comptime builtin.os.tag == .linux) {
            if (sl.fd >= 0) {
                _ = std.c.close(sl.fd);
                sl.fd = -1;
            }
        }
        sl.stride = 0;
        sl.modifier = 0;
        sl.width = 0;
        sl.height = 0;
        sl.alloc_bytes = 0;
    }
};

fn createColorRenderPass(device: vk.VkDevice) !vk.VkRenderPass {
    const att = vk.VkAttachmentDescription{
        .format = vk.FORMAT_R8G8B8A8_UNORM,
        .loadOp = 2, // DONT_CARE: triangolo fullscreen copre tutti i pixel
        .storeOp = 0, // STORE
        .initialLayout = vk.IMAGE_LAYOUT_UNDEFINED,
        .finalLayout = vk.IMAGE_LAYOUT_GENERAL,
    };
    const color_ref = vk.VkAttachmentReference{
        .attachment = 0,
        .layout = vk.IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
    };
    const subpass = vk.VkSubpassDescription{
        .pColorAttachments = &color_ref,
        .pDepthStencilAttachment = null,
    };
    const deps = [_]vk.VkSubpassDependency{
        .{
            .srcSubpass = vk.SUBPASS_EXTERNAL,
            .dstSubpass = 0,
            .srcStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT,
            .dstStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT,
            .srcAccessMask = 0,
            .dstAccessMask = vk.ACCESS_COLOR_WRITE,
        },
        .{
            .srcSubpass = 0,
            .dstSubpass = vk.SUBPASS_EXTERNAL,
            .srcStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT,
            .dstStageMask = vk.STAGE_BOTTOM,
            .srcAccessMask = vk.ACCESS_COLOR_WRITE,
            .dstAccessMask = 0,
        },
    };
    var rp: vk.VkRenderPass = vk.VK_NULL;
    try vk.check(vk.vkCreateRenderPass(device, &.{
        .attachmentCount = 1,
        .pAttachments = @ptrCast(&att),
        .pSubpasses = &subpass,
        .dependencyCount = deps.len,
        .pDependencies = &deps,
    }, null, &rp));
    return rp;
}

fn createImagePipeline(
    device: vk.VkDevice,
    render_pass: vk.VkRenderPass,
    layout: vk.VkPipelineLayout,
    vert: vk.VkShaderModule,
    frag: vk.VkShaderModule,
) !vk.VkPipeline {
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .stage = vk.SHADER_STAGE_VERTEX, .module = vert },
        .{ .stage = vk.SHADER_STAGE_FRAGMENT, .module = frag },
    };
    const dummy_b = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = 0 };
    const dummy_a = vk.VkVertexInputAttributeDescription{ .location = 0, .binding = 0, .format = 0, .offset = 0 };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .vertexBindingDescriptionCount = 0,
        .pVertexBindingDescriptions = @ptrCast(&dummy_b),
        .vertexAttributeDescriptionCount = 0,
        .pVertexAttributeDescriptions = @ptrCast(&dummy_a),
    };
    const input_assembly = vk.VkPipelineInputAssemblyStateCreateInfo{};
    const viewport_state = vk.VkPipelineViewportStateCreateInfo{};
    const rasterization = vk.VkPipelineRasterizationStateCreateInfo{};
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{};
    const depth_stencil = vk.VkPipelineDepthStencilStateCreateInfo{
        .depthTestEnable = 0,
        .depthWriteEnable = 0,
    };
    const blend_attachment = vk.VkPipelineColorBlendAttachmentState{
        .blendEnable = 0,
        .colorWriteMask = 0xF,
    };
    const color_blend = vk.VkPipelineColorBlendStateCreateInfo{ .pAttachments = &blend_attachment };
    const dynamic_states = [_]u32{ 0, 1 }; // VIEWPORT, SCISSOR
    const dynamic = vk.VkPipelineDynamicStateCreateInfo{
        .dynamicStateCount = dynamic_states.len,
        .pDynamicStates = &dynamic_states,
    };
    const info = vk.VkGraphicsPipelineCreateInfo{
        .pStages = &stages,
        .pVertexInputState = &vertex_input,
        .pInputAssemblyState = &input_assembly,
        .pViewportState = &viewport_state,
        .pRasterizationState = &rasterization,
        .pMultisampleState = &multisample,
        .pDepthStencilState = &depth_stencil,
        .pColorBlendState = &color_blend,
        .pDynamicState = &dynamic,
        .layout = layout,
        .renderPass = render_pass,
    };
    var pipeline: vk.VkPipeline = vk.VK_NULL;
    try vk.check(vk.vkCreateGraphicsPipelines(device, vk.VK_NULL, 1, @ptrCast(&info), null, @ptrCast(&pipeline)));
    return pipeline;
}

// ── Test unitari mirati (gestione slot, chiave texture, soglia) ──────────────

test "SlotRing: round-robin 1..3, salta occupati, busy se tutti tenuti" {
    const Mock = struct {
        free: [8]bool = @splat(false),
        fn isFree(m: *const @This(), slot: u8) bool {
            return m.free[slot];
        }
    };
    var m = Mock{};
    m.free[1] = true;
    m.free[2] = true;
    m.free[3] = true;
    var ring = SlotRing{};

    try std.testing.expectEqual(@as(?usize, 0), ring.pickFree(&m, Mock.isFree));
    try std.testing.expectEqual(@as(?usize, 1), ring.pickFree(&m, Mock.isFree));
    try std.testing.expectEqual(@as(?usize, 2), ring.pickFree(&m, Mock.isFree));
    try std.testing.expectEqual(@as(?usize, 0), ring.pickFree(&m, Mock.isFree));

    // Slot 2 e 3 occupati dal compositor: salta a slot 1 (idx 0).
    m.free[2] = false;
    m.free[3] = false;
    try std.testing.expectEqual(@as(?usize, 0), ring.pickFree(&m, Mock.isFree));

    // Anche slot 1 occupato (es. finestra nascosta): ritorna null (.busy) senza bloccare.
    m.free[1] = false;
    try std.testing.expectEqual(@as(?usize, null), ring.pickFree(&m, Mock.isFree));

    // Slot 0 (mesh) o 4 (mpv) liberi NON vengono mai presi da SlotRing.
    m.free[0] = true;
    m.free[4] = true;
    try std.testing.expectEqual(@as(?usize, null), ring.pickFree(&m, Mock.isFree));
}

test "TexKey: distingue serial, dimensioni e puntatore" {
    const a = TexKey{ .serial = 1, .w = 4000, .h = 3000, .ptr = 0x1000 };
    try std.testing.expect(a.eql(.{ .serial = 1, .w = 4000, .h = 3000, .ptr = 0x1000 }));
    // Stesso puntatore e taglia ma nuovo file/pagina PDF/hi-res -> serial diverso.
    try std.testing.expect(!a.eql(.{ .serial = 2, .w = 4000, .h = 3000, .ptr = 0x1000 }));
    try std.testing.expect(!a.eql(.{ .serial = 1, .w = 2000, .h = 3000, .ptr = 0x1000 }));
    try std.testing.expect(!a.eql(.{ .serial = 1, .w = 4000, .h = 1500, .ptr = 0x1000 }));
    try std.testing.expect(!a.eql(.{ .serial = 1, .w = 4000, .h = 3000, .ptr = 0x2000 }));
}

test "StaticPinPool: riserva al pin, ritiro infallibile anche sotto OOM" {
    const gpa = std.testing.allocator;
    var pool: StaticPinPool = .{};
    defer pool.deinit(gpa);

    const rgba = try gpa.alignedAlloc(u8, .@"4", 512 * 512 * 4);
    var rgba_owned = true;
    errdefer if (rgba_owned) gpa.free(rgba);
    @memset(rgba, 0xaa);
    var mc: compose.MipChain = .{};
    errdefer mc.deinit(gpa);
    mc.ensure(gpa, rgba, 512, 512, 1, false);
    try std.testing.expect(mc.n > 1);

    // Pin con allocatore normale: pre-riserva i posti in `retired`.
    try pool.pin(gpa, rgba, &mc);

    // Ora ogni ulteriore allocazione fallisce (OOM totale): il ritiro di rgba e
    // mips NON deve allocare né perdere memoria.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const oom_gpa = failing.allocator();
    pool.retireOrReleaseMips(oom_gpa, &mc);
    pool.retireOrFreeRgba(oom_gpa, rgba);
    rgba_owned = false;
    try std.testing.expectEqual(@as(usize, 2), pool.retired.items.len);

    // Un secondo buffer NON pinnato durante lo stesso pin viene liberato subito.
    const unpinned = try gpa.alignedAlloc(u8, .@"4", 16);
    pool.retireOrFreeRgba(gpa, unpinned);
    try std.testing.expectEqual(@as(usize, 2), pool.retired.items.len);

    var taken = pool.unpinTakeRetired();
    try std.testing.expectEqual(@as(usize, 2), taken.items.len);
    StaticPinPool.freeRetiredList(gpa, &taken);
}
