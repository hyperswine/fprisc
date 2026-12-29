# Typed actors review: performance, correctness and syscall comparison

Kind: review, no code changed. Written against fprisc `main` at `589a4c0a`
(26 December 2026), which was still `origin/main` when this page was written.
It writes up the review of the typed actors asked for on 26 December 2026, with
their general performance and a comparison with syscall and pipe times on the
same computer.

## 1. Scope and method

The question was how the typed actors (`std/typedactor`, `T.*`) are holding up,
in efficiency and in correctness, and how their cost compares with a syscall.

What was done:

- **Built** `fpr` (reported as `fpr 0.25.0-dev`) from `589a4c0a` on x86-64 Linux.
- **Timed** the typed actor operations with a small benchmark,
  `bench_pinned.fpr`, five runs for each of two placements, and took the median
  of the five. The benchmark was run again later the same night, beside the
  syscall measurements.
- **Measured** memory kept with `Sys.memInfo`, as the change in used KiB from a
  baseline run.
- **Ran** `tests/sol-checks/typed-handles.sol`, the actor conformance cases and
  `assurance-actors`, and small probe programs that try to get past the message
  types without `unsafe`.
- **Timed** `getpid`, `clock_gettime`, pipe round trips and a Unix socket round
  trip with two small C programs.

All times are wall-clock times on this computer: x86-64 Linux, 4 Intel Xeon
cores, one thread per core. They are not comparable with the M4 figures in
[Only typed actor handles: phase T4](2026-12-13-TYPED-ACTORS-T4.md).

The benchmark starts each server with `T.startOn hart`, and the hart is the
benchmark's argument, 0 or 1. `main` is actor 0 on hart 0 (`runtime/actors.c`),
and `spawnOn` pins the actor to the hart it names (`runtime/actors_api.inc`,
`a_spawn_at`). This page names the placements by that argument only.

Not checked:

- The nightly assurance suite (`--nightly`).
- The SRS actor-call models: `fpr srs check` needs the external `srs-spot`.
- An older compiler from before T4, for comparison.
- `std/supervisor`, `std/mvu`, `std/live` and the QOS actor plane.
- Anything on bare metal or a board.

## 2. Summary

- **Efficiency.** On the steadier placement of the first recheck, a typed send
  (`T.tellSure`) took about 500 ns, and a typed call and reply (`T.call`) about
  830 ns, against about 1,030 ns for `A.call` in `std/actor`. `T.check` took
  about 67 ns. `T.callVia` was the slowest and the noisiest.
- **Memory.** `T.callUntil`, `T.callVia` and `T.check` kept little. `T.callWithin`,
  ended `T.aside` helpers and registered actors kept roughly 0.9 to 1.3 KiB each.
- **Correctness.** `typed-handles` passed, and the 46 native actor conformance
  cases passed. The `Handle.to*` casts, `T.untyped`, `T.later`/`T.now` and a
  second `T.withMailbox` let a program with no `unsafe` send or answer a message
  of the wrong type; each probe then failed at run time on the type mismatch.
  `assurance-actors` passed in the review, but two of five later reruns of the
  same check on the same commit failed with one fault each (§4.3).
- **Against syscalls.** A plain `T.call` costs about 11 to 12 `getpid` syscalls,
  and about a third of a pipe round trip between two threads on one CPU.

## 3. Efficiency

### 3.1 Time per operation, first recheck

Five runs per placement, median ns per operation, from the saved log of the
recheck. "Range" is the lowest and highest of the five runs.

