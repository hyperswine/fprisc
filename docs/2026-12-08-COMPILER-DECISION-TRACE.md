# Follow one function through the compiler

Date: 8 December 2026. Kind: proposal with a first native implementation. Baseline: `dccf11f`.

## Available since 15 December 2026

```sh
./fpr compile --system=posix --target=a64mac --trace-fn total tests/conformance/precond-require.fpr /tmp/guards.s
./fpr compile --system=posix --target=a64mac --trace-fn=sumcount tests/bench/unbox/pair_ret.fpr /tmp/products.s
```

Select a definition by name, import alias plus name, or its hash-qualified
identity. Ambiguous names list the alternatives. Use this flag separately
from `--remarks`. Output goes to stderr. It includes incoming calls, even
if inlining later removes a call. Locations are definition anchors. The
compiler retains precondition facts and existing specialization decisions.
A discharged obligation proves the source predicate at that site. A backend
may still emit checks in a general arithmetic slow path.

Product events describe the linked checked Core before final lowering.
The same producer can have a register-return worker and an ordinary body
that constructs a value. Neither observation measures heap traffic.
No event means no recorded evidence. See
[decision-trace.sol](../tests/sol-checks/decision-trace.sol) for checks
against assembly, stable ordering and both specialization outcomes.

## The question

When an FP-RISC function allocates unexpectedly or keeps a guard in a hot loop, you should be able to ask what the compiler did and why without reading assembly. Native `--remarks` already explains some optimizer decisions. The [decline census](2026-12-01-DECLINE-CENSUS.md) records where that coverage stops. Extend those remarks with a source-function filter and links between decisions; do not add another lowering path or a separate debugger.

## What it could look like

Proposed invocation: `fpr compile --trace-fn Report.totals src/report.fpr out.s`. The spelling and output below are illustrative. `--trace-fn` would select a source definition, not an emitted symbol, and show its decisions even outside hot code. An ambiguous bare name should list qualified matches; a definition that was inlined or dropped should not be reported as missing.

```text
Report.totals  src/report.fpr:42
  check   :45  guard kept: divisor not proved nonzero
  link    :47  specialized fold: callback addRow is known here
  layout  :50  made a two-register return variant of totals
  emit         report:66 calls that variant; no return-record allocation at this call
```

Include the reason and the source site when known. A retained check means the compiler did not discharge this obligation; it does not mean the input is bad. A selected optimization is not proof of faster execution. An allocation claim is local to the named site unless the compiler has evidence for more.

## Where the records come from

| Producer | First useful record |
|---|---|
| [`Compile` / `Precond`](../compiler/Compile.hs) | Which obligation was proved or checked at runtime, and which fact or missing fact explains it. Refusals remain normal diagnostics. |
| [Checked link stages](../compiler/Compiler/Compile/Link.hs) | A specialization was selected or declined at a particular call, with its reason. When a relevant pass clones or inlines a definition, include that relationship. |
| [Native emission](../compiler/Compiler/Compile/Emit.hs) / [`Codegen`](../compiler/Codegen.hs) | Whether an allocation at a tracked site survived lowering, and which variant the caller uses. If only a plan is known, label it as planned, not emitted. |

Record decisions where they are made, not by interpreting stderr, generated names or assembly. Carry a source definition ID (qualified name and declaration anchor) and source site; associate derived IDs with their origin and call site. Scope those IDs to a compilation. An inline can have both a callee origin and a caller site, and the filter should follow those links. Do not invent a source line when a generated operation has none.

Start with a small set of outcomes and reason codes: applied/proved, kept/declined, not proved, and not applicable where useful. Distinguish a stage disabled by policy from one that ran and declined. No event is not evidence that the pass ran or that an allocation disappeared. Keep default output quiet; collect only the requested events and avoid changing pass scheduling or running a pass twice. Keep existing `--remarks` output compatible; version any later JSON extension rather than making tooling parse the human text.

## First slice and acceptance

1. Native only. Add the selector and a compact text report for guards, callback specialization and one allocation family (small product returns). Defer Sol-specific events, full IR diffs, runtime profiling and cross-build identity.
2. Use a fixture that emits a runtime guard. Add a supported nonzero fact or precondition, show where that same obligation is now discharged, and check the relevant emitted site. If the precondition moves a check to a caller, report that check separately rather than claiming it vanished from the program.
3. Use positive and negative specialization/allocation fixtures: known vs unknown callback, and a directly consumed product vs one whose value must still be materialized. Check reported reasons and relevant lowered IR. Include one cloned or inlined function and one ambiguous function name.
4. Confirm identical emitted assembly with tracing off and on, unchanged normal diagnostics, and stable report ordering for the same inputs and target. Measure default compile overhead on an existing corpus before making broader tracing permanent.

The user-facing test: find out why a guard stayed and why one allocation disappeared, with just the source and the trace.
