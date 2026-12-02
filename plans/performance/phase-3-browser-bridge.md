# Phase 3: the browser bridge

In the browser the engine's Vulkan calls go to a stand-in
(`Sources/CVulkanWasm`). It stores the commands, and at `vkQueueSubmit`
writes them out as one stream of words that `Web/nucleant-webgpu.js`
turns into WebGPU calls. That design is right: a frame crosses from wasm
to JavaScript a few times, not once per call.

Inside it, four things are done more often than they are needed. Chrome
is where NucleantMan's 8.3 ms is tightest, and a WebGPU call from
JavaScript costs more than the Vulkan call it stands for, so each of
these weighs more here than its native twin.

Read for this phase: `vkw_command.c`, `vkw_queue.c`, the mapped-memory
part of `vkw_memory.c`, and in the bridge `submit`, `bindGroupFor`,
`drawBindGroup`, `pipelineVariant` and `translate`. The Rust side
(`NagaWebGPU`) only searched.

## 3.1 The blend constant, set again before every draw

**Today.** When a pipeline is bound, the stand-in writes out the state
the pipeline fixes (`vkw_queue.c`, `VKW_CMD_BIND_PIPELINE`): stencil
masks, stencil reference, blend constants, unless each is dynamic. The
bridge keeps them as the "logical" state:

```js
case OP.SET_BLEND_CONSTANT:
  logical.blendConstant = [floats[i], floats[i + 1], floats[i + 2], floats[i + 3]];
```

and before a draw compares it with what the pass was last given:

```js
if (applied.blendConstant !== logical.blendConstant) {
  pass.setBlendConstant(logical.blendConstant);
  applied.blendConstant = logical.blendConstant;
}
```

That compares two arrays by identity. Every bind makes a new array, so
after every bind the next draw calls `setBlendConstant`, with the same
four numbers as before. The composite binds its pipeline for every node
(2.1): one `setBlendConstant` per node per frame, none of them needed.

`logical.stencilMasks` is a new array per bind too. It costs less: it is
only read by `pipelineVariant`, which returns early for a pipeline
without stencil.

**What to do.** Two changes, either of which ends it, and both are
right:

- 2.1: bind the composite pipeline once a pass.
- In the bridge, compare the four values, not the arrays. And in the
  stand-in, write a pipeline's fixed state only when the pipeline bound
  is a different one from the last (`st.pipeline[point]` is already
  kept).

**Check.** `WebGPUStandInTests.blendConstantsScaleTheSource` and
`stencilWrittenWithDynamicMasksDecidesWhereLaterDrawsLand` unchanged.

## 3.2 A slot and a bind group for every draw

**Today.** WebGPU wants a viewport inside its target, Vulkan doesn't, so
the stand-in clamps the viewport and gives the vertex stage a remap that
undoes the clamp. The remap and the push constants travel in a 512 byte
slot of the submit's arena (`NWG_DRAW_DATA_SLOT`), bound with a dynamic
offset. A new slot is taken whenever the viewport or the push constants
changed since the last draw:

```c
static void flush_viewport(stream_t *s, cb_state_t *st) {
    …
    st->viewportDirty = 0;
    st->drawDataDirty[NWG_BIND_GRAPHICS] = 1;
}
```

The composite sets a viewport per node, so every node takes a slot: 512
bytes of arena and a `setBindGroup` with dynamic offsets per draw. For a
node that lies inside the window the remap is the identity, (1, 1, 0, 0),
and the composite has no push constants. The slot holds the same bytes
as the one before it.

Every render pipeline's vertex stage carries the remap
(`NagaWebGPU/src/lib.rs`, `add_viewport_fix` for every vertex stage), so
this holds for every draw, not only the composite's.

**What to do.** In `flush_draw_data`: before taking a slot, compare the
bytes it would hold (remap, then push constants) with the last slot
written for that bind point in this submit. The same: keep the old
offset, write nothing. The bridge already skips the `setBindGroup` when
the offset didn't change (`applied.draw !== offset`).

For three hundred nodes a frame that is 150 KB of arena not written and
three hundred `setBindGroup` calls not made.

**Check.** `viewportPastTheFramebufferEdgeMapsAsOnVulkan` and
`pushConstantsReachEveryDraw` are the two tests this could break: a
draw off the edge after one inside must still get its own remap, and
push constants changed between two draws must reach the second.

## 3.3 All mapped memory, sent on every submit

**Today.** `vkQueueSubmit` ends with (`vkw_queue.c`):

