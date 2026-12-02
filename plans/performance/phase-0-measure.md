# Phase 0: measure

Nothing in this set is measured. This phase is the measuring, with tools
that exist today and without a line added to the engine for it. Where
those tools can't show something, the file says so, and adding a counter
is then a decision, not a step.

An app is needed to drive the engine. NucleantMan is the one with the most
nodes and the tightest budget (8.3 ms, 120 fps, iPad and Chrome), and its
own plan (`NucleantMan/plans/performance/phase-0-measure.md`) already
sets up the cases: standing still, running, each stage. Use those. Add
one plain app case, a long list being scrolled in any NucleantUI example,
because a scroll is the frame that moves nodes and draws none.

Results go in `measurements.md` beside this file: the case, the device,
the number, the commit it was taken at.

## 0.1 Submissions and draws a frame

What phases 1 and 2 are about, as counts.

**On a Mac or an iPad: Instruments, Metal System Trace.** Each queue
submission is a Metal command buffer (MoltenVK's default: "one Metal
command buffer is required per command buffer queue submission"), and the
trace lists the command buffers of a frame and the encoders in each.

| Case | What to read | If the findings hold |
|---|---|---|
| A list, scrolled | command buffers a frame | 2, one of them with no encoder in it (1.1) |
| NucleantMan, standing still | command buffers a frame | 2, plus one for each canvas drawn |
| NucleantMan, running | command buffers a frame | 2, plus one for each canvas drawn: about 66 more on the reactor if that plan's 1.1 holds |
| Any | draws in the composite's render pass | one for each node in the window's list, in sight or not (2.2) |

**In Chrome: DevTools, Performance.** Record a second of the same cases.
In the flame chart, the bridge's `submit` (`Web/nucleant-webgpu.js`) is
one call per queue submission; count them per frame and read their self
time and total time. `writeBuffer` under the wasm side's flush shows how
much of a frame is memory being sent (3.3).

## 0.2 Where a frame's time goes

**Mac: Time Profiler, on a release build**, while the case runs. Read the
share of the main thread under:

- `VulkanRenderEngine.drawFrameUnpooled`, split into
  `VulkanRenderDevice.render`, `recordCompositePass`, `vkQueueSubmit`,
  `vkQueuePresentKHR`, `vkAcquireNextImageKHR`, `vkWaitForFences`;
- `CompositePipeline.record`;
- anything with `Observation` or `KeyPath` in it under those (2.4).

Time under `vkWaitForFences` or `vkAcquireNextImageKHR` is the frame
waiting for the display or the GPU, not work. Write it down separately:
it says whether the frame is bound by the CPU or by the GPU, which decides
whether phases 1 to 3 can show on that device at all.

**MoltenVK's own figures.** It can log what its side of each call costs,
with no change to the engine: run with

```sh
MVK_CONFIG_PERFORMANCE_TRACKING=1 MVK_CONFIG_PERFORMANCE_LOGGING_FRAME_COUNT=600
```

and read the queue and shader-compilation sections of what it prints.
The shader-compilation section is also the measurement for 5.1: how long
SPIR-V to MSL and the Metal compile take, and how often they run.

**iPad: the Metal HUD** for frame time and GPU time per case, as
NucleantMan's phase 0 has it.

**Chrome:** the same Performance recording as 0.1. Read the frame's total
script time and the share under `submit`.

## 0.3 Android, held turned

For 4.1. On a real device, not the emulator: run any example in the
device's natural orientation, then turned a quarter. Compare frame rate
(the system's GPU profiling bars, or `dumpsys gfxinfo`) and watch `logcat`
for swapchain messages from the driver.

If the turned case is far slower, 4.1 is confirmed and goes first.

If the tools can't tell: the engine has no counter for swapchain rebuilds
and none should be added to measure. Ask before adding one.

## 0.4 Load

For phase 5. Time from launch to the first frame of a NucleantMan stage,
on the Mac and in Chrome, and the same for going from one stage to the
next. In Chrome's recording, read the time under the bridge's `translate`
and under `createComputePipeline`.

## What counts

A change of 5% or more in a case's figure is a result. Under that, either
way, is noise: not a gain, not a regression, not worth a second run.
