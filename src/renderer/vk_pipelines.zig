//! Costruzione di render pass, shader module e pipeline grafiche Vulkan per
//! mesh, shadow map, testo ad atlante e ray-march voxel. Estratto da
//! `gpu_renderer.zig` per separare la configurazione statica delle pipeline dal
//! ciclo di vita delle risorse frame-per-frame.

const std = @import("std");
const vk = @import("vk.zig");

const check = vk.check;
const VK_NULL = vk.VK_NULL;
const VK_SUCCESS = vk.VK_SUCCESS;

pub fn instanceHasExtension(gpa: std.mem.Allocator, name: []const u8) bool {
    var count: u32 = 0;
    if (vk.vkEnumerateInstanceExtensionProperties(null, &count, null) != VK_SUCCESS) return false;
    const exts = gpa.alloc(vk.VkExtensionProperties, count) catch return false;
    defer gpa.free(exts);
    if (vk.vkEnumerateInstanceExtensionProperties(null, &count, exts.ptr) != VK_SUCCESS) return false;
    for (exts[0..count]) |ext| {
        if (std.mem.eql(u8, std.mem.sliceTo(&ext.extensionName, 0), name)) return true;
    }
    return false;
}

pub fn deviceHasExtension(gpa: std.mem.Allocator, pd: vk.VkPhysicalDevice, name: []const u8) bool {
    var count: u32 = 0;
    if (vk.vkEnumerateDeviceExtensionProperties(pd, null, &count, null) != VK_SUCCESS) return false;
    const exts = gpa.alloc(vk.VkExtensionProperties, count) catch return false;
    defer gpa.free(exts);
    if (vk.vkEnumerateDeviceExtensionProperties(pd, null, &count, exts.ptr) != VK_SUCCESS) return false;
    for (exts[0..count]) |ext| {
        const ext_name = std.mem.sliceTo(&ext.extensionName, 0);
        if (std.mem.eql(u8, ext_name, name)) return true;
    }
    return false;
}

