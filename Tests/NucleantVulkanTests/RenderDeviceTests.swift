//
//  RenderDeviceTests.swift
//  NucleantVulkanTests
//
//  `VulkanRenderDevice` on macOS: made with no window at all, rendering and
//  reading back node work on its own, and shared by every engine it is
//  handed to — so one node shows in several windows, and one window going
//  away leaves the others (and the node) as they were.
//
//  The layers are never put in a window: a CAMetalLayer hands out drawables
//  with or without one, which is all a surface needs.
//
#if os(macOS)
import Testing
import QuartzCore
import Metal
import CVulkan
import VulkanCore
@testable import NucleantVulkan

/// One composite slot holding an `ExternalTextureNode` (written from the
/// CPU, readable back), an `ImageNode` (filled by a copy the device's
/// render records) or a `PixelBufferShaderNode` (written from the CPU,
/// uploaded by the device's render).
final class MetalTestSlot: RenderContainerNode, @unchecked Sendable {
    enum Context: RenderNodeContext {
        case texture(ExternalTextureNode<MetalTestSlot>)
        case image(ImageNode<MetalTestSlot>)
        case pixels(PixelBufferShaderNode<MetalTestSlot>)
    }

    let id: Int
    let context: Context
    var needsRender = true

    init(id: Int, context: Context) {
        self.id = id
        self.context = context
    }

    func observeContext() {
        switch context {
        case .texture(let node): observe(node)
        case .image(let node):   observe(node)
        case .pixels(let node):  observe(node)
        }
    }

    func update(device: Device, cmd: VkCommandBuffer) {
        switch context {
        case .texture(let node): node.update(device, slot: self, cmd: cmd)
        case .image(let node):   node.update(device, slot: self, cmd: cmd)
        case .pixels(let node):  node.update(device, slot: self, cmd: cmd)
        }
    }

    func destroyResources(device: Device) {
        switch context {
        case .texture(let node): node.destroyResources(device)
        case .image(let node):   node.destroyResources(device)
        case .pixels(let node):  node.destroyResources(device)
        }
    }

    func getImageView() -> VkImageView? {
        switch context {
        case .texture(let node): node.imageView
        case .image(let node):   node.imageView
        case .pixels(let node):  node.imageView
        }
    }
}

/// A layer with a drawable size, outside any window. The frame too, not only
/// the drawable size: MoltenVK reports the surface's extent from the layer's
/// bounds, and a zero extent has no swapchain.
private func makeLayer(width: Int, height: Int) -> CAMetalLayer {
    let layer = CAMetalLayer()
    layer.device = MTLCreateSystemDefaultDevice()
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = false
    layer.contentsScale = 1
    layer.frame = CGRect(x: 0, y: 0, width: width, height: height)
    layer.drawableSize = CGSize(width: width, height: height)
    return layer
}

/// 4×4 BGRA, every pixel different.
private func testPixels(seed: Int) -> [UInt8] {
    var pixels: [UInt8] = []
    for i in 0..<16 {
        pixels += [UInt8((i * 16 + seed) % 256), UInt8(255 - i * 16), UInt8(i * 7), 255]
    }
    return pixels
}

/// A 4×4 external texture holding `pixels`.
private func writtenTexture(
    _ pixels: [UInt8],
    on device: VulkanRenderDevice<MetalTestSlot>
) throws -> ExternalTextureNode<MetalTestSlot> {
    let node = try device.makeExternalTextureNode(width: 4, height: 4)
    let written = pixels.withUnsafeBytes { bytes in
        device.writeExternalTexture(node, bgra: bytes.baseAddress!, width: 4, height: 4, bytesPerRow: 16)
    }
    #expect(written)
    return node
}

/// On the main actor, as an app drives the engine — and so never alongside
/// ShaderToolsTests, which shares `VKShaderCompiler.shared` with it.
@MainActor
@Suite struct RenderDeviceTests {

    @Test func deviceRendersWithNoWindow() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let pixels = testPixels(seed: 5)
        let source = try writtenTexture(pixels, on: device)

        // A node whose content only a render produces: a copy out of the
        // source, recorded by its update.
        let copy = try device.makeImageNode(
            width: 4, height: 4,
            format: VK_FORMAT_B8G8R8A8_UNORM,
            viewFormat: VK_FORMAT_B8G8R8A8_UNORM
        )
        copy.pendingCopy = ImageCopy(source: source.image, sourceX: 0, sourceY: 0, x: 0, y: 0, width: 4, height: 4)
        let slots: [MetalTestSlot] = [.new(id: 1, context: .texture(source)), .new(id: 2, context: .image(copy))]

        #expect(device.readPixels(of: copy, id: 2) == nil)
        device.render(slots)

        #expect(device.readable.contains(1))
        #expect(device.readable.contains(2))
        #expect(device.readPixels(of: copy, id: 2) == pixels)

