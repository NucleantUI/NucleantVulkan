# Phase 1: submissions a frame

A frame should reach the queue once. Today it reaches it twice from the
engine, and once more for every Skia canvas that was drawn.

What a submission costs depends on the platform:

- **MoltenVK:** a Metal command buffer made, encoded and committed, on
  the thread that called `vkQueueSubmit` (the main thread, with
  MoltenVK's defaults), and an autorelease pool drained.
- **The browser:** a `GPUCommandEncoder`, a `queue.submit`, a promise for
  its completion, a write of the submit's arena, and a walk over all
  mapped memory (3.3).
- **A native Vulkan driver:** the least of the three, and still a
  system call and a fence.

## 1.1 No submission for a render with nothing in it (standalone)

**Today.** `VulkanRenderEngine.drawFrameUnpooled` calls
`renderDevice.render(nodes)` on every frame, and `render` does the same
thing whatever the nodes need (`VulkanRenderDevice.swift`):

```swift
vkWaitForFences(device, 1, &fenceOpt, VK_TRUE, UInt64.max)
runFinishedReleases()

vkResetCommandBuffer(cmd, 0)
…
vkBeginCommandBuffer(cmd, &begin)
for slot in slots {
    slot.update(device: self, cmd: cmd)
}
vkEndCommandBuffer(cmd)

vkResetFences(device, 1, &fenceOpt)
let result = submit(cmd, fence: fence)
```

A frame runs for two reasons: a node needs rendering, or a layout pass
ran (NucleantUI: `host.didRunPass || nodes.contains(where: { $0.needsRender })`).
In the second case alone, which is every frame of a scroll and every
frame a camera moves views that didn't change, no slot records anything
and the device still waits a fence, begins, ends and submits an empty
command buffer.

**What to do.** In `render`, before the fence wait: if no slot has
`needsRender`, run the finished releases and return. `needsRender` is
already in `RenderContainerNode`. The container this repo generates
(`RenderNodeSource.swift`) and NucleantUI's own both return from `update`
at once without it and clear it after, so a render over slots that are
all clear records nothing today either.

```swift
guard slots.contains(where: { $0.needsRender }) else {
    runFinishedReleases()
    return
}
```

One thing to hold on to: `frameIndex` must not advance on the early
return. It names the staging slice a `PixelBufferShaderNode` may write,
and the slice is safe because that slot's fence was waited.

**Check.** `RenderDeviceTests` as they are (a device rendering with no
window, one node in two windows). Add: a render over slots none of which
needs rendering submits nothing (`submitted` unchanged), and the frame
after it still composites what was there. Case "a list, scrolled" in 0.1
goes from two command buffers a frame to one.

## 1.2 The node work and the composite in one submission

**Today.** When nodes do need rendering, the frame is two submissions on
the same queue, back to back: the device's command buffer with the node
work, then the window's with the composite. Nothing runs between them.
Two fences waited, two command buffers reset and begun, two submits.

**What to do.** Let the window hand its command buffer to the device:
the device records the node work into it, the window records its
composite after, and the frame is submitted once.

```swift
// VulkanRenderDevice
public func record(_ slots: [RenderNode], into cmd: VkCommandBuffer)
```

`render(_:)` stays as it is for nodes no window shows (a
`RenderTexture` drawn with no window, the tests' device with no
surface).

**What has to be settled first.** This is why it is a decision and not a
step:

- **`frameIndex` and the staging slices.** `PixelBufferShaderNode` stages
  into the slice `device.frameIndex` names, proven idle by the device's
  render fence. With the work in a window's command buffer the proof has
  to come from that window's fence: the slice index would be the window's
  frame index, handed to `record`. A node shown in two windows is then
  staged by whichever records it, as today.
- **Two windows on one device.** Each window's frame would carry the node
  work for the nodes in its own list. A node in both lists is recorded by
  the first frame that finds it needing rendering, as today, and the
  second window samples it one submission later, as today.
- **The device's ring** (`renderCommandBuffers`, `renderFences`) stays
  for `render(_:)`.

**Recommendation.** Do 1.1, measure, and take this on only if the second
submission still shows in 0.2 on frames that draw.

**Check.** `RenderDeviceTests.oneNodeShowsInTwoWindows`, and the
browser's `engineCompositesAPixelBufferNodeOntoTheCanvas`
(`WebGPUStandInTests`), which is the staging-slice case.

## 1.3 A place for a backend to submit once

**Today.** A node's `update` is given the device's command buffer to
record into. A backend that can't record into someone else's command
buffer, which is what Skia is, has no other moment in the frame: so
`SkiaShaderNode.update` flushes its surface and submits, there, for each
canvas (NucleantSkia; see "Found at the edge" in the README). The
engine's contract is what leaves it no choice. There is no "all updates
are recorded, the device is about to submit" for it to hang one submit
on.

**What to do.** One hook on the device, run once per render after every
slot's `update` and before the device's submit:

```swift
// VulkanRenderDevice
/// Run once per render, after every slot's update and before the
/// device's own submission: for a backend that gathers its nodes' work
/// and submits it once.
public var beforeSubmit: [() -> Void] = []
```

A backend's nodes then flush without submitting in `update`, and its one
closure submits what they gathered. Queue order is unchanged: the
backend's submission still goes ahead of the device's, which holds the
barriers that hand its images to the composite.

The engine's half is those few lines and their place in `render` (and in
`record`, if 1.2 is done). It knows nothing of Skia: the hook is a list of
closures, as neutral as `onUpdate` is.

**What it would come to.** For a frame in which K canvases were drawn:
K + 2 submissions today, 2 after 1.3 and its use in NucleantSkia, 1 with
1.2 as well. K is small in a plain app. In NucleantMan it is every enemy,
shot and boss while the camera moves, if that plan's 1.1 holds.

**Check.** In this repo: the hook runs once per render that submits, not
at all for a render 1.1 skips, and after every `update`. The gain itself
shows only once NucleantSkia uses it: case "NucleantMan, running" in 0.1.

## 1.4 Order

1.1 first: a few lines, standalone, and it removes the empty submission
that 1.3's check would otherwise count. Then 1.3, because its gain grows
with what an app draws. 1.2 last, and only if measured.