| Operation | `startOn 1`, median | range | `startOn 0`, median | range |
|---|---:|---:|---:|---:|
| `T.check` | 67.5 | 66.0–69.0 | 67.5 | 67.3–104.8 |
| `T.tellSure`, `Int` message | 495.2 | 494.2–499.2 | 540.6 | 519.0–678.3 |
| `T.tellSure`, two-field constructor | 507.5 | 503.4–569.1 | 519.5 | 496.1–729.5 |
| `T.call` + `T.reply` | 830.1 | 820.5–873.1 | 1,012.1 | 830.5–1,072.3 |
| `T.call` + direct `Handle.answer` | 825.4 | 805.3–838.2 | 949.2 | 827.4–1,062.6 |
| `A.call` + `A.reply` | 1,032.1 | 1,022.1–1,296.3 | 1,132.0 | 1,082.7–1,551.4 |
| `T.callUntil` | 1,142.5 | 1,110.1–1,536.4 | 1,170.6 | 1,122.0–1,292.8 |
| `T.aside`, spawn and join | 1,412.8 | 1,353.0–1,498.2 | 1,476.6 | 1,447.6–1,854.0 |
| `T.passOn` | 2,440.4 | 2,323.6–2,524.8 | 2,422.6 | 2,358.7–2,916.5 |
| `T.callWithin` | 2,674.0 | 2,656.0–3,166.8 | 2,781.8 | 2,664.0–2,832.0 |
| `T.answerAside` | 3,593.0 | 3,480.8–3,878.4 | 3,710.8 | 3,553.4–5,024.0 |
| `T.callVia` | 5,533.2 | 3,807.5–10,915.0 | 6,467.6 | 3,191.2–13,560.4 |

- The `startOn 1` placement was the steadier one in this recheck: its
  `T.tellSure` runs were all within 494 to 500 ns. The `startOn 0` placement was
  slower and noisier.
- On `startOn 1`, `T.call` took about 830 ns and `A.call` about 1,030 ns. On
  `startOn 0`, about 1,010 ns and about 1,130 ns. So the typed call was not
  slower than the `std/actor` call.
- Answering with `T.reply` and answering straight through `Handle.answer` cost
  about the same.
- `T.callVia` varied widely between runs. On `startOn 1` the five runs of 20,000
  calls took from 76,150 µs to 218,299 µs.

### 3.2 Memory kept

`Sys.memInfo` used KiB after the loop, less the baseline of 1,088 KiB. "Per
item" divides the difference by the number of calls, actors or checks.

| Loop | Used KiB over baseline | Per item |
|---|---:|---:|
| `T.callUntil`, 10,000 calls | +576 KiB | about 59 B per call |
| `T.callVia`, 10,000 calls | +1,152 KiB | about 118 B per call |
| `T.callWithin`, 10,000 calls | +8,832 KiB | about 904 B per call |
| `T.aside`, 10,000 helpers, ended | +8,576 KiB | about 878 B per actor |
| `T.register`, 10,000 actors started and registered | +12,416 KiB | about 1,271 B per actor |
| `T.check`, 100,000 checks | +256 KiB | about 2.6 B per check |

- The comment above `T.callWithin` (`std/typedactor.fpr:239-246`) says the
  helper costs "about 1 KiB each, so a loop that runs for long uses `callUntil`
  or a Session". [Faults found by the generated suites](2026-12-25-FAULTS-FOUND.md)
  notes that "`T.callWithin` starts an actor for each call."
- The memory figures are from the review's recheck. The benchmark's output was
  not kept as a log. When the same benchmark was built and run again for this
  page, `T.callUntil` (+576 KiB) and `T.check` (+256 KiB) came out the same, and
  `T.callVia`, `T.callWithin`, the ended `T.aside` helpers and `T.register`
  differed from run to run.

## 4. Correctness

### 4.1 The checks that exist

- `tests/sol-checks/typed-handles.sol`: **PASS**. 92 std modules compile; the
  refusals are capture, local-capture, send-closure, wrong-message, int-handle,
  not-my-mailbox, old-style, self-sent, type-parameters and linear-twice.
- Actor conformance, the 46 cases named `actor-*`, `reply-*` and
  `typed-actor-*` in `tests/conformance`: **46/46 PASS** natively. In Sol, 45
  passed and `actor-send-frozen-release` is a recorded known failure, "Unsupported
  on Sol: uses native ARC diagnostic Debug.arcLive; Sol has no ARC"
  (`tests/sol-checks-known-failures.tsv`).
- `assurance-actors` (push tier): **PASS** in the review, in 105 s. By player:
  one 108,400 runs, plain 6,420, shaken 6,420, rv32 3,600, sol 1,600; 126,440
  runs in all, 24,825 outcomes judged, 7 undecided, 0 faults. See §4.3 for later
  reruns.

### 4.2 Programs with no `unsafe` that get past the message types

Each probe was compiled with `fpr check` and, except `p6`, run natively with
`fpr run`. None has an `unsafe` header or signature. They were rerun for this
page, with the same results.

