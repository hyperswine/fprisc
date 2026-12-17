# Resumable Adam and GPU minibatches in Sol

**Proposal · 18 December 2026**

Start by making two calls of 12 updates produce the same model and optimizer
state as one call of 24, with no readback between calls. Then let each update
use a different slice of a GPU dataset. Add streaming from storage only after
both behaviors have tests.

## What stays on the GPU

The [current full-batch trainer](2026-12-18-SOL-GPU-ADAM.md) already computes
the forward pass, MSE derivative, backpropagation, bias reductions and Adam
updates on the GPU. In `train_device` in
[solml.c](../compiler/cbits/solml.c), each call allocates four buffers,
sets `firstStep` when the local loop index is zero, maps the fitted parameters
and deletes all four buffers. Passing the returned weights into another call
therefore starts Adam over.

Keep the FP32 two-layer model, ReLU or tanh, linear output and full MSE
normalization for the first release. Keep parameters, both moments, beta
powers, gradients, hidden activations and the active dataset on the device
between updates. The CPU submits commands and tracks ownership and completion.
There are three distinct limits to residency.

- A dataset that fits in VRAM needs one initial upload. Epochs reuse it.
- A dataset larger than VRAM needs transfers of incoming examples. Keep the
  model and optimizer resident and bound the amount of data in flight.
- A live session survives pauses while its GPU context survives. Recovery
  after process exit or device loss requires an explicit durable checkpoint.
  A checkpoint is a deliberate transfer outside the training loop.

## 1. Retain Adam state across calls

Add an opaque, linear training session to [Sol ML](../sol/lib/ml.sol).
Follow the ownership pattern in [tensor.sol](../sol/lib/tensor.sol).
The names below illustrate the proposed API. They are not available today.

```sol
s0 = M.adamOpen config w b v c;
s1 = M.adamDataset s0 x y;
s2 = M.adamAdvance s1 12;
s3 = M.adamAdvance s2 12;
(w2,b2,v2,c2) = M.adamFinish s3;
```

Each mutating operation consumes one handle and returns its successor.
Pausing means retaining the handle. Finish reads only the parameters and
closes the session. Provide a discard operation that frees it without reading
anything. Keep `M.trainAdam` as the convenient one-shot API with fresh moments.

**First implementation change.** Split allocation, advancement, export and
destruction in `solml.c`. Allocate model and scratch storage once. Initialize
moments to zero and beta powers to one once at open. Alternatively retain the
existing first-step shader branch and guard it with the lifetime update count.
Multiply the powers exactly once per optimizer update. Preserve the two FP32
powers verbatim across pauses. Recomputing them from a host exponent can
change rounding. Keep a 64-bit update count for scheduling and diagnostics.

In [Packed.hs](../sol-vm/Sol/Packed.hs), validate shapes, byte lengths and
limits before allocation. Use VM-owned handles with generation checks.
Never expose GL names or store borrowed Haskell pointers. Bind each session
to one backend and context. Choose the backend at open using the actual
minibatch shape. A forced GPU session must fail clearly if unavailable.
Device loss invalidates the session. Never silently restart with zero moments.

Serialize GL submission through the existing context lock. Release the lock
between calls. Reject stale handles, concurrent mutation and use after close.
On cancellation or VM shutdown, retire outstanding work and free all buffers
and fences. Treat submitted updates as non-replayable effects under Sol's
[guarded retry policy](archive/2026-10-29-SOL-PROCESS-PHASE3.md). A failure
after submission must not apply a batch twice. If completion is uncertain,
invalidate the session and recover from the last confirmed checkpoint.

**Acceptance test.** Compare 24, 12+12 and 24×1 updates from the same initial
state on the same GPU. Require identical parameters, moments, powers and
step count at the final diagnostic export. Include a negative control that
resets moments halfway. Trace zero model uploads or readbacks at the split.

## 2. Iterate a resident dataset

Keep the existing four shader storage buffer bindings. Separate dataset row
count N, allocated batch capacity B and actual active rows r.

| Binding | Resident contents | Lifetime |
|---|---|---|
| 0 | Input rows and optional row index table | Dataset |
| 1 | Target rows | Dataset |
| 2 | W, b, V, c, first and second moments, beta powers | Session |
| 3 | Hidden activations and both derivative arrays | Reused per batch |

Start with sequential batches and an offset uniform. A batch with r active
rows runs the same four dispatches as the current trainer. Use the dataset
offset for **every** input and target read, including X in the first-layer
weight gradient. Scratch indexing remains local to the batch. Normalize by
`2 / (r × outputWidth)`. Default to processing the last partial batch.
An explicit drop-last option skips it without advancing Adam. Reject zero
batch size and avoid an infinite empty epoch when drop-last would skip all rows.

