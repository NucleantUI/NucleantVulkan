//
//  CompositeTests.swift
//  NucleantVulkanTests
//
//  `CompositePipeline` putting node images over each other, as a window's
//  composite does: a node image holds premultiplied colour, and a
//  translucent one goes over what is under it with its alpha applied once.
//
//  Drawn into an offscreen image rather than a swapchain, so the result can
//  be read back.
//
#if os(macOS)
import Testing
import Observation
import CVulkan
import VulkanCore
import NucleantShader
@testable import NucleantVulkan

/// 4×4 BGRA, every pixel `bgra`.
private func filledTexture(
    _ bgra: [UInt8],
    on device: VulkanRenderDevice<MetalTestSlot>
) throws -> ExternalTextureNode<MetalTestSlot> {
    let pixels = Array([[UInt8]](repeating: bgra, count: 16).joined())
    let node = try device.makeExternalTextureNode(width: 4, height: 4)
    let written = pixels.withUnsafeBytes { bytes in
        device.writeExternalTexture(node, bgra: bytes.baseAddress!, width: 4, height: 4, bytesPerRow: 16)
    }
    #expect(written)
    return node
}

/// A 4×4 BGRA image to draw into and read back.
private struct Target {
    let image: VkImage
    let view: VkImageView
    let memory: VkDeviceMemory

    init(on device: VulkanRenderDevice<MetalTestSlot>) throws {
        var info = VkImageCreateInfo()
        info.sType         = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO
        info.imageType     = VK_IMAGE_TYPE_2D
        info.format        = VK_FORMAT_B8G8R8A8_UNORM
        info.extent        = VkExtent3D(width: 4, height: 4, depth: 1)
        info.mipLevels     = 1
        info.arrayLayers   = 1
        info.samples       = VK_SAMPLE_COUNT_1_BIT
        info.tiling        = VK_IMAGE_TILING_OPTIMAL
        info.usage         = VkImageUsageFlags(
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue | VK_IMAGE_USAGE_TRANSFER_SRC_BIT.rawValue
        )
        info.sharingMode   = VK_SHARING_MODE_EXCLUSIVE
        info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED
        var image: VkImage?
        try #require(vkCreateImage(device.device, &info, nil, &image) == VK_SUCCESS)
        let created = try #require(image)

        var requirements = VkMemoryRequirements()
        vkGetImageMemoryRequirements(device.device, created, &requirements)
        var alloc = VkMemoryAllocateInfo()
        alloc.sType           = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO
        alloc.allocationSize  = requirements.size
        alloc.memoryTypeIndex = device.findMemoryType(
            typeFilter: requirements.memoryTypeBits,
            properties: VkMemoryPropertyFlags(VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT.rawValue)
        )
        var memory: VkDeviceMemory?
        try #require(vkAllocateMemory(device.device, &alloc, nil, &memory) == VK_SUCCESS)
        let allocated = try #require(memory)
        vkBindImageMemory(device.device, created, allocated, 0)

        var viewInfo = VkImageViewCreateInfo()
        viewInfo.sType    = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO
        viewInfo.image    = created
        viewInfo.viewType = VK_IMAGE_VIEW_TYPE_2D
        viewInfo.format   = VK_FORMAT_B8G8R8A8_UNORM
        viewInfo.subresourceRange = VkImageSubresourceRange(
            aspectMask: VkImageAspectFlags(VK_IMAGE_ASPECT_COLOR_BIT.rawValue),
            baseMipLevel: 0, levelCount: 1, baseArrayLayer: 0, layerCount: 1
        )
        var view: VkImageView?
        try #require(vkCreateImageView(device.device, &viewInfo, nil, &view) == VK_SUCCESS)

        self.image = created
        self.view = try #require(view)
        self.memory = allocated
    }

    func destroy(on device: VulkanRenderDevice<MetalTestSlot>) {
        vkDestroyImageView(device.device, view, nil)
        vkDestroyImage(device.device, image, nil)
        vkFreeMemory(device.device, memory, nil)
    }
}