| Probe | What it does | `fpr check` | Run |
|---|---|---|---|
| `p1_untyped` | `T.tell (T.untyped (T.any a)) 1234567` to an actor that calls `String.len` on its message | ok | `[ERR] actor failed: String.len: not a string`, then `done` |
| `p2b_later_confuse` | the server takes a `Reply Int` apart with `T.later`, rebuilds it with `T.now` and replies `"boom"` | ok | `*** FPRISC PANIC [actor 0]: Int: expected Int or BigInt ***` |
| `p3_direct_handle` | `Handle.toActor (T.toInt a)`, then tells an `Int` to an `Actor String` | ok | `[ERR] actor failed: String.len: not a string`, then `done` |
| `p3r_direct_reply` | `Handle.toReply` used to answer a `String` to a `Reply Int` | ok | `*** FPRISC PANIC [actor 0]: Int: expected Int or BigInt ***` |
| `p4_withmailbox` | nested `T.withMailbox`; an `Int` is told through one address and taken as a `String` | ok | `*** FPRISC PANIC [actor 0]: String.len: not a string ***` |
| `p6_direct_await` | `Handle.await me srv 1 None` | ok | not run |
| `p5_control` | `T.unsafeFromInt` | refused: "sendWrong is unsafe (calls an unsafe-marked function) but has no explicit `sendWrong : unsafe ...` signature" | not run |

What the sources say:

- [T4](2026-12-13-TYPED-ACTORS-T4.md) says answers are messages of their own
  kind, and that "`Handle.await` is somebody's word (that the answer is an `r`),
  like `Handle.toActor`: a program that uses it says `unsafe`." It also says
  "`T.unsafeFromInt`, `T.untyped` and the `Handle.*` casts are somebody's word."
  The probes show that `Handle.await`, `Handle.toActor`, `Handle.toReply` and
  `T.untyped` can be called without `unsafe`.
- `compiler/Safety.hs:257-258`: `assertedInverses = ["Proc.runUndoable",
  "Handle.toActor", "Handle.await"]`. `Handle.toReply` and `Handle.toSelf` are
  not in that list.
- `T.untyped : AnyActor -> Actor p` (`std/typedactor.fpr:83-84`) is not marked
  `unsafe`. `T.unsafeFromInt : unsafe Int -> Actor q` (lines 94-95) is.
- `Later r = Type (Later Int Int Int).` (`std/typedactor.fpr:420`). `T.later`
  takes the reply apart into three `Int`s and `T.now` builds a `Reply r` back
  with `Handle.toReply` (lines 421-427), so the reply type can change in between.
- The comment above `T.withMailbox` says "Once per actor: a second call could
  give the same mailbox another type." (`std/typedactor.fpr:65`). Nothing
  refuses the second call.

[Untyped APIs review](2026-12-24-UNTYPED-APIS-REVIEW.md) already covered
`Handle.toActor` and `T.untyped`, and left open whether they should require
`unsafe`. `T.later`/`T.now` and the second `T.withMailbox` are the holes found
in this pass.

### 4.3 `assurance-actors` on later reruns

While this page was written, `sol tests/run.sol --only assurance-actors` was run
five more times on the same commit. Each run played 126,440 runs.

| Rerun | Result | Outcomes judged | Faults |
|---|---|---:|---:|
| 1 | FAIL, corpus `stopped-after-its-end` on shaken | 24,771 | 1 |
| 2 | FAIL, `Crowd 27` on plain | 24,793 | 1 |
| 3 | PASS | 24,835 | 0 |
| 4 | PASS | 24,803 | 0 |
| 5 | PASS | 24,799 | 0 |

So the check does not always pass on `589a4c0a`. The two failures were in
different scenarios. The kept regression files were no longer in /tmp with their
temporary directories, and the cause was not looked into. The review's own run
passed with 0 faults.

### 4.4 `T.callEachWithin` and a full mailbox

`p7b_calleach_admit`: an actor with an `A.Static 2` mailbox that is full, and a
10 ms deadline.

- `T.callWithin`: `Err deadline exceeded before admission`.
- `T.callEachWithin`: `Err deadline exceeded (outcome unknown)`.

`callSome`, which `T.callEachWithin` uses, discards the result of
`A.sendSureUntil` (`std/typedactor.fpr:285`), so the refusal before admission is
not passed back, and the error says the outcome is unknown.