Add deterministic shuffling next. Store row indices in a section of binding
0 with an explicit word offset and typed bit conversion, or use a GPU gather
pass into contiguous batch buffers. Apply the same permutation to X and Y.
Version the permutation algorithm and retain seed, epoch and next-row cursor.
Require a bijection, reproducibility and exactly one visit per retained example.
Start each new epoch only after the previous order is no longer in use.

One minibatch means one optimizer update. For future gradient accumulation,
sum gradients weighted by actual row counts and advance Adam once per
logical batch. Keep accumulation separate from the first implementation.

**Acceptance test.** For N = 257 and B = 64, compare the sequence
64, 64, 64, 64, 1 with a CPU reference using the same order. Check five
updates, or four with drop-last. Pause before the final row and across the
epoch boundary. Also test B = 1, B = N and B > N. Full-batch training must
still agree with the current implementation.

## 3. Stream datasets that exceed device capacity

For input width k, hidden width h and output width n, let
`P = (k + 1)h + (h + 1)n`. Budget these FP32 payloads before allocating.

| Allocation | Bytes |
|---|---:|
| Parameters, moments and powers | 4 × (3P + 2) |
| Batch scratch | 4 × B × (2h + n) |
| Resident dataset | 4 × N × (k + n) |
| Optional 32-bit permutation | 4 × N |
| Two streaming slots replacing the resident dataset | 8 × B × (k + n) |

Check each buffer against the device's storage-block limit, dispatch group
limits and shader index range using checked arithmetic. Reserve headroom
for staging and driver allocations. A per-buffer limit can rule out a
resident dataset even when total memory looks sufficient.

Use two reusable input/target pairs. Upload the next batch into the free
pair while the active pair feeds the four training stages. Bind one pair at
a time. Fence each pair after its last consumer, including the weight-gradient
stage. Never overwrite it before completion. Apply backpressure when both
slots are occupied. Bound the host queue too. Measure actual overlap on
WSL rather than assuming asynchronous transfer. Do not use a per-step
`glFinish`, map model storage or read loss on every update.

Track rows consumed separately from rows prefetched. Save only the committed
cursor. On restore, discard prefetched work and refill from that cursor.
For a non-seekable stream, require a replayable source offset or state clearly
that restart is unavailable. Cancellation must release a blocked producer.

## 4. Checkpoint and resume after restart

At a confirmed optimizer boundary, fence the queue and export a versioned
snapshot. Write to a temporary file, verify the payload and publish atomically.
Keep the previous valid checkpoint until publication succeeds.

- Include parameters, both moment arrays, beta powers, update count, tensor
  shapes, dtype, activation, optimizer hyperparameters and schedule state.
- Include dataset identity, ordering algorithm and version, seed, epoch,
  committed cursor, batch size and tail policy. Preserve the permutation
  itself if it cannot be regenerated exactly.
- Validate format, byte order, lengths, checksum and dataset identity before
  upload. Recreate scratch buffers and fences. Never serialize GL handles.

Test restart in a fresh process and compare with uninterrupted execution.
Reject truncated snapshots, incompatible shapes and changed datasets.
A weights-only export is suitable for inference or starting a new optimizer.

## 5. Benchmark and release checks

Extend [the training benchmark](../bench/sol-train-adam.sol) and
[Adam fixture](../tests/sol-checks/fixtures/ml-adam.sol). Use the same three
network shapes as the RX 7600 baseline. Start with matched CPU and forced
GLES, then verify automatic mode separately.

| Experiment | Evidence to record |
|---|---|
| Full batch, 24 vs 12+12 vs 24×1 | State equality, dispatches, transfers and call overhead |
| Resident batches of 16, 64, 128 and 256 | Examples/s, updates/s, loss at equal examples and active memory |
| Resident vs two-slot stream with identical batches | Output agreement, upload bytes, fence wait time and peak memory |
| Pause, cancel, context loss and restart | No duplicated updates, no leaked handles, checkpoint time and size |

Separate cold initialization, steady-state training and explicit exports.
Time completed GPU work using a fence at the measurement boundary. Count
bytes as well as calls. Record median and range across fresh processes,
especially for the 512 → 1024 → 256 case where the previous results varied.
Compare CPU and GPU using the same batch schedule and report numerical
differences. Different batch sizes change the number of Adam updates per
epoch, so report both time per epoch and time to a fixed held-out loss.

Ship the live-session split test first. Add sequential resident batches,
deterministic order, bounded streaming and durable recovery in that order.
Keep the existing one-shot API covered at every stage.
