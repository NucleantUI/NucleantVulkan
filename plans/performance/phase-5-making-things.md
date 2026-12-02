# Phase 5: making things

What it costs to make a pipeline, a node, a buffer, a window. None of
this is in a frame that only draws. It is launch, loading a stage,
opening a window, a resize.

## 5.1 No pipeline cache

**Today.** Every pipeline in this repo is made with no cache:

```swift
vkCreateGraphicsPipelines(device, nil, 1, &info, nil, &pipeline)   // CompositePipeline, InstancedQuadPipeline, VKShader
vkCreateComputePipelines(device, nil, 1, &info, nil, &pipeline)    // TexGenComputePipeline
```

and there is no `VkPipelineCache` on the device for a host to use, so
NucleantUI's `ShaderPipeline` passes `nil` as well.

**What it costs.** On MoltenVK a pipeline is where the work is: the
SPIR-V is converted to Metal's shading language and compiled by Metal.
Without a cache that is done for every pipeline, also for the fortieth
made from the same shader. MoltenVK keeps the converted source in a
`VkPipelineCache` when it is given one. On other drivers the cache holds
the compiled pipeline itself.

It adds up where a host makes many pipelines from few shaders, which is
what NucleantUI does today (README, "Found at the edge"): a NucleantMan
stage makes a pipeline per shader slot.

**What to do.**

- A `VkPipelineCache` made with the device and destroyed with it,
  `public let pipelineCache` on `VulkanRenderDevice`.
- This repo's own four call sites pass it. None of them sees the render
  device today (`CompositePipeline` takes a `VulkanContext`,
  `InstancedQuadPipeline.create` a bare `VkDevice`), so each gains a
  parameter: `pipelineCache: VkPipelineCache? = nil`.
- Hosts pass `renderDevice.pipelineCache` where they pass `nil` now. That
  is one argument in NucleantUI, and theirs to change.

**Later, and separate:** the cache's data can be read out
(`vkGetPipelineCacheData`) and given back at the next launch, which
turns the first launch's conversions into every later launch's lookups.
It needs a place to keep a file per platform. Not part of this step.
Measure the in-memory cache first.

**Check.** 0.4, and MoltenVK's shader-compilation figures from 0.2:
conversions go from one per pipeline to one per distinct shader.
Nothing renders differently.

## 5.2 The composite's own shaders are compiled at every launch

**Today.** `createCompositePipeline` compiles the composite's two
shaders from source each time a window's engine is made:

```swift
let vertSPIRV = VKShaderCompiler.shared.getDefaultVertexSPIRV(),
let fragSPIRV = VKShaderCompiler.shared.compile(
    source:   Self.compositeFragmentSource,
    stage:    .fragment,
    filename: "engine_composite.frag"
),
```

`VKShaderCompiler` keeps what it compiled, so a second window is a
lookup. The first is a shader compiler started and run for two shaders
that never change, before the first frame can be drawn.

**What to do.** Keep the two shaders as SPIR-V words in the source:
written in PyShader, compiled once, the words checked in. The vertex
stage is six corners from the vertex index, the fragment stage one
texture read. `CompositePipeline` already takes words. The engine then
needs no compiler to put a window up.

Whether the compiler can then leave the engine's own dependencies is a
packaging question (`NucleantShader` is a product others use) and not
part of this.

**Check.** `CompositeTests` unchanged: the same pixels. 0.4 for the
time to the first frame.

## 5.3 A map and an unmap for every write

**Today.** `BufferAndMemory.update` (`VulkanContext.swift`):

```swift
var mapped: UnsafeMutableRawPointer?
vkMapMemory(device, memory, 0, VkDeviceSize(bytes), 0, &mapped)
if let mapped { mapped.copyMemory(from: data, byteCount: bytes) }
vkUnmapMemory(device, memory)
```

NucleantUI writes each shader's uniforms through it on every frame the
shader runs, and its arguments when they change: two driver calls
around a copy of a few dozen bytes, per shader per frame.

**What to do.** Map once when the buffer is made, keep the pointer in
`BufferAndMemory`, unmap in `destroy`. `update` is then the copy.

**This depends on 3.3.** In the browser the unmap is what sends the
buffer today, and memory left mapped is sent whole on every submit. Done
alone, this step would make every uniform buffer of every shader be
sent twice a frame. With 3.3's first option in place, `update` is the
copy and a flush of the range it wrote, and the browser sends exactly
that.

**Cost today.** Small per write. Two calls per shader per frame, on
paths where phase 1 and 2 remove far more. Do it after 3.3 or not at
all.

**Check.** NucleantUI's shader examples draw as before, on the Mac and
in Chrome: a uniform that didn't arrive is a shader standing still.

## 5.4 Memory, one allocation per image

**Today.** Every node image is its own `vkAllocateMemory`
(`makeImageNode`, `makePixelBufferNode`, the external texture), and
`findMemoryType` asks the physical device for its memory properties on
every call.

**What it costs.** A driver call per image made, and one of a limited
number of allocations a device allows (`maxMemoryAllocationCount`, 4096
on many drivers). NucleantUI gives a node to each view that draws by
itself, so a busy window has hundreds, and a resize or a stage change
makes and frees them in bursts.

**What to do.** Two steps, the first trivial:

1. Read the memory properties once, in the device's init, and have
   `findMemoryType` use them.
2. Only if 0.4 shows image creation in a load or a resize: allocate node
   images from larger blocks. That is an allocator, with its own
   questions (block size, when a block is given back), and it should not
   be started on a guess.

**Check.** For 1, nothing to see: `RenderDeviceTests` pass. For 2, its
own plan.

## 5.5 Order

5.1 first: it is the one with a likely large effect on a load, and it
is small. 5.2 with it or after. 5.4's first step whenever. 5.3 only
behind 3.3.