## 5. Comparison with syscalls

### 5.1 The actor benchmark, run again

Later the same night the benchmark was run again, five runs per placement,
without pinning. A run pinned with `taskset -c 1` was set aside, because it
pinned every runtime thread to one CPU and distorted the timings.

Median ns per operation:

| Operation | `startOn 0` | `startOn 1` |
|---|---:|---:|
| `T.check` | 66.6 | 70.9 |
| `T.tellSure`, `Int` message | 497.5 | 1,030.9 |
| `T.tellSure`, two-field constructor | 506.5 | 957.0 |
| `T.call` + `T.reply` | 851.2 | 2,042.7 |
| `T.call` + direct `Handle.answer` | 844.9 | 2,062.2 |
| `A.call` + `A.reply` | 1,052.9 | 2,349.8 |
| `T.callUntil` | 1,132.6 | 2,124.6 |
| `T.aside`, spawn and join | 1,403.4 | 1,434.2 |
| `T.passOn` | 2,336.4 | 5,490.0 |
| `T.callWithin` | 2,634.0 | 7,010.8 |
| `T.answerAside` | 3,497.2 | 9,781.2 |
| `T.callVia` | 4,552.2 | 5,384.2 |

This time `startOn 0` was the faster placement, and `startOn 1` was slower than
the `startOn 0` numbers of the first recheck (§3.1): for example `T.call`
2,042.7 ns against 1,012.1 ns, and `T.answerAside` 9,781.2 ns against
3,710.8 ns. Which placement is faster is therefore not fixed from one sitting
to the next.

### 5.2 Syscall and pipe baselines

| Baseline | Median |
|---|---:|
| `getpid` through `syscall(SYS_getpid)` | about 74 ns |
| `getpid` through libc | about 76 ns |
| `clock_gettime` | about 29 ns |
| pipe round trip, two threads on one CPU | 2,357.4 ns |
| pipe round trip, two processes | 8,786.2 ns |
| Unix socketpair round trip, threads on different CPUs | 13,152.0 ns |

- The clean `getpid` runs gave 74.1 and 73.1 ns; earlier runs gave 89.0 and
  74.7 ns.
- `clock_gettime` is usually served from the vDSO on Linux, so it does not
  enter the kernel. It is listed for scale, not as a kernel entry.
- A round trip is a request and its answer, so it is the closer comparison for
  a call than one `getpid`.

### 5.3 The comparison

Faster placement of the rerun (`startOn 0`):

| Operation | Median | Compared with one `getpid` (74 ns) |
|---|---:|---:|
| `T.check` | 67 ns | 0.9× |
| `T.tellSure`, `Int` | 498 ns | 6.7× |
| `T.tellSure`, constructor | 507 ns | 6.8× |
| `T.call` + `T.reply` | 851 ns | 11.5× |
| `T.call` + `Handle.answer` | 845 ns | 11.4× |
| `A.call` + `A.reply` | 1,053 ns | 14× |
| `T.callUntil` | 1,133 ns | 15× |
| `T.aside`, spawn and join | 1,403 ns | 19× |
| `T.passOn` | 2,336 ns | 32× |
| `T.callWithin` | 2,634 ns | 36× |
| `T.answerAside` | 3,497 ns | 47× |
| `T.callVia` | 4,552 ns | 62× |

- `T.check` costs about one syscall. A typed send costs about 7, and a typed
  call about 11 to 12.
- That typed call, 851 ns, is about a third of the 2,357 ns pipe round trip
  between two threads on one CPU. `T.passOn`, 2,336 ns, is about one such round
  trip. `T.callWithin`, `T.answerAside` and `T.callVia` are slower than one.

Slower placement of the rerun (`startOn 1`):

- `T.tellSure`: about 1,031 ns, about 14× a `getpid`.
- `T.call`: about 2,043 ns, about 28× a `getpid`, still a bit under the
  same-CPU pipe round trip.
- `A.call`: about 2,350 ns, about the same as that pipe round trip.
- `T.answerAside`: about 9.8 µs, a bit over the 8,786 ns pipe round trip
  between two processes.

## 6. Questions left open

These are for discussion, not decisions. Nothing has been changed.