pub fn createRenderPass(device: vk.VkDevice) !vk.VkRenderPass {
    const attachments = [_]vk.VkAttachmentDescription{
        .{
            .format = vk.FORMAT_R8G8B8A8_UNORM,
            .loadOp = 1, // CLEAR
            .storeOp = 0, // STORE
            .initialLayout = vk.IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = vk.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        },
        .{
            .format = vk.FORMAT_D32_SFLOAT,
            .loadOp = 1, // CLEAR
            .storeOp = 1, // DONT_CARE
            .initialLayout = vk.IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = vk.IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL,
        },
    };
    const color_ref = vk.VkAttachmentReference{ .attachment = 0, .layout = vk.IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    const depth_ref = vk.VkAttachmentReference{ .attachment = 1, .layout = vk.IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
    const subpass = vk.VkSubpassDescription{
        .pColorAttachments = &color_ref,
        .pDepthStencilAttachment = &depth_ref,
    };
    const deps = [_]vk.VkSubpassDependency{
        .{
            .srcSubpass = vk.SUBPASS_EXTERNAL,
            .dstSubpass = 0,
            .srcStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT | vk.STAGE_EARLY_FRAGMENT_TESTS | vk.STAGE_TRANSFER,
            .dstStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT | vk.STAGE_EARLY_FRAGMENT_TESTS,
            .srcAccessMask = vk.ACCESS_TRANSFER_READ,
            .dstAccessMask = vk.ACCESS_COLOR_WRITE | vk.ACCESS_DEPTH_WRITE,
        },
        .{
            .srcSubpass = 0,
            .dstSubpass = vk.SUBPASS_EXTERNAL,
            .srcStageMask = vk.STAGE_COLOR_ATTACHMENT_OUTPUT,
            .dstStageMask = vk.STAGE_TRANSFER,
            .srcAccessMask = vk.ACCESS_COLOR_WRITE,
            .dstAccessMask = vk.ACCESS_TRANSFER_READ,
        },
    };
    var render_pass: vk.VkRenderPass = VK_NULL;
    try check(vk.vkCreateRenderPass(device, &.{
        .attachmentCount = attachments.len,
        .pAttachments = &attachments,
        .pSubpasses = &subpass,
        .dependencyCount = deps.len,
        .pDependencies = &deps,
    }, null, &render_pass));
    return render_pass;
}

pub fn createShaderModule(gpa: std.mem.Allocator, device: vk.VkDevice, spv: []const u8) !vk.VkShaderModule {
    if (spv.len == 0 or spv.len % 4 != 0) return error.BadSpirv;
    // @embedFile non garantisce l'allineamento a 4 richiesto da pCode.
    const words = try gpa.alloc(u32, (spv.len + 3) / 4);
    defer gpa.free(words);
    @memcpy(std.mem.sliceAsBytes(words)[0..spv.len], spv);

    var module: vk.VkShaderModule = VK_NULL;
    try check(vk.vkCreateShaderModule(device, &.{
        .codeSize = spv.len,
        .pCode = words.ptr,
    }, null, &module));
    return module;
}

pub fn createPipeline(device: vk.VkDevice, render_pass: vk.VkRenderPass, layout: vk.VkPipelineLayout, vert: vk.VkShaderModule, frag: vk.VkShaderModule) !vk.VkPipeline {
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .stage = vk.SHADER_STAGE_VERTEX, .module = vert },
        .{ .stage = vk.SHADER_STAGE_FRAGMENT, .module = frag },
    };
    // Vertice interleaved: pos(vec3)+normal(vec3)+uv(vec2)+tangent(vec4), stride 48.
    const binding = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = 48 };
    const attrs = [_]vk.VkVertexInputAttributeDescription{
        .{ .location = 0, .binding = 0, .format = vk.FORMAT_R32G32B32_SFLOAT, .offset = 0 },
        .{ .location = 1, .binding = 0, .format = vk.FORMAT_R32G32B32_SFLOAT, .offset = 12 },
        .{ .location = 2, .binding = 0, .format = vk.FORMAT_R32G32_SFLOAT, .offset = 24 },
        .{ .location = 3, .binding = 0, .format = vk.FORMAT_R32G32B32A32_SFLOAT, .offset = 32 },
    };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .vertexBindingDescriptionCount = 1,
        .pVertexBindingDescriptions = @ptrCast(&binding),
        .vertexAttributeDescriptionCount = attrs.len,
        .pVertexAttributeDescriptions = &attrs,
    };
    const input_assembly = vk.VkPipelineInputAssemblyStateCreateInfo{};
    const viewport_state = vk.VkPipelineViewportStateCreateInfo{};
    const rasterization = vk.VkPipelineRasterizationStateCreateInfo{};
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{};
    const depth_stencil = vk.VkPipelineDepthStencilStateCreateInfo{};
    const blend_attachment = vk.VkPipelineColorBlendAttachmentState{};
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
    var pipeline: vk.VkPipeline = VK_NULL;
    try check(vk.vkCreateGraphicsPipelines(device, VK_NULL, 1, @ptrCast(&info), null, @ptrCast(&pipeline)));
    return pipeline;
}

