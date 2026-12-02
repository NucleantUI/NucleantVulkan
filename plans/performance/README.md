# NucleantVulkan: what would make it run better

A read-through of the render library, answering one question: where does
a frame, or the making of something, spend work it doesn't need to?

Written 2026-12-02, against `master` at "Swift 6.3" (#12), the code that
release 0.1.4 plus that change holds.

## How to read this

- **Nothing here is measured.** Every finding comes from reading the code.
  The order is my judgment of where the time goes.
  [Phase 0](phase-0-measure.md) is the measuring, and it comes first: it
  confirms or drops each finding before any code changes.
- **Read in full:** `VulkanRenderEngine`, `VulkanRenderDevice`,
  `CompositePipeline`, `RenderNode`, `VulkanRenderNode`, every node in
  `Nodes/`, the external texture's CPU write path, all of `VulkanCore`,
  the browser stand-in's `vkw_command.c` and `vkw_queue.c`, and the
  submit loop of `Web/nucleant-webgpu.js`.
- **Only searched:** the external texture's IOSurface import and resize,
  `WgpuContext`, the rest of `CVulkanWasm`, `NagaWebGPU`, `NucleantShader`
  beyond the compiler's entry points, the Windows and Linux entry points,
  the build scripts. Findings about those say so.
- **Read outside this repo, to see how the engine is driven:**
  NucleantUI's `NucleantRenderNode`, the frame callback in `HostingWindow`,
  `ShaderPipeline`'s set-up and uniform writes, and NucleantSkia's
  `SkiaShaderNode.update` and `cskia_context_flush`. What I found there
  that isn't the engine's to fix is under "Found at the edge" below, and
  nowhere in the phases.
- Each phase file lists findings as: what the code does today, what it
  costs, what to do instead, and how to check it.

## The short version

The frame's shape is right: node work is recorded once on the device and
skipped for a node that didn't change, the composite samples finished
images, nothing waits for the GPU in the normal path, and NucleantUI
already runs no frame at all when nothing changed. What is left is
repeated work, and it grows with the number of nodes.

1. **A frame makes more queue submissions than it has work for.** The
   device submits its node work in one command buffer and the window its
   composite in another, every frame, and the first is submitted even when
   it is empty: a frame that only moved things, a scroll or a camera,
   still pays for it. On top of that every Skia canvas that was drawn
   submits by itself. On MoltenVK a submission is a Metal command buffer;
   in the browser it is an encoder, a `queue.submit` and a pass over all
   mapped memory. See [phase 1](phase-1-submissions.md).
2. **The composite repeats per node what it could do once, and draws nodes
   that cover no pixel.** The pipeline is bound again for every node, and
   a node scrolled out of sight or clipped to nothing is still bound and
   drawn. Each is small. There is one of each for every node on screen,
   every frame. See [phase 2](phase-2-composite-pass.md).
3. **In the browser each of those repeats costs more, and three things
   are the bridge's own.** Every pipeline bind makes the bridge set the
   blend constant again. Every draw whose viewport changed takes a 512
   byte slot and a bind group of its own, also when it needs neither.
   Memory left mapped is written to the GPU whole on every submit. And
   every pipeline made translates its SPIR-V again, also when the same
   words were translated a moment ago. See
   [phase 3](phase-3-browser-bridge.md).
4. **On Android the swapchain is probably rebuilt every frame while the
   device is held turned.** The engine asks for an unrotated swapchain and
   rebuilds it whenever a present answers "suboptimal", which is what
   Android answers to every present of an unrotated swapchain on a turned
   device. By reading and by Android's documented behaviour, not seen. If
   it holds it is the largest single cost in this set, on that platform
   only. See 4.1 in [phase 4](phase-4-waits-and-pacing.md).
5. **Nothing is kept when pipelines are made.** No pipeline cache, so the
   same shader is converted and compiled by the driver once for every
   pipeline made from it. This is load time, not frame time. See
   [phase 5](phase-5-making-things.md).

## Phases

| Phase | Topic | Why it is in this position | Size |
|---|---|---|---|
| [0](phase-0-measure.md) | Measure | Nothing below is measured. It also sets the numbers every later phase is compared with. | Small |
| [1](phase-1-submissions.md) | Submissions a frame | The cost that is paid on every platform and grows with what an app draws. 1.1 is a few lines. | Small, then medium |
| [2](phase-2-composite-pass.md) | The composite pass | Small per node, mechanical, and the browser's share of it (phase 3) gets cheaper with it. | Small |
| [3](phase-3-browser-bridge.md) | The browser bridge | The browser is where a frame's budget is tightest and where each engine call costs most. | Medium |
| [4](phase-4-waits-and-pacing.md) | Waits and pacing | 4.1 moves to the front if phase 0 confirms it. The rest is small. | Small |
| [5](phase-5-making-things.md) | Making things | Load time and resize, not the frame. | Small to medium |

Three changes stand alone and are a few lines each: 1.1 (no submission for
an empty render), 2.1 (bind the composite pipeline once) and 2.2 (don't
draw what covers nothing).

Phases 1, 2 and 3 touch different files and can go side by side. Do them
as one batch and measure once after it, not after each step.

## What I would not change

- **The split into device and window.** Node work on the device, one
  composite per window, releases that wait for the work in flight without
  blocking (`releaseAfterInFlightWork`). It is what lets one node show in
  two windows, and nothing in it costs a frame anything.
- **One draw per node in the composite.** Drawing every node in one
  instanced draw needs all node images in one descriptor set, which means
  arrays of textures indexed in the shader. MoltenVK does that through
  Metal argument buffers, which this engine turns off for a good reason
  (`VulkanRenderDevice+Metal.swift`), and WebGPU doesn't have it. Fewer
  nodes is the host's lever (one instanced view per kind, as NucleantMan's
  plan has it), and phase 2 makes each remaining node cheap.