```c
// Coherent memory: whatever the host wrote into still-mapped memory is
// visible to this submit, as on a Vulkan driver.
vkw_flush_mapped(queue->device);
```

and `vkw_flush_mapped` writes the whole mapped range of every memory
still mapped to its buffers, one `writeBuffer` each. The stand-in has no
way to see a write through a pointer, so it sends everything, every
time.

Who pays:

- **`PixelBufferShaderNode`.** Its staging buffer is mapped for the
  node's life and holds a slice per frame in flight. Every submit sends
  all of it: for a 256 by 240 source, half a megabyte, twice a frame
  (two submissions, phase 1), whether a pixel changed or not.
- **`ExternalTextureNode`'s CPU path**, the same way (searched, not
  read).
- **Anything a host keeps mapped.** NucleantUI's shader uniforms are not
  in this list today, because `BufferAndMemory.update` maps, copies and
  unmaps on every write, and the unmap sends just that buffer. That is
  the cheap way round here, and it is why 5.3 can't be done without this.

**What to do.** The options, cheapest first:

1. **Send on flush, not on submit, for memory that flushes.**
   `vkFlushMappedMemoryRanges` is the Vulkan call that says "I wrote
   this range". Implement it in the stand-in as the send, and mark a
   memory that has been flushed that way as one that says what it wrote:
   `vkw_flush_mapped` skips it from then on. Memory never flushed keeps
   today's behaviour, so nothing that relies on coherent memory breaks.
   Then the engine's own writers flush what they wrote:
   `PixelBufferShaderNode.stage(into:)` its one slice, the external
   texture's CPU path its frame. On a native driver the call is a no-op
   for coherent memory.
2. **Compare before sending.** Keep a second copy of each mapped range
   and send only when it differs. No one has to say anything, and it
   costs a compare of every mapped byte per submit and the memory
   twice. Worse than 1 for a large staging buffer, which is the case
   that matters.

I recommend 1. It is the decision listed in the README because it gives
the stand-in a rule a real driver doesn't have: memory that was flushed
once must always be flushed.

**Check.** `engineCompositesAPixelBufferNodeOntoTheCanvas` and
`unalignedUploadThenScalingBlitThenReadback` unchanged. Add: memory
mapped, flushed once, written again without a flush, is not sent
(the rule, stated as a test). In Chrome's recording (0.1), `writeBuffer`
time under a submit.

## 3.4 Every pipeline translates its shader again

**Today.** A pipeline made in the browser has its SPIR-V translated to
WGSL at that moment (`translate` in the bridge): the words are copied
into the translator's memory, translated, the result parsed, and a
`GPUShaderModule` made from it. Nothing is kept. Two pipelines made from
the same words translate twice and make two modules.

NucleantUI makes a pipeline per shader slot (README, "Found at the
edge"). A NucleantMan stage loads with a few hundred slots running a few
dozen distinct shaders. Each is translated once per slot.

**What to do.** In the bridge, keep what `translate` returns, by the
words, the stage, the entry point and the draw group: a map from a hash
of the SPIR-V bytes to the result, with the bytes compared on a hit.
A second pipeline from the same words then costs a hash and a lookup.

The pipeline itself (`createComputePipeline`) is still made per slot.
With one module shared, the browser has the chance to reuse what it
compiled for the first pipeline made from it. Whether it does is the
browser's business and not checked here: 0.4 shows it as the time under
`createComputePipeline` before and after.

**Check.** 0.4: time under `translate` going into a stage. Nothing
renders differently, so the stand-in tests are the regression check as
they are.

## 3.5 Objects made for every bind

**Today.** For each `BIND_SET` in the stream the bridge builds an array
of objects, one per descriptor, and for each draw `bindGroupFor` builds
a string key (`` `${groupLayout.key}|${set.setId}` ``) to look the bind
group up. A few hundred small allocations a frame, all garbage a frame
later.

**What to do.** Look the bind group up by set id and version first, in a
map of maps keyed by numbers, and step over the descriptor words when it
is there. Decode the descriptors only when a bind group has to be made.

**Cost today.** Small beside 3.1 to 3.3: allocations, not WebGPU calls.
It shows as garbage-collection pauses if at all. Do it last, and only if
0.2's recording shows the collector.

## 3.6 Order

3.1 with 2.1. Then 3.2: contained, one function, the largest count of
calls saved. Then 3.3, which needs the decision. 3.4 stands alone and is
load time. 3.5 only if measured.
