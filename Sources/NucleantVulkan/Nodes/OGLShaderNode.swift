//
//  OGLShaderNode.swift
//  NucleantVulkan
//
import Observation
@preconcurrency import CVulkan


/// What the container observes (`dirty`, the compute trio) is tracked,
/// and what this node's own input tracking and its pipeline's builder read
/// (`descriptorsNeedRebind`, `textureInputs`). The rest is read on every
/// frame — the same split as `ImageNode`, for the same reason.
@Observable
public final class OGLShaderNode<ContainerNode: RenderContainerNode>: VulkanRenderNode, @unchecked Sendable {

    public typealias Device = VulkanRenderDevice<ContainerNode>

    // public struct TextureInput {
    // ^ promoted to an @Observable class: a struct copy freezes the
    //   handles at registration — a live reference lets the owner write
    //   new handles in after a rebuild and this node notices on its own.

    /// A live slot for an extra image the shader samples alongside its
    /// output target (e.g. another node's rendered VkImage). The owner
    /// keeps the instance it registered and writes fresh handles into it
    /// when it rebuilds (resize) — this node observes both fields and
    /// flags itself `dirty` + `descriptorsNeedRebind`. Handles stay
    /// borrowed: whoever created the image keeps owning and freeing it.
    @Observable
    public final class TextureInput {
        public var image:     VkImage
        public var imageView: VkImageView

        public init(image: VkImage, imageView: VkImageView) {
            self.image     = image
            self.imageView = imageView
        }
    }

    @ObservationIgnored public var width:  UInt32
    @ObservationIgnored public var height: UInt32

    @ObservationIgnored public var image:     VkImage
    @ObservationIgnored public var imageView: VkImageView
    /// The allocation backing `image` — carried for whoever tears the
    /// node down, same contract as `ThorShaderNode.memory`.
    @ObservationIgnored public var memory:    VkDeviceMemory?

    public var computePipeline:      VkPipeline?
    public var computeLayout:        VkPipelineLayout?
    public var computeDescriptorSet: VkDescriptorSet?
    public var dirty:                Bool = true

    /// Set when an input changed after the descriptor set was written —
    /// descriptor sets snapshot the bound VkImageView, so a redraw alone
    /// keeps sampling the old image. Whoever builds this node's pipeline
    /// consumes it: re-write the descriptor set behind a drain/fence,
    /// then clear the flag.
    public var descriptorsNeedRebind: Bool = false

    /// True when `image` carries STORAGE usage, so the compute shader may
    /// bind it as its output storage image.
    public let storageCapable: Bool

    /// The image's actual current Vulkan-tracked layout — same
    /// stale-oldLayout contract as `ThorShaderNode.currentLayout`.
    @ObservationIgnored var currentLayout: VkImageLayout

    /// Sampled inputs for the compute pass, in binding order. Whoever
    /// builds the node's pipeline/descriptor set consumes these.
    public private(set) var textureInputs: [TextureInput] = []

    public init(
        width:                UInt32,
        height:               UInt32,
        image:                VkImage,
        imageView:            VkImageView,
        memory:               VkDeviceMemory?   = nil,
        storageCapable:       Bool              = true,
        computePipeline:      VkPipeline?       = nil,
        computeLayout:        VkPipelineLayout? = nil,
        computeDescriptorSet: VkDescriptorSet?  = nil
    ) {
        self.width                = width
        self.height               = height
        self.image                = image
        self.imageView            = imageView
        self.memory               = memory
        self.storageCapable       = storageCapable
        // A shader-only image starts in GENERAL (set by its creator) —
        // there is no color-attachment draw phase ahead of the compute
        // pass that would justify COLOR_ATTACHMENT_OPTIMAL.
        self.currentLayout        = VK_IMAGE_LAYOUT_GENERAL
        self.computePipeline      = computePipeline
        self.computeLayout        = computeLayout
        self.computeDescriptorSet = computeDescriptorSet
        observeInputs()
    }

    public func register(textureInput: TextureInput) {
        textureInputs.append(textureInput)
        dirty = true
    }

    /// Convenience wrap — returns the created slot so the caller can hold
    /// on and write new handles into it later; discard the result for
    /// fire-and-forget static inputs.
    @discardableResult
    public func register(image: VkImage, imageView: VkImageView) -> TextureInput {
        let input = TextureInput(image: image, imageView: imageView)
        register(textureInput: input)
        return input
    }

    /// Track in-place mutation of every registered input — and the input
    /// list itself, so a fresh registration re-arms coverage over it. One
    /// registration fires once, so `onChange` re-arms after flagging.
    /// Weak `self` on both closures: each input's registrar holds the
    /// onChange until it fires, so a strong capture would cycle this node
    /// with its own inputs.
    private func observeInputs() {
        withObservationTracking { [weak self] in
            guard let self else { return }
            for input in self.textureInputs {
                _ = input.image
                _ = input.imageView
            }
        } onChange: { [weak self] in
            guard let self else { return }
            self.descriptorsNeedRebind = true
            self.dirty = true
            self.observeInputs()
        }
    }
}


extension OGLShaderNode {
    /// The shader-only counterpart of the thor/skia update: no canvas draw —
    /// the compute dispatch writes the whole image. Without an installed
    /// pipeline the node has no content, so it stays unpublished (never
    /// enters `readable`) instead of compositing garbage.
    public func update(_ device: Device, slot: ContainerNode, cmd: VkCommandBuffer) {
        guard slot.needsRender else { return }
        guard let pipeline = computePipeline,
              let layout   = computeLayout,
              let ds       = computeDescriptorSet
        else { return }

        engineImageBarrier(
            cmd,
            image:     image,
            srcLayout: currentLayout,
            srcAccess: VkAccessFlags(VK_ACCESS_SHADER_READ_BIT.rawValue) | VkAccessFlags(VK_ACCESS_SHADER_WRITE_BIT.rawValue),
            srcStage:  VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            dstLayout: VK_IMAGE_LAYOUT_GENERAL,
            dstAccess: VkAccessFlags(VK_ACCESS_SHADER_READ_BIT.rawValue) | VkAccessFlags(VK_ACCESS_SHADER_WRITE_BIT.rawValue),
            dstStage:  VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT
        )
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline)
        var descSet: VkDescriptorSet? = ds
        vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &descSet, 0, nil)
        vkCmdDispatch(cmd, (width + 7) / 8, (height + 7) / 8, 1)
        engineImageBarrier(
            cmd,
            image:     image,
            srcLayout: VK_IMAGE_LAYOUT_GENERAL,
            srcAccess: VkAccessFlags(VK_ACCESS_SHADER_WRITE_BIT.rawValue),
            srcStage:  VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
            dstLayout: VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
            dstAccess: VkAccessFlags(VK_ACCESS_SHADER_READ_BIT.rawValue),
            dstStage:  VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT
        )
        currentLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        device.readable.insert(slot.id)
        // slot.needsRender deliberately not cleared — same steady-state as
        // the thor/skia node updates until the canvas side drives updates
        // through the Observation chain.
    }

    /// Free the image/view/memory this node owns, once no frame in flight —
    /// in any window — still samples it. Registered `textureInputs` are
    /// borrowed (their creator owns and frees them), so they are left
    /// untouched here.
    public func destroyResources(_ device: Device) {
        let vkDevice = device.device
        let imageView = imageView, image = image, memory = memory
        device.releaseAfterInFlightWork {
            vkDestroyImageView(vkDevice, imageView, nil)
            vkDestroyImage(vkDevice, image, nil)
            if let memory {
                vkFreeMemory(vkDevice, memory, nil)
            }
        }
    }
}
