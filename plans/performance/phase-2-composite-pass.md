# Phase 2: the composite pass

Every frame that runs, the window draws every node in its list onto the
swapchain: `recordCompositePass` walks `nodes`, and for each one
`recordComposite` looks up its image and descriptor set and
`CompositePipeline.record` draws it. That is right, and it stays one draw
per node (README, "What I would not change").

What it does per node is more than a draw needs. None of it is large.
All of it is paid once per node per frame, and an app like NucleantMan
has a few hundred nodes at 120 frames a second.

## 2.1 Bind the pipeline once a pass (standalone)

**Today.** `CompositePipeline.record` (`CompositePipeline.swift`):

```swift
vkCmdBindPipeline(commandBuffer, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline)
var set: VkDescriptorSet? = descriptorSet
vkCmdBindDescriptorSets(commandBuffer, VK_PIPELINE_BIND_POINT_GRAPHICS, pipelineLayout, 0, 1, &set, 0, nil)
var vp = viewport
var sc = scissor
vkCmdSetViewport(commandBuffer, 0, 1, &vp)
vkCmdSetScissor(commandBuffer, 0, 1, &sc)
vkCmdDraw(commandBuffer, 6, 1, 0, 0)
```

Five calls a node. The first is the same pipeline every time: there is
one composite pipeline per window.

**What it costs.** On a Vulkan driver, a call that changes nothing. On
MoltenVK, a bind marks the pipeline's state as changed, to be given to
Metal again before the next draw. In the browser it is the dearest: the
stand-in answers every bind with the pipeline's fixed stencil masks,
stencil reference and blend constants, and the bridge then calls
`setBlendConstant` before every draw (3.1).

**What to do.** Split `record` in two: `bind(commandBuffer:)` once after
`vkCmdBeginRenderPass`, and `draw(commandBuffer:descriptorSet:viewport:scissor:)`
per node. `record` can stay as the two together for anyone calling it
from outside (`CompositeTests` does).

While there: keep the last viewport and scissor given in
`recordCompositePass` and skip the two calls when a node's are the same.
Every node without a rect of its own takes the window's.

**Check.** `CompositeTests` unchanged. Draws in the composite pass in
0.1: same count, one pipeline bind.

## 2.2 Don't draw what covers nothing (standalone)

**Today.** `recordCompositePass` works out each node's viewport and
scissor and hands them to `recordComposite`, whatever they are. A node
can cover no pixel in two ways, and both are drawn:

- **Its scissor is empty.** `clampedScissor` says so itself: "an empty
  intersection comes back as a zero-extent rect, which draws nothing".
- **Its rect and its scissor don't meet.** A node with a
  `compositeScissor` keeps its own rect as the viewport and takes the
  clip as the scissor, and the two are never compared. A row scrolled out
  of a scroll view has a viewport outside a scissor that isn't empty.

Either way nothing reaches the screen, and the engine still looks up the
node's image view and descriptor set, binds the set and records the
draw. The GPU then throws the quad away.

Nodes like that are common, not a corner:

- a `Shader` view scrolled out of its scroll view;
- a view moved off the window by its container: a camera's plane, a
  page not shown, a chunk of a tiled stage outside the viewport;
- a view clipped to nothing by an animation.

**What to do.** In `recordCompositePass`, after the viewport and scissor
are known and before `recordComposite`: skip the node when the
intersection of its rect, its scissor and the window is empty. One test
covers both ways, and a node wholly off the window with them.

**What it leaves.** A node in sight whose image is all transparent is
still drawn: the engine can't know. That is the host's to say, by taking
the node out of the list or returning no image view (`getImageView()`
returning `nil` already skips it).

**Check.** A window's frame can't be read back in a test, so make the
test the unit: the intersection as an internal function beside
`clampedScissor`, tested for a rect outside its scissor, a rect off the
window, an empty scissor, and a rect half in (drawn, scissor cut to the
part in sight). `RenderNodeCheckTests.windowResizeResizesFillingSlots`
already runs frames with a placed node and stays as the "still runs"
check. In 0.1, the composite's draws go from "nodes in the list" to
"nodes in sight".

## 2.3 A descriptor set for a node nobody sees

Follows from 2.2 and needs nothing more: today the first frame a node is
composited allocates its set, and a pool to hold it, in sight or not.
With 2.2 a node that never comes into sight never gets one.

## 2.4 Tracked properties read every frame

**Today.** The engine reads a node's `imageView` once per node per frame
for the composite, through `getImageView()`. On three of this repo's
nodes that read goes through Observation: `OGLShaderNode`,
`VertFragShaderNode` and `PixelBufferShaderNode` are `@Observable` with
every stored property tracked. `ImageNode` and `ExternalTextureNode`
were already changed, and say why:

> Only what the container observes (`dirty`, the compute trio) is
> tracked. The rest is read on every pass and frame — and on a generic
> class a tracked access instantiates its key path each time, demangling
> included, which cost more than the whole lookup it sat in.

`VertFragShaderNode` is the one NucleantUI uses (a vertex and fragment
module's view), and it is the node NucleantMan's plan moves toward: one
instanced view per kind. Its `update` reads `width`, `height`,
`pipeline`, `pipelineLayout`, `descriptorSet`, `framebuffer`,
`vertexCount` and `instanceCount` on every frame it draws, all tracked,
none observed by anything.

**What to do.** The same split in the three nodes: `@ObservationIgnored`
on everything but `dirty`, `computePipeline`, `computeLayout` and
`computeDescriptorSet`, which is the whole of what
`RenderContainerNode.observe` reads. For `OGLShaderNode`,
`descriptorsNeedRebind` and `textureInputs` stay tracked: `observeInputs`
and whoever builds its pipeline read them.

One thing to check per property before ignoring it: that nothing outside
observes it. In this repo nothing does. NucleantUI is the other reader
to grep (`instanceCount` is the likely one: a view that changes its
instance count sets `dirty` too, or it wouldn't redraw today).

**Cost today.** Unknown. 0.2 shows it as time under `Observation` and
`KeyPath` inside `drawFrameUnpooled`. If nothing shows there, skip this.

**Check.** `RenderNodeCheckTests` (what a slot observes and when
`needsRender` flips) unchanged.

## 2.5 One pool per descriptor set

**Today.** Each node's composite set gets a pool of its own
(`allocateNodeDescriptorSet`), to keep MoltenVK from packing several
sets of one layout into one Metal argument buffer at an offset Metal
rejects. Since then the engine turns argument buffers off altogether on
Apple (`VulkanRenderDevice+Metal.swift`,
`MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS = never`), for another reason.

**What to do.** Nothing yet. If argument buffers are off, the packing
this guards against can't happen, and one pool for all composite sets
would do. But the setting is only applied where the layer-settings
extension is there, and the pools cost a creation each, once per node,
not per frame. Worth a look only if 0.4 shows node creation in a load.
Noted here so the question has been asked.

## 2.6 Order

2.1 and 2.2 together: both are in `recordCompositePass` and
`CompositePipeline`, both are a few lines. 2.4 after phase 0 says it
shows.