/// The composite pipeline as a window's engine makes it: the shader
/// compiled ahead of time, its image at the binding the shader names.
@MainActor
private func makeComposite(
    on device: VulkanRenderDevice<MetalTestSlot>, renderPass: VkRenderPass,
    pipelineCache: VkPipelineCache? = nil
) throws -> CompositePipeline {
    let shader = CompositePipeline.nodeImageShader
    return try CompositePipeline(
        context: device, slotCount: 1, renderPass: renderPass,
        vertSPIRV: shader.words, fragSPIRV: shader.words,
        vertexEntryPoint: shader.vertexEntryPoint, fragmentEntryPoint: shader.fragmentEntryPoint,
        firstBinding: shader.imageBinding,
        pipelineCache: pipelineCache
    )
}

/// On the main actor, as `RenderDeviceTests` is: `VKShaderCompiler.shared`
/// is not used from two tests at once.
@MainActor
@Suite struct CompositeTests {

    /// Translucent blue at half alpha over opaque grey (200): premultiplied,
    /// the blue image holds (0, 0, 128, 128). Applied once, its alpha gives
    /// (100, 100, 228), opaque. Applied twice, the blue would be 164.
    ///
    /// Both ways of recording it: `record` for each image, and the pipeline
    /// bound and the area set once with a `draw` for each, as a window's
    /// composite pass does.
    @Test(arguments: [false, true])
    func translucentImageGoesOverOnce(boundOnce: Bool) throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let grey = try filledTexture([200, 200, 200, 255], on: device)
        let blue = try filledTexture([128, 0, 0, 128], on: device)
        let target = try Target(on: device)
        let pass = try ColorAttachmentPass(device: device.device, format: VK_FORMAT_B8G8R8A8_UNORM)
        let renderPass = try #require(pass.renderPass)
        let framebuffer = try pass.makeFramebuffer(imageView: target.view, width: 4, height: 4)

        let composite = try makeComposite(on: device, renderPass: renderPass)
        let greySet = try composite.allocateNodeDescriptorSet()
        let blueSet = try composite.allocateNodeDescriptorSet()
        composite.updateDescriptorSet(greySet.set, imageViews: [grey.imageView])
        composite.updateDescriptorSet(blueSet.set, imageViews: [blue.imageView])

        let viewport = VkViewport(x: 0, y: 0, width: 4, height: 4, minDepth: 0, maxDepth: 1)
        let scissor = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
        device.oneTimeSubmit { cmd in
            pass.begin(cmd, framebuffer: framebuffer, width: 4, height: 4)
            if boundOnce {
                composite.bind(commandBuffer: cmd)
                composite.setArea(commandBuffer: cmd, viewport: viewport, scissor: scissor)
                composite.draw(commandBuffer: cmd, descriptorSet: greySet.set)
                composite.draw(commandBuffer: cmd, descriptorSet: blueSet.set)
            } else {
                composite.record(commandBuffer: cmd, descriptorSet: greySet.set, viewport: viewport, scissor: scissor)
                composite.record(commandBuffer: cmd, descriptorSet: blueSet.set, viewport: viewport, scissor: scissor)
            }
            vkCmdEndRenderPass(cmd)
        }

        let pixels = try #require(device.readPixels(of: target.image, width: 4, height: 4))
        for pixel in stride(from: 0, to: pixels.count, by: 4) {
            let bgra = Array(pixels[pixel..<pixel + 4]).map(Int.init)
            #expect(abs(bgra[0] - 228) <= 1, "blue \(bgra)")
            #expect(abs(bgra[1] - 100) <= 1, "green \(bgra)")
            #expect(abs(bgra[2] - 100) <= 1, "red \(bgra)")
            #expect(bgra[3] == 255, "alpha \(bgra)")
        }

