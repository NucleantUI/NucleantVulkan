# Phase 4: waits and pacing

Where the main thread stands still for the display or the GPU, and where
the swapchain is rebuilt.

The frame's own waits are sound. `drawFrameUnpooled` waits for the fence
of the frame two back before it reuses that frame's command buffer, and
`render` does the same for the device's ring. With two frames in flight
both are normally signalled already. Neither is a finding.

## 4.1 Android: a swapchain rebuilt on every present while turned

**Today.** `createSwapchain` asks for an unrotated swapchain on Android,
on purpose and with the reason written down:

```swift
info.preTransform = caps.supportedTransforms & UInt32(VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR.rawValue) != 0
    ? VkSurfaceTransformFlagBitsKHR(rawValue: VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR.rawValue)
    : caps.currentTransform
```

and `drawFrameUnpooled` rebuilds the swapchain when a present says it
could be better:

```swift
let present = presentFrame(imageIndex: imageIndex, frame: frame)
if present == VK_ERROR_OUT_OF_DATE_KHR || present == VK_SUBOPTIMAL_KHR {
    recreateSwapchain()
}
```

On Android 10 and later, a present to a swapchain whose `preTransform`
is not the surface's current transform answers `VK_SUBOPTIMAL_KHR`,
every time: it is how the platform says "the compositor is rotating this
for you". On a device held away from its natural orientation the current
transform is a rotation, the engine's is identity, and so every present
is suboptimal.

If that is what happens, every frame in that orientation ends with
`recreateSwapchain`: a wait for all of the window's frames in flight, a
new swapchain, the old one destroyed, new image views, new framebuffers.
The guard inside it ("a swapchain recreate that didn't actually change
size") keeps the nodes from being resized. It doesn't keep the swapchain
from being rebuilt.

**How sure.** The two halves are certain: what the code does on
suboptimal, and what Android documents about identity `preTransform`.
That they meet on the user's devices is not seen. The emulator may not
report it. 0.3 is the check, on a real phone or tablet held turned.

**What to do.** Treat suboptimal from a present as a reason to rebuild
only when the surface's size no longer matches the swapchain's. The
engine already has the size from `getExtent()`, and `ensureSwapchain`
compares it at the top of every frame, so a real resize or rotation is
still caught one frame later at the latest:

```swift
if present == VK_ERROR_OUT_OF_DATE_KHR {
    recreateSwapchain()
}
// VK_SUBOPTIMAL_KHR: the image was presented. A change of size is
// picked up by ensureSwapchain on the next frame.
```

The acquire path already carries on after suboptimal, so this makes the
two agree.

**Check.** 0.3 before and after. Rotation still has to work: the
`android-rotation` change (#7 in this repo) is what must not regress:
turn the device, the content follows, nothing is stretched.

## 4.2 A command buffer and a fence for every one-off

**Today.** `oneTimeSubmit` allocates a command buffer, creates a fence,
submits, waits, frees both. `readPixels` goes through it, and NucleantUI
calls it for a render texture's readback and for clearing a shader's
image.

`ExternalTextureNode` already does the other thing for its writes: "made
on first use and reused for every frame after — a producer writes at
display rate, and allocating per write is churn for nothing."

**What to do.** The same on the device: one command buffer and one fence
kept for `oneTimeSubmit`, made on first use. The call waits for its own
submission before it returns, so the pair is free again by then.

**Cost today.** Small, and only where a host calls it often. Not a frame
path in anything I read. Do it when in the file for another reason.

## 4.3 The external texture's CPU path waits for a copy it needn't

**Today.** Both ways of writing an external texture go through
`submitWrite`, which submits and waits (`submitAndWait`). For an
IOSurface that is the design, and right: the producer takes the surface
back when the callback returns. For CPU pixels
(`writeExternalTexture(_:bgra:…)`) the bytes are copied into the node's
own staging buffer first, and the producer's buffer is not read again
after that. The wait then protects only what the node itself reuses for
the next write: the staging buffer, its one command buffer and its one
fence.

**What to do.** If a host writes CPU pixels at frame rate (CEF without
shared textures): give the node a slice of staging, a command buffer and
a fence per frame in flight, as `PixelBufferShaderNode` and the device's
ring have, and don't wait on that path. Otherwise nothing. The IOSurface
path keeps its wait.

**Check.** `CompositeTests` writes through this path and reads back.

## 4.4 Encoding for Metal on the main thread (an experiment)

**Today.** With MoltenVK's defaults a `vkQueueSubmit` is turned into
Metal on the thread that called it:

> If enabled, queue command submissions `vkQueueSubmit()` and
> `vkQueuePresentKHR()` will be processed on the thread that called the
> submission function. If disabled, processing will be dispatched to a
> GCD `dispatch_queue`.

(`MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS`, default on.) Every submission
of phase 1 is encoded on the main thread, between a frame's layout and
the next event.

**What to try.** Run with `MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=0` in
the environment, no code changed, and compare the main thread's share
in 0.2 and how the app feels. If it is clearly better it becomes a
second setting beside the argument-buffer one in
`withMoltenVKSettings`.

**Why it is only an experiment.** It moves work, it doesn't remove it.
Phase 1 removes it. And Skia submits on the same queue from the same
thread: order is MoltenVK's to keep, and it should, but this is the
kind of change to make with eyes on a device. Try it after phase 1, not
instead of it.

## 4.5 Order

4.1 first if 0.3 confirms it, ahead of everything in this set, for
Android. 4.4 is a run with an environment variable and can be tried any
time. 4.2 and 4.3 when someone is in those files.