/// Render pass della shadow map: solo depth, con transizione finale a layout
/// campionabile per il lookup nel main pass.
pub fn createShadowRenderPass(device: vk.VkDevice) !vk.VkRenderPass {
    const attachments = [_]vk.VkAttachmentDescription{.{
        .format = vk.FORMAT_D32_SFLOAT,
        .loadOp = 1, // CLEAR
        .storeOp = 0, // STORE: serve per campionarla dopo
        .initialLayout = vk.IMAGE_LAYOUT_UNDEFINED,
        .finalLayout = vk.IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL,
    }};
    const depth_ref = vk.VkAttachmentReference{ .attachment = 0, .layout = vk.IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
    const dummy_color = vk.VkAttachmentReference{ .attachment = 0, .layout = 0 };
    const subpass = vk.VkSubpassDescription{
        .colorAttachmentCount = 0,
        .pColorAttachments = &dummy_color,
        .pDepthStencilAttachment = &depth_ref,
    };
    const deps = [_]vk.VkSubpassDependency{
        .{
            .srcSubpass = vk.SUBPASS_EXTERNAL,
            .dstSubpass = 0,
            .srcStageMask = vk.STAGE_FRAGMENT_SHADER,
            .dstStageMask = vk.STAGE_EARLY_FRAGMENT_TESTS,
            .srcAccessMask = vk.ACCESS_SHADER_READ,
            .dstAccessMask = vk.ACCESS_DEPTH_WRITE,
        },
        .{
            .srcSubpass = 0,
            .dstSubpass = vk.SUBPASS_EXTERNAL,
            .srcStageMask = vk.STAGE_LATE_FRAGMENT_TESTS,
            .dstStageMask = vk.STAGE_FRAGMENT_SHADER,
            .srcAccessMask = vk.ACCESS_DEPTH_WRITE,
            .dstAccessMask = vk.ACCESS_SHADER_READ,
        },
    };
    var rp: vk.VkRenderPass = VK_NULL;
    try check(vk.vkCreateRenderPass(device, &.{
        .attachmentCount = attachments.len,
        .pAttachments = &attachments,
        .pSubpasses = &subpass,
        .dependencyCount = deps.len,
        .pDependencies = &deps,
    }, null, &rp));
    return rp;
}

/// Pipeline della shadow pass: legge solo la posizione dal vertex buffer mesh
/// (stride 48), scrive solo depth, con depth-bias contro l'acne di ombra.
pub fn createShadowPipeline(device: vk.VkDevice, render_pass: vk.VkRenderPass, layout: vk.VkPipelineLayout, vert: vk.VkShaderModule, frag: vk.VkShaderModule) !vk.VkPipeline {
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .stage = vk.SHADER_STAGE_VERTEX, .module = vert },
        .{ .stage = vk.SHADER_STAGE_FRAGMENT, .module = frag },
    };
    const binding = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = 48 };
    const attribute = vk.VkVertexInputAttributeDescription{ .location = 0, .binding = 0, .format = vk.FORMAT_R32G32B32_SFLOAT, .offset = 0 };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .vertexBindingDescriptionCount = 1,
        .pVertexBindingDescriptions = @ptrCast(&binding),
        .vertexAttributeDescriptionCount = 1,
        .pVertexAttributeDescriptions = @ptrCast(&attribute),
    };
    const input_assembly = vk.VkPipelineInputAssemblyStateCreateInfo{};
    const viewport_state = vk.VkPipelineViewportStateCreateInfo{};
    const rasterization = vk.VkPipelineRasterizationStateCreateInfo{
        .depthBiasEnable = 1,
        .depthBiasConstantFactor = 1.25,
        .depthBiasSlopeFactor = 1.75,
    };
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{};
    const depth_stencil = vk.VkPipelineDepthStencilStateCreateInfo{};
    const dummy_blend = vk.VkPipelineColorBlendAttachmentState{};
    const color_blend = vk.VkPipelineColorBlendStateCreateInfo{ .attachmentCount = 0, .pAttachments = &dummy_blend };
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
    var pipeline: vk.VkPipeline = VK_NULL;
    try check(vk.vkCreateGraphicsPipelines(device, VK_NULL, 1, @ptrCast(&info), null, @ptrCast(&pipeline)));
    return pipeline;
}