        vkDestroyDescriptorPool(device.device, greySet.pool, nil)
        vkDestroyDescriptorPool(device.device, blueSet.pool, nil)
        vkDestroyFramebuffer(device.device, framebuffer, nil)
        target.destroy(on: device)
        grey.destroyResources(device)
        blue.destroyResources(device)
    }

    /// A pipeline made with separate words and `main` for both stages, at
    /// binding 0 — what `CompositePipeline` took before it had a shader of
    /// its own — still draws: the defaults are as they were.
    @Test func separateStagesAtBindingZeroStillDraw() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let grey = try filledTexture([200, 200, 200, 255], on: device)
        let target = try Target(on: device)
        let pass = try ColorAttachmentPass(device: device.device, format: VK_FORMAT_B8G8R8A8_UNORM)
        let renderPass = try #require(pass.renderPass)
        let framebuffer = try pass.makeFramebuffer(imageView: target.view, width: 4, height: 4)
        let compiler = VKShaderCompiler.shared
        let composite = try CompositePipeline(
            context: device, slotCount: 1, renderPass: renderPass,
            vertSPIRV: try #require(compiler.getDefaultVertexSPIRV()),
            fragSPIRV: try #require(compiler.compile(
                source: """
                #version 450
                layout(location = 0) in vec2 vTexCoord;
                layout(location = 0) out vec4 fragColor;
                layout(binding = 0) uniform sampler2D nodeImage;
                void main() { fragColor = texture(nodeImage, vTexCoord); }
                """,
                stage: .fragment,
                filename: "separate_stages_test.frag"
            ))
        )
        let set = try composite.allocateNodeDescriptorSet()
        composite.updateDescriptorSet(set.set, imageViews: [grey.imageView])
        device.oneTimeSubmit { cmd in
            pass.begin(cmd, framebuffer: framebuffer, width: 4, height: 4)
            composite.record(
                commandBuffer: cmd, descriptorSet: set.set,
                viewport: VkViewport(x: 0, y: 0, width: 4, height: 4, minDepth: 0, maxDepth: 1),
                scissor: VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
            )
            vkCmdEndRenderPass(cmd)
        }
        let opaqueGrey = Array([[UInt8]](repeating: [200, 200, 200, 255], count: 16).joined())
        #expect(device.readPixels(of: target.image, width: 4, height: 4) == opaqueGrey)

        vkDestroyDescriptorPool(device.device, set.pool, nil)
        vkDestroyFramebuffer(device.device, framebuffer, nil)
        target.destroy(on: device)
        grey.destroyResources(device)
    }

    /// An image goes onto the target as it is stored: its first texel at the
    /// target's top left, each row and column where it was. 4 × 4, opaque,
    /// every texel different.
    @Test func imageKeepsItsPlaceAndOrientation() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        var source: [UInt8] = []
        for i in 0..<16 { source += [UInt8(i * 16), UInt8(255 - i * 16), UInt8(i * 7 + 3), 255] }
        let node = try device.makeExternalTextureNode(width: 4, height: 4)
        #expect(source.withUnsafeBytes {
            device.writeExternalTexture(node, bgra: $0.baseAddress!, width: 4, height: 4, bytesPerRow: 16)
        })
        let target = try Target(on: device)
        let pass = try ColorAttachmentPass(device: device.device, format: VK_FORMAT_B8G8R8A8_UNORM)
        let renderPass = try #require(pass.renderPass)
        let framebuffer = try pass.makeFramebuffer(imageView: target.view, width: 4, height: 4)
        let composite = try makeComposite(on: device, renderPass: renderPass)
        let set = try composite.allocateNodeDescriptorSet()
        composite.updateDescriptorSet(set.set, imageViews: [node.imageView])

        device.oneTimeSubmit { cmd in
            pass.begin(cmd, framebuffer: framebuffer, width: 4, height: 4)
            composite.record(
                commandBuffer: cmd, descriptorSet: set.set,
                viewport: VkViewport(x: 0, y: 0, width: 4, height: 4, minDepth: 0, maxDepth: 1),
                scissor: VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
            )
            vkCmdEndRenderPass(cmd)
        }
        #expect(device.readPixels(of: target.image, width: 4, height: 4) == source)

        vkDestroyDescriptorPool(device.device, set.pool, nil)
        vkDestroyFramebuffer(device.device, framebuffer, nil)
        target.destroy(on: device)
        node.destroyResources(device)
    }

    /// Each way this package makes a pipeline, handed the device's pipeline
    /// cache, leaves what the driver built for it in that cache: the cache
    /// grows with every pipeline made from a shader it hadn't seen.
    @Test func pipelinesMadeWithTheDevicesCacheAreKeptInIt() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let cache = try #require(device.pipelineCache)
        func cached() -> Int {
            var size = 0
            #expect(vkGetPipelineCacheData(device.device, cache, &size, nil) == VK_SUCCESS)
            return size
        }
        let pass = try ColorAttachmentPass(device: device.device, format: VK_FORMAT_B8G8R8A8_UNORM)
        let renderPass = try #require(pass.renderPass)
        let compiler = VKShaderCompiler.shared
        let vertex = try #require(compiler.getDefaultVertexSPIRV())
        func fragment(_ body: String, _ name: String) throws -> [UInt32] {
            try #require(compiler.compile(
                source: """
                #version 450
                layout(location = 0) in vec2 vTexCoord;
                layout(location = 0) out vec4 fragColor;
                void main() { \(body) }
                """,
                stage: .fragment,
                filename: name
            ))
        }
        var size = cached()

        // The window's composite.
        let composite = try makeComposite(on: device, renderPass: renderPass, pipelineCache: cache)
        #expect(cached() > size, "CompositePipeline")
        size = cached()

        // A vertex + fragment node's pipeline.
        var layoutInfo = VkPipelineLayoutCreateInfo()
        layoutInfo.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO
        var layout: VkPipelineLayout?
        #expect(vkCreatePipelineLayout(device.device, &layoutInfo, nil, &layout) == VK_SUCCESS)
        let quad = try InstancedQuadPipeline.create(
            device: device.device, renderPass: renderPass, layout: try #require(layout),
            vertex: (vertex, "main"),
            fragment: (try fragment("fragColor = vec4(vTexCoord, 0.25, 1.0);", "quad_cache_test.frag"), "main"),
            pipelineCache: cache
        )
        #expect(cached() > size, "InstancedQuadPipeline")
        size = cached()

        // A compute pipeline.
        let compute = try TexGenComputePipeline(
            context: device,
            computeSPIRV: try #require(compiler.tryCompileCompute("""
            #version 450
            layout(local_size_x = 16, local_size_y = 16) in;
            layout(binding = 0, rgba8) uniform writeonly image2D outImage;
            layout(binding = 1) uniform Params { float blue; } params;
            void main() {
                imageStore(outImage, ivec2(gl_GlobalInvocationID.xy), vec4(0.0, 0.0, params.blue, 1.0));
            }
            """)),
            pipelineCache: cache
        )
        #expect(cached() > size, "TexGenComputePipeline")
        size = cached()

        // A fragment shader's own pipeline.
        let shader = VKShader(fragmentSource: """
        #version 450
        layout(location = 0) in vec2 vTexCoord;
        layout(location = 0) out vec4 fragColor;
        void main() { fragColor = vec4(vTexCoord, 0.75, 1.0); }
        """)
        try shader.createPipeline(
            device: device.device, renderPass: renderPass,
            extent: VkExtent2D(width: 4, height: 4),
            pipelineCache: cache
        )
        #expect(cached() > size, "VKShader")

        shader.cleanup(device: device.device)
        _ = compute
        vkDestroyPipeline(device.device, quad, nil)
        vkDestroyPipelineLayout(device.device, layout, nil)
        _ = composite
    }
}

/// Whether a change made by `change` is heard by something that read what
/// `read` reads.
private func isTracked(_ read: () -> Void, _ change: () -> Void) -> Bool {
    final class Heard: @unchecked Sendable { var value = false }
    let heard = Heard()
    withObservationTracking(read) { heard.value = true }
    change()
    return heard.value
}

/// A node tracks what its slot observes — `dirty` and the compute trio —
/// and nothing of what is read on every frame it draws or is composited.
@MainActor
@Suite struct NodeTrackingTests {

    /// A handle to set in place of none: a change is only heard when the
    /// value is another one. Never used for anything.
    private let handle = OpaquePointer(bitPattern: 0x10)

    @Test func vertFragNodeTracksOnlyWhatItsSlotObserves() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let target = try Target(on: device)
        let pass = try ColorAttachmentPass(device: device.device, format: VK_FORMAT_B8G8R8A8_UNORM)
        let node = try VertFragShaderNode<MetalTestSlot>(
            width: 4, height: 4, image: target.image, imageView: target.view, pass: pass
        )

        #expect(isTracked({ _ = node.dirty }, { node.dirty.toggle() }))
        #expect(isTracked({ _ = node.computePipeline }, { node.computePipeline = handle }))
        #expect(isTracked({ _ = node.computeLayout }, { node.computeLayout = handle }))
        #expect(isTracked({ _ = node.computeDescriptorSet }, { node.computeDescriptorSet = handle }))

        #expect(!isTracked({ _ = node.vertexCount; _ = node.instanceCount },
                           { node.vertexCount = 3; node.instanceCount = 9 }))
        #expect(!isTracked({ _ = node.width; _ = node.height }, { node.width = 8; node.height = 8 }))
        #expect(!isTracked({ _ = node.pipeline; _ = node.pipelineLayout; _ = node.descriptorSet },
                           { node.pipeline = handle; node.pipelineLayout = handle; node.descriptorSet = handle }))
        #expect(!isTracked({ _ = node.image; _ = node.imageView; _ = node.memory },
                           { node.image = handle!; node.imageView = handle!; node.memory = handle }))
        // The values set are the ones a draw reads.
        #expect(node.vertexCount == 3 && node.instanceCount == 9 && node.width == 8)
        #expect(node.pipeline == handle && node.imageView == handle)

        vkDestroyFramebuffer(device.device, node.framebuffer, nil)
        target.destroy(on: device)
    }

    @Test func pixelBufferNodeTracksOnlyWhatItsSlotObserves() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let node = try device.makePixelBufferNode(width: 4, height: 4)

        #expect(isTracked({ _ = node.dirty }, { node.dirty.toggle() }))
        #expect(isTracked({ _ = node.computePipeline }, { node.computePipeline = handle }))

        // A first write: content from none, on a node already dirty.
        #expect(!node.hasContent)
        #expect(!isTracked({ _ = node.hasContent }, { node.write(rgba: [UInt32](repeating: 0xFF00_00FF, count: 16)) }))
        #expect(node.hasContent)
        let image = node.image, imageView = node.imageView, memory = node.memory
        #expect(!isTracked({ _ = node.width; _ = node.height; _ = node.image; _ = node.imageView; _ = node.memory },
                           { node.width = 5; node.height = 5; node.image = handle!; node.imageView = handle!; node.memory = handle }))
        #expect(node.width == 5 && node.imageView == handle)
        // Its own again, to be freed.
        node.image = image
        node.imageView = imageView
        node.memory = memory

        node.destroyResources(device)
    }

    @Test func computeNodeTracksItsSlotsAndItsInputs() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let target = try Target(on: device)
        let node = OGLShaderNode<MetalTestSlot>(
            width: 4, height: 4, image: target.image, imageView: target.view, storageCapable: false
        )

        #expect(isTracked({ _ = node.dirty }, { node.dirty.toggle() }))
        #expect(isTracked({ _ = node.computePipeline }, { node.computePipeline = handle }))
        #expect(isTracked({ _ = node.descriptorsNeedRebind }, { node.descriptorsNeedRebind.toggle() }))
        #expect(isTracked({ _ = node.textureInputs }, { node.register(image: target.image, imageView: target.view) }))

        #expect(!isTracked({ _ = node.width; _ = node.height; _ = node.image; _ = node.imageView; _ = node.memory },
                           { node.width = 8; node.height = 8; node.image = handle!; node.imageView = handle!; node.memory = handle }))
        #expect(node.width == 8 && node.imageView == handle)

        target.destroy(on: device)
    }
}

/// When a present's answer makes the window's swapchain again.
@Suite struct SwapchainRebuildTests {
    private typealias Engine = VulkanRenderEngine<MetalTestSlot>

    /// A device held turned on Android: every present of the unrotated
    /// swapchain answers suboptimal. The first is answered with a new
    /// swapchain, the ones after it are not.
    @Test func suboptimalOnEveryPresentRebuildsOnce() {
        var rebuilt = false
        #expect(Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
        for _ in 0..<5 {
            #expect(!Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
        }
    }

    /// Suboptimal again after presents that had nothing to say is news: one
    /// more rebuild.
    @Test func suboptimalAfterAQuietPresentRebuildsAgain() {
        var rebuilt = false
        #expect(Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
        #expect(!Engine.rebuildsSwapchain(after: VK_SUCCESS, rebuiltForSuboptimal: &rebuilt))
        #expect(!rebuilt)
        #expect(Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
        #expect(!Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
    }

    /// Out of date always rebuilds, and the swapchain that follows is heard
    /// afresh.
    @Test func outOfDateAlwaysRebuilds() {
        var rebuilt = false
        #expect(Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
        #expect(Engine.rebuildsSwapchain(after: VK_ERROR_OUT_OF_DATE_KHR, rebuiltForSuboptimal: &rebuilt))
        #expect(Engine.rebuildsSwapchain(after: VK_ERROR_OUT_OF_DATE_KHR, rebuiltForSuboptimal: &rebuilt))
        #expect(!rebuilt)
        #expect(Engine.rebuildsSwapchain(after: VK_SUBOPTIMAL_KHR, rebuiltForSuboptimal: &rebuilt))
    }

    /// A present that failed some other way changes nothing.
    @Test func otherAnswersLeaveItAsItIs() {
        var rebuilt = true
        #expect(!Engine.rebuildsSwapchain(after: VK_ERROR_DEVICE_LOST, rebuiltForSuboptimal: &rebuilt))
        #expect(rebuilt)
        rebuilt = false
        #expect(!Engine.rebuildsSwapchain(after: VK_SUCCESS, rebuiltForSuboptimal: &rebuilt))
        #expect(!rebuilt)
    }
}

/// Where a window's composite draws a node, and the nodes it leaves out
/// because they cover no pixel there.
@Suite struct CompositeAreaTests {
    private typealias Engine = VulkanRenderEngine<MetalTestSlot>
    private let window = VkExtent2D(width: 100, height: 80)

    @Test func nodeWithoutARectFillsTheWindow() throws {
        let area = try #require(Engine.compositeArea(rect: nil, clip: nil, extent: window))
        #expect(area.viewport.x == 0 && area.viewport.y == 0)
        #expect(area.viewport.width == 100 && area.viewport.height == 80)
        #expect(area.scissor.offset.x == 0 && area.scissor.offset.y == 0)
        #expect(area.scissor.extent.width == 100 && area.scissor.extent.height == 80)
    }

    /// Half off the left edge: the viewport keeps the node's whole rect, so
    /// its image isn't squeezed, and the scissor is the part in sight.
    @Test func nodeHalfInSightIsCutNotSqueezed() throws {
        let area = try #require(Engine.compositeArea(rect: SIMD4(-20, 10, 40, 30), clip: nil, extent: window))
        #expect(area.viewport.x == -20 && area.viewport.width == 40)
        #expect(area.viewport.y == 10 && area.viewport.height == 30)
        #expect(area.scissor.offset.x == 0 && area.scissor.extent.width == 20)
        #expect(area.scissor.offset.y == 10 && area.scissor.extent.height == 30)
    }

    @Test func nodeOffTheWindowIsLeftOut() {
        #expect(Engine.compositeArea(rect: SIMD4(100, 0, 40, 30), clip: nil, extent: window) == nil)
        #expect(Engine.compositeArea(rect: SIMD4(-40, 0, 40, 30), clip: nil, extent: window) == nil)
        #expect(Engine.compositeArea(rect: SIMD4(0, 80, 40, 30), clip: nil, extent: window) == nil)
        #expect(Engine.compositeArea(rect: SIMD4(5_000_000_000, 0, 40, 30), clip: nil, extent: window) == nil)
    }

    @Test func nodeWithAnEmptyClipIsLeftOut() {
        #expect(Engine.compositeArea(rect: SIMD4(10, 10, 40, 30), clip: SIMD4(10, 10, 0, 30), extent: window) == nil)
        #expect(Engine.compositeArea(rect: nil, clip: SIMD4(200, 0, 40, 30), extent: window) == nil)
    }

    /// A row scrolled out of its scroll view: the clip is in sight and not
    /// empty, the row's own rect lies outside it.
    @Test func nodeOutsideItsClipIsLeftOut() {
        let clip = SIMD4<Double>(0, 20, 100, 40)
        #expect(Engine.compositeArea(rect: SIMD4(0, 60, 100, 20), clip: clip, extent: window) == nil)
        #expect(Engine.compositeArea(rect: SIMD4(0, 0, 100, 20), clip: clip, extent: window) == nil)
    }

    /// A row partly under its scroll view's edge: drawn, with the clip as
    /// the scissor.
    @Test func nodePartlyInsideItsClipKeepsTheClip() throws {
        let clip = SIMD4<Double>(0, 20, 100, 40)
        let area = try #require(Engine.compositeArea(rect: SIMD4(0, 50, 100, 20), clip: clip, extent: window))
        #expect(area.viewport.y == 50 && area.viewport.height == 20)
        #expect(area.scissor.offset.y == 20 && area.scissor.extent.height == 40)
    }
}
#endif