1. Should `T.untyped`, `Handle.toActor`, `Handle.toReply`, `Handle.toSelf` and
   `Handle.await` need `unsafe`, as T4 says a program that uses them says
   `unsafe`? This continues questions 1 and 2 of the
   [untyped APIs review](2026-12-24-UNTYPED-APIS-REVIEW.md).
2. Should `T.now` keep the reply type that `T.later` was given, or should
   `Later` carry it in a way that cannot be changed?
3. Should a second `T.withMailbox` on the same actor be refused?
4. Should `T.callEachWithin` report "before admission" as `T.callWithin` does?
5. Why does `assurance-actors` sometimes find one fault on `589a4c0a`?

## Follow-up on 29 December 2026

The observations above describe the reviewed revision. These local changes
were tested on top of `40c55731`, including the refinement work from `1de7aa35`.

| Finding | Change and regression |
| --- | --- |
| Unchecked conversions | Native and Sol require an unsafe signature for `T.untyped`, `Handle.toActor`, `Handle.toSelf`, `Handle.toReply` and `Handle.await`. The protocol implementation is identified by canonical source path. The prelude's typed `ask` remains callable. See `tests/sol-checks/actor-safety.sol`. |
| Deferred replies | `Later r` stores a function returning `Reply r`. Pattern matching and rebuilding cannot discard the type. Use `later` and `now` for storage, `caller` to inspect the sender and `takeFromAny` to select by sender. Code using the three-integer constructor must migrate. The once-only obligation still belongs to the application after deferral. |
| Mailbox ownership | An actor can claim its mailbox once, including across sequential callbacks. Spawn and Sys.spawnApp bodies already have Self. A loaded image entering main can claim its own. See `actor-mailbox-claim` and the nested and sequential cases in `actor-safety`. This guards withMailbox. Lower-level protocol helpers such as `std/actor.answers` remain outside that guard. |
| Admission | A refused relay is stopped and its error retained in input order. The model tracks whether each request was sent. `tests/std/typedactoradmission.fpr` checks a full native mailbox alongside an admitted request with no reply. Sol has unbounded queues. |
| Intermittent failures | The Sol startup wait now runs under cleanup and completion can be observed by multiple stoppers. The captured scenario is `stop-during-start.txt`. Native competing stoppers wait for the winning reason before publishing death. The harness now includes replay text in failure logs even when its temporary directory disappears. |

### Evidence and limits

- The two historical native failures had no saved traces. A focused harness
  ran `stopped-after-its-end` on shaken and `Crowd 27` on plain 2,500 times
  apiece without a fault before the native publication change. The old
  failures cannot be attributed to that race from this evidence.
- On the merged base three consecutive push campaigns passed. A fourth
  after the native publication change passed with 127,380 runs, 25,069
  distinct outcomes and 20 undecided. The fifth, after rebuilding with
  the typed ask correction, had 127,380 runs, 25,076 distinct outcomes,
  zero faults and 20 undecided across one, plain, shaken, RV32 QEMU and Sol.
  Undecided outcomes are inconclusive.
- The full 268-case conformance run passed natively. Sol had only the
  registered exclusions for ARC diagnostics, fixed-width preconditions and
  scalar printing. The added mailbox case and the typed call, deferred
  reply and ask cases passed separately on both engines after the final
  compiler rebuild. Both service examples checked.
- Preconditions, Sol preconditions, the 23 builtin precondition programs,
  commit-pin and the 96-module std safety audit passed. Added checks cover
  UTF-8 byte length, distinct evaluations of the same producer, empty
  constructor arguments and retention of the producer's postcondition
  when a nested consumer can discharge its check.
- QOS was a working tree based on `a5fe9d4d`. The unchanged portable
  turn-admission example printed `10 -1 33 255`. The broader checkout still
  needs migration. A disposable source copy used current dependencies,
  `Type 1` syntax, typed caller inspection, explicit unsafe endpoint
  forwarding, AnyActor liveness and checked sends. Its host properties
  passed all 12 checks with seed 1984 and 1,000 cases requested. A driver
  ran the SDK actor module's session trials for inputs 1 through 32 and
  sender ordering for 125. The full SDK system entry point still encountered
  a storageprotocol import cycle in that copy. No QOS source changes were
  installed, and no kernel image or FPGA boot was tested.