/// Pipeline del testo: vertici pos(vec2)+uv(vec2)+colore(vec3), alpha blending
/// sopra lo sfondo, depth-test disattivato. Condivide il render pass mesh.
pub fn createTextPipeline(device: vk.VkDevice, render_pass: vk.VkRenderPass, layout: vk.VkPipelineLayout, vert: vk.VkShaderModule, frag: vk.VkShaderModule) !vk.VkPipeline {
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .stage = vk.SHADER_STAGE_VERTEX, .module = vert },
        .{ .stage = vk.SHADER_STAGE_FRAGMENT, .module = frag },
    };
    const binding = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = 28 };
    const attrs = [_]vk.VkVertexInputAttributeDescription{
        .{ .location = 0, .binding = 0, .format = vk.FORMAT_R32G32_SFLOAT, .offset = 0 },
        .{ .location = 1, .binding = 0, .format = vk.FORMAT_R32G32_SFLOAT, .offset = 8 },
        .{ .location = 2, .binding = 0, .format = vk.FORMAT_R32G32B32_SFLOAT, .offset = 16 },
    };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .vertexBindingDescriptionCount = 1,
        .pVertexBindingDescriptions = @ptrCast(&binding),
        .vertexAttributeDescriptionCount = attrs.len,
        .pVertexAttributeDescriptions = &attrs,
    };
    const input_assembly = vk.VkPipelineInputAssemblyStateCreateInfo{};
    const viewport_state = vk.VkPipelineViewportStateCreateInfo{};
    const rasterization = vk.VkPipelineRasterizationStateCreateInfo{};
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{};
    // Depth-test spento: il testo è 2D, ordinato dalla CPU.
    const depth_stencil = vk.VkPipelineDepthStencilStateCreateInfo{ .depthTestEnable = 0, .depthWriteEnable = 0 };
    // Alpha blending: colore del glifo sopra lo sfondo secondo la copertura.
    // colorWriteMask solo RGB → l'alpha resta quello di clear (opaco).
    const blend_attachment = vk.VkPipelineColorBlendAttachmentState{
        .blendEnable = 1,
        .srcColorBlendFactor = vk.BLEND_FACTOR_SRC_ALPHA,
        .dstColorBlendFactor = vk.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .colorBlendOp = 0, // ADD
        .srcAlphaBlendFactor = 0, // ZERO
        .dstAlphaBlendFactor = 1, // ONE
        .alphaBlendOp = 0,
        .colorWriteMask = vk.COLOR_WRITE_RGB,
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
    var pipeline: vk.VkPipeline = VK_NULL;
    try check(vk.vkCreateGraphicsPipelines(device, VK_NULL, 1, @ptrCast(&info), null, @ptrCast(&pipeline)));
    return pipeline;
}

/// Pipeline del ray-march voxel: triangolo a schermo intero senza vertex input,
/// niente depth/blend. Riusa il render pass principale (color+depth).
pub fn createVoxelPipeline(device: vk.VkDevice, render_pass: vk.VkRenderPass, layout: vk.VkPipelineLayout, vert: vk.VkShaderModule, frag: vk.VkShaderModule) !vk.VkPipeline {
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .stage = vk.SHADER_STAGE_VERTEX, .module = vert },
        .{ .stage = vk.SHADER_STAGE_FRAGMENT, .module = frag },
    };
    // Nessun vertex input: il triangolo fullscreen è generato da gl_VertexIndex.
    const dummy_bind = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = 0 };
    const dummy_attr = vk.VkVertexInputAttributeDescription{ .location = 0, .binding = 0, .format = 0, .offset = 0 };
    const vertex_input = vk.VkPipelineVertexInputStateCreateInfo{
        .vertexBindingDescriptionCount = 0,
        .pVertexBindingDescriptions = @ptrCast(&dummy_bind),
        .vertexAttributeDescriptionCount = 0,
        .pVertexAttributeDescriptions = @ptrCast(&dummy_attr),
    };
    const input_assembly = vk.VkPipelineInputAssemblyStateCreateInfo{};
    const viewport_state = vk.VkPipelineViewportStateCreateInfo{};
    const rasterization = vk.VkPipelineRasterizationStateCreateInfo{};
    const multisample = vk.VkPipelineMultisampleStateCreateInfo{};
    const depth_stencil = vk.VkPipelineDepthStencilStateCreateInfo{ .depthTestEnable = 0, .depthWriteEnable = 0 };
    const blend_attachment = vk.VkPipelineColorBlendAttachmentState{}; // scrive RGBA (default 0xF)
    const color_blend = vk.VkPipelineColorBlendStateCreateInfo{ .pAttachments = &blend_attachment };
    const dynamic_states = [_]u32{ 0, 1 }; // VIEWPORT, SCISSOR
    const dynamic = vk.VkPipelineDynamicStateCreateInfo{ .dynamicStateCount = dynamic_states.len, .pDynamicStates = &dynamic_states };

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
    var pipeline: vk.VkPipeline = VK_NULL;
    try check(vk.vkCreateGraphicsPipelines(device, VK_NULL, 1, @ptrCast(&info), null, @ptrCast(&pipeline)));
    return pipeline;
}