- **Recording in the browser stand-in.** Commands are stored and written
  out as one stream per submit, so a frame crosses from wasm to JavaScript
  a handful of times and not once per call. The findings in phase 3 are
  inside that design, not against it.
- **Nearest sampling in the composite.** A node's image is its view's
  pixels, one for one. Where a host shows an image stretched, the filter
  is a question of how it looks, not of speed.
- **The lists.** `nodes` is an array searched by id on remove and replace,
  `readable` a set, `nodeSets` a dictionary. A few hundred lookups a frame
  is microseconds. Not worth a line of change.

## Found at the edge

These came up while reading how the engine is driven. They are not this
repo's to change, and none of them is in a phase. Listed so they aren't
lost.

- **NucleantSkia: a flush and a submit per canvas.** `SkiaShaderNode.update`
  calls `surface.flush`, which is Ganesh's `flush` and then `submit`
  (`cskia.cpp`), and in the browser a recording submitted
  (`cskia_webgpu.cpp`). So a frame with twenty canvases drawn makes twenty
  submissions before the engine's own two. Ganesh can flush each surface
  and submit once. Phase 1.3 is the engine's half: a place for a backend
  to do that once. The other half is NucleantSkia's.
- **NucleantUI: `vkDeviceWaitIdle` where the device has a release that
  doesn't block.** `ShaderSlotRegistry` drains the device before it
  rebinds a slot's descriptors, before it frees retired slots at the top
  of a frame, and on teardown. The second is in the frame path: every
  frame that follows a retired slot waits for the GPU to finish everything.
  `releaseAfterInFlightWork` is there for exactly this.
- **NucleantUI: the painter waits for the previous frame.** `NodePainter`
  calls `engine.waitForPreviousFrame()` before it draws into a painter
  canvas the last frame copied out of. That call is documented for a
  canvas written on another queue (ThorVG, on wgpu's). A Skia canvas is
  written on the engine's own queue, where queue order already keeps the
  draw behind the copies. If that reading is right the wait is not needed
  in the Skia build, and it is a wait for the GPU on the main thread in
  every frame that paints.
- **NucleantUI: a pipeline per shader slot.** `ShaderPipeline` makes a
  shader module, a set layout, a pipeline layout and a pipeline for every
  slot, also when sixty slots run the same SPIR-V. Phase 5.1 makes each
  of those cheaper from inside the engine. Making one and sharing it is
  NucleantUI's.

## Decisions that are yours

- **One submission a frame, or two** (1.2). One is less work per frame
  and a larger change: the device's own ring of command buffers stops
  being what a window's frame uses. 1.1 gets the common case for a few
  lines. I recommend 1.1 now and 1.2 only if phase 0 shows the second
  submission still costs something after it.
- **The hook for backends** (1.3). It is new public API on the device,
  there for NucleantSkia to use. Whether the engine should offer it is
  your call on what the engine is.
- **How mapped memory reaches the GPU in the browser** (3.3). The stand-in
  can't see a write through a mapped pointer, so today it sends everything
  on every submit. Sending only what was flushed is faster and asks every
  writer to say what it wrote. The file gives the options.
- **Submitting off the main thread on Apple** (4.4). One MoltenVK setting.
  It is an experiment, not a recommendation: it changes which thread
  encodes for Metal, and it wants your eye on how the app feels.