        for slot in slots { slot.destroyResources(device: device) }
    }

    /// A render over slots none of which needs rendering records nothing,
    /// so it submits nothing and leaves the device's frame cursor where it
    /// was; the next one that has work submits as before.
    @Test func renderWithNothingToRecordSubmitsNothing() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let node = try writtenTexture(testPixels(seed: 9), on: device)
        let slot = MetalTestSlot.new(id: 1, context: .texture(node))

        device.render([slot])
        #expect(device.readable.contains(1))

        let submitted = device.submitted, frame = device.frameIndex
        slot.needsRender = false
        device.render([slot])
        device.render([])
        #expect(device.submitted == submitted)
        #expect(device.frameIndex == frame)

        slot.needsRender = true
        device.render([slot])
        #expect(device.submitted == submitted + 1)
        #expect(device.frameIndex != frame)

        slot.destroyResources(device: device)
    }

    /// `beforeSubmit` runs once for a render that has work, in the order
    /// added, after every slot's update and before the device's submission
    /// — and not at all for a render with nothing to record.
    @Test func beforeSubmitRunsOnceBetweenTheUpdatesAndTheSubmission() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let first = try writtenTexture(testPixels(seed: 1), on: device)
        let second = try writtenTexture(testPixels(seed: 2), on: device)
        let slots: [MetalTestSlot] = [.new(id: 1, context: .texture(first)), .new(id: 2, context: .texture(second))]

        final class Seen { var calls: [String] = []; var published: [Bool] = []; var submitted: [UInt64] = [] }
        let seen = Seen()
        device.beforeSubmit.append { [unowned device] in
            seen.calls.append("a")
            // Each update publishes its node: both have run.
            seen.published.append(device.readable.contains(1) && device.readable.contains(2))
            seen.submitted.append(device.submitted)
        }
        device.beforeSubmit.append { seen.calls.append("b") }

        let before = device.submitted
        device.render(slots)
        #expect(seen.calls == ["a", "b"])
        #expect(seen.published == [true])
        // Not submitted yet when it ran; submitted once after.
        #expect(seen.submitted == [before])
        #expect(device.submitted == before + 1)

        // Nothing to record: no update, no submission, no call.
        for slot in slots { slot.needsRender = false }
        device.render(slots)
        #expect(seen.calls == ["a", "b"])

        // One slot with work is a render like any other.
        slots[1].needsRender = true
        device.render(slots)
        #expect(seen.calls == ["a", "b", "a", "b"])

        for slot in slots { slot.destroyResources(device: device) }
    }

    /// A window's frame runs it too: its node work goes through the
    /// device's render.
    @Test func beforeSubmitRunsForAWindowsFrame() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let engine = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 64, height: 64))
        let node = try writtenTexture(testPixels(seed: 4), on: device)
        engine.replace(id: 1, with: .texture(node))
        let slot = try #require(engine.node(withId: 1))

        final class Count { var value = 0 }
        let count = Count()
        device.beforeSubmit.append { count.value += 1 }

        for _ in 0..<3 { engine.drawFrame(1.0 / 60.0) }
        #expect(count.value == 3)
        slot.needsRender = false
        engine.drawFrame(1.0 / 60.0)
        #expect(count.value == 3)

        engine.remove(id: 1)
        node.destroyResources(device)
    }

    /// A window's frame is two submissions when a node needs rendering —
    /// the device's node work, then the composite — and the composite's
    /// alone when none does: what was published is still shown.
    @Test func frameThatOnlyCompositesSubmitsOnce() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let engine = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 64, height: 64))
        let pixels = testPixels(seed: 11)
        let node = try writtenTexture(pixels, on: device)
        engine.replace(id: 1, with: .texture(node))
        let slot = try #require(engine.node(withId: 1))

        for _ in 0..<2 { engine.drawFrame(1.0 / 60.0) }
        var submitted = device.submitted
        engine.drawFrame(1.0 / 60.0)
        #expect(device.submitted == submitted + 2)

        slot.needsRender = false
        submitted = device.submitted
        engine.drawFrame(1.0 / 60.0)
        #expect(device.submitted == submitted + 1)
        #expect(device.readable.contains(1))
        #expect(device.readExternalTexture(node) == pixels)

        engine.remove(id: 1)
        node.destroyResources(device)
    }

    /// Each frame written to a pixel-buffer node is what its image holds
    /// after the render that uploads it — through both of the staging
    /// buffer's slices and back to the first. 5 × 3, so a slice is 60
    /// bytes: no multiple of any granularity a flushed range is given in.
    @Test func pixelBufferNodeUploadsEachFrameItIsWritten() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let node = try device.makePixelBufferNode(width: 5, height: 3)
        let slot = MetalTestSlot.new(id: 7, context: .pixels(node))
        for seed in [1, 2, 3] {
            let frame = (0..<60).map { UInt8(($0 * 3 + seed * 50) % 256) }
            frame.withUnsafeBytes { node.write(pixels: $0) }
            device.render([slot])
            #expect(device.readPixels(of: node, id: 7) == frame, "frame \(seed)")
        }
        slot.destroyResources(device: device)
    }

    /// The device's lookup of a memory type, from what it read once, names
    /// the type the lookup that asks the GPU each time does.
    @Test func memoryTypeLookupAgreesWithAskingTheGPU() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let asking: any VulkanContext = device
        let hostVisible = VkMemoryPropertyFlags(
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT.rawValue | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT.rawValue)
        let deviceLocal = VkMemoryPropertyFlags(VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT.rawValue)
        for properties in [hostVisible, deviceLocal, 0] {
            // Every type allowed, then each one that has the properties alone.
            let any = device.findMemoryType(typeFilter: UInt32.max, properties: properties)
            #expect(any == asking.findMemoryType(typeFilter: UInt32.max, properties: properties))
            let only = UInt32(1) << any
            #expect(device.findMemoryType(typeFilter: only, properties: properties) == any)
        }
        let engine = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 32, height: 32))
        #expect(engine.findMemoryType(typeFilter: UInt32.max, properties: hostVisible)
            == device.findMemoryType(typeFilter: UInt32.max, properties: hostVisible))
    }

    /// One-off submissions run one after another on the device's kept
    /// command buffer and fence, each done when it returns — and one made
    /// from inside another's body runs on a pair of its own.
    @Test func oneTimeSubmitsReuseTheirCommandBuffer() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let pixels = testPixels(seed: 6)
        let node = try writtenTexture(pixels, on: device)

        var ran = 0
        let before = device.submitted
        for _ in 0..<3 { device.oneTimeSubmit { _ in ran += 1 } }
        #expect(ran == 3)
        #expect(device.submitted == before + 3)

        // Real work through it, twice over: the same bytes each time.
        #expect(device.readExternalTexture(node) == pixels)
        #expect(device.readExternalTexture(node) == pixels)

        var inner = false
        device.oneTimeSubmit { _ in
            device.oneTimeSubmit { _ in inner = true }
        }
        #expect(inner)
        #expect(device.readExternalTexture(node) == pixels)

        node.destroyResources(device)
    }

    /// A buffer `createBuffer` made comes back mapped and stays so: the
    /// seed is there to read, and `update` writes through the same mapping,
    /// the bytes it was given and no more.
    @Test func createdBufferStaysMappedAndUpdateWritesThroughIt() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let usage = VkBufferUsageFlags(VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT.rawValue)
        func held(_ buffer: BufferAndMemory, _ count: Int) throws -> [UInt8] {
            Array(UnsafeRawBufferPointer(start: try #require(buffer.mapped), count: count))
        }
        // 300 bytes: no multiple of 256, which a flushed range is rounded to.
        let seed = (0..<300).map { UInt8($0 % 251) }
        let buffer = seed.withUnsafeBytes { device.createBuffer(size: 300, usage: usage, seed: $0.baseAddress) }
        defer { buffer.destroy(device: device.device) }
        let mapped = buffer.mapped
        #expect(try held(buffer, 300) == seed)

        let head = [UInt8](repeating: 7, count: 40)
        head.withUnsafeBytes { buffer.update(device: device.device, data: $0.baseAddress!, bytes: 40) }
        #expect(buffer.mapped == mapped)
        #expect(try held(buffer, 300) == head + seed[40...])

        let whole = [UInt8](repeating: 9, count: 300)
        whole.withUnsafeBytes { buffer.update(device: device.device, data: $0.baseAddress!, bytes: 300) }
        #expect(try held(buffer, 300) == whole)

        let unseeded = device.createBuffer(size: 16, usage: usage)
        defer { unseeded.destroy(device: device.device) }
        #expect(unseeded.mapped != nil)
    }

    @Test func enginesShareTheDeviceTheyAreGiven() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let first = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 64, height: 48))
        let second = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 32, height: 32))

        #expect(first.renderDevice === device)
        #expect(second.renderDevice === device)
        // Each window still has a surface of its own.
        #expect(first.surface != second.surface)
    }

    @Test func engineWithoutADeviceMakesItsOwn() throws {
        let first = try VulkanRenderEngine<MetalTestSlot>(metalLayer: makeLayer(width: 32, height: 32))
        let second = try VulkanRenderEngine<MetalTestSlot>(metalLayer: makeLayer(width: 32, height: 32))
        #expect(first.renderDevice !== second.renderDevice)
    }

    @Test func oneNodeShowsInTwoWindows() throws {
        let device = try VulkanRenderDevice<MetalTestSlot>()
        let staying = try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 64, height: 64))
        var leaving: VulkanRenderEngine<MetalTestSlot>? =
            try VulkanRenderEngine<MetalTestSlot>(device: device, metalLayer: makeLayer(width: 64, height: 64))

        let pixels = testPixels(seed: 3)
        let node = try writtenTexture(pixels, on: device)
        staying.replace(id: 1, with: .texture(node))
        leaving!.replace(id: 1, with: .texture(node))

        for _ in 0..<3 {
            staying.drawFrame(1.0 / 60.0)
            leaving!.drawFrame(1.0 / 60.0)
        }
        #expect(device.readable.contains(1))

        // The window goes; the node is the device's, so it stays — for its
        // owner, and for the window still showing it.
        leaving = nil

        for _ in 0..<3 {
            staying.drawFrame(1.0 / 60.0)
        }
        #expect(device.readable.contains(1))
        #expect(device.readExternalTexture(node) == pixels)

        staying.remove(id: 1)
        node.destroyResources(device)
    }
}
#endif
