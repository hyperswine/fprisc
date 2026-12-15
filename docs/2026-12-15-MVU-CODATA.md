# MVU event turns and frame decisions

15 December 2026

[std/mvu](../std/mvu.fpr) keeps App, LiveApp, MApp, the service protocols
and runner call sites unchanged. The driver owns all continuations.

## Boundaries

1. A TurnReady node accepts one event. TurnStopped has no handler. The
   callback executes before delay. Forcing constructs the successor without
   repeating the callback. The consumer forces each returned suspension once
   and decreases the remaining list. Productivity applies to constructing
   turns. User callbacks remain synchronous and can block.
2. The startup resize and live updates use updateOne. The live adapter resolves
   a reload before invoking update. A refusal delivers the reason and keeps
   the previous environment, including any prior cache invalidation.
3. Running and Quitting control the live driver. Commands after MQuit in
   the same command list still run. Later events never reach update or
   reload. Legacy applyEvs still drains its supplied list and accumulates quit.
   The integer flags in compatibility adapters remain available to old callers.
4. FramePlan distinguishes KeepFrame, DrawCached and DrawRebuilt. Invalidation
   wins over retention. The first frame must draw. Retention still checks
   worker and service health. Only the model, environment and ordinary frame
   state cross Sys.loop. Empty and singleton batches skip continuation creation.
5. The [replay fixture](../tests/conformance/mvu-turns.fpr) compares with
   [output captured before the change](../tests/conformance/mvu-turns.expected).
   Native and Sol agreed on ten cases on both revisions. A late reload raises
   an error if reached. Native mvufailure, mvudeadlines and
   [mvuretained](../tests/base/mvuretained.fpr) passed. QOS Portable passed
   mvuretained, mvutick and mvugame.
6. Headless QOS benchmarks below measure the cost of the new representation.

The extracted eventTurn and consumeTurn definitions passed the ordinary
native and Sol safety checks outside the trusted library. Both rejected
moving the recursive call to a strict binding before delay. The follow-up standalone checker now shares the safety pass's original
clause graph for productivity and descent. It rejects both an unguarded
eventTurn and a consumeTurn that reuses its input list. Distinct local
names separate the one- and two-argument view callbacks.

The signed Int obligation moved from the whole wait to paceDelay, the
decision for one clock sample (five abstract operations). The inferred
waitTick interface remains Int -> Int -> Int -> Int. The report explicitly
charges opaque cost to Sys.loop, including waitTick and tickWait. A stalled
clock or arbitrary user callback has no time bound. These checks establish
guarded production and descent per finite batch, not an elapsed frame
deadline. Run `./fpr sol tests/sol-checks/stdcheck.sol` for the positive
and negative cases.

## QOS Portable results

Apple M4, QOS checkout 513d075, Portable ABI v25, FP-RISC 362a05a8 compared
with this change. [Raw run averages, allocation rates and soak summaries](../bench/2026-12-15-mvu-turns.json).
The headless service responds to polling and render requests. No display,
GPU rendering or physical Pi was involved. Tests used a zero pacing interval.
Times are median elapsed microseconds per drawn frame across alternating runs.
They include startup and shutdown. They do not measure tail latency.

| Keys per turn | Host harts | Runs per version | Before | After | Change |
|---|---:|---:|---:|---:|---:|
| 1 | 1 | 5 | 7.59 | 7.58 | −0.17% |
| 4 | 1 | 5 | 13.37 | 13.85 | +3.58% |
| 1 | 10 | 17 | 18.88 | 19.28 | +2.15% |
| 4 | 10 | 5 | 29.49 | 30.69 | +4.05% |

The default host timing varied widely. The single-hart control reduces
scheduler noise. Four-key batches cost an extra 0.48 µs per frame in that
control. Allocation counters measured 7,088.37 to 7,088.69 bytes per frame
for one key and 12,417.30 to 13,490.58 for four keys (+8.64%). The latter
adds about 22 temporary allocations per frame. This is a measurable cost
for busy input batches.

With one host hart, both 10-million-event runs drew 2,499,999 frames and
rebuilt statics 100,000 times. Both took about 33 seconds. Used arena space
was 5,632 KiB at every one of 100 samples with zero denied requests.
This measures arena use at sample points, without tracking process RSS,
transient peaks or hours of uptime.

## Reproduction

Use the same compiled fpr and QOS host for both versions. Prepare separate
copies of the FP-RISC source tree differing only in std/mvu.fpr, with
the [benchmark](../tests/bench/mvu/turns.fpr) available in both. From
the QOS checkout, set FPRISC_ROOT to the chosen copy and OUT to an empty
temporary directory. Use distinct build directories for each configuration.

```sh
export FPR_HOME="$PWD" FPR_PATH="$PWD/programs:$FPRISC_ROOT"
"$FPRISC_ROOT/fpr" sol tools/build-checkout-app.sol app \
  "$FPRISC_ROOT/tests/bench/mvu/turns.fpr" "$OUT/turns.qa" "$OUT/build" 8 \
  QA_ID=mvuturns QA_NAME=mvuturns QA_VERSION=1
FPR_HARTS=1 ./qos/qosp --yes "$OUT/turns.qa"
```

Repeat with FPR_HARTS=10. Divide ticks by ten and by the reported draw
count. In the temporary FP-RISC copies apply [burst.patch](../tests/bench/mvu/burst.patch)
for four keys and one million events. For the soak increase limit to
10000000. Subtract the second Sys.memInfo field from the first for used KiB.

For allocation-only builds apply [qos-cost.patch](../tests/bench/mvu/qos-cost.patch)
in separate disposable copies and set QOSCFLAGS_EXTRA=-DFPR_COST_PROBE.
The patch omits POSIX-only site and clock probes and reports cumulative
allocation requests and bytes through the two Sys.memStats fields. Subtract
the first sample from the last and divide by 90,000 or 225,000 intervening
frames respectively. Never use instrumented timings for the latency table.
