# Debugging outline: sampled logs, stuck detection and safe-mode hooks

Kind: **outline** with an opt-in Sol interpreter implementation. Written
30 November 2026 against fprisc main `9cde266`. Goal: make debugging much
more useful and intuitive, especially in a debug or safe runtime mode,
without changing release WCET.

Because Sol is pure, a function's arguments are its whole state. Watching
how they change (or fail to) is a natural debugging surface.

## Sol interpreter, 15 December 2026

```sh
SOL_DEBUG_FN=step SOL_DEBUG_SAMPLE=100 SOL_DEBUG_STUCK=500 ./fpr sol example.sol
SOL_DEBUG_FN=step SOL_DEBUG_SAMPLE=on-change ./fpr sol example.sol
```

Select one bytecode function. The default sample mode is `on-change`.
A positive integer samples every Nth entry. Direct returns include the call
number, arguments and result. A tail transfer emits only its entry, preserving
constant stack space. A changed result can trigger a log with unchanged
arguments. State is separate per VM thread and resets on transaction retry.

The first run of 1,000 equal argument fingerprints triggers a warning.
Override the threshold with `SOL_DEBUG_STUCK`. The warning fires once per
streak, even between samples. Repeated independent calls may be legitimate.
The fingerprint covers structural values, with opaque handles represented
by labels. Logs retain a 256-character preview. Arguments may contain
private data. Use test inputs when sharing stderr.

Debug execution disables VM tabling, JIT and GPU dispatch for the attempt.
Fingerprinting large structures costs time even between samples. Native
code, bytecode and fuel ticks are unchanged. Automatic target selection,
measure tracking and source annotations remain open.

## Baseline before this work

There is no `--debug` / `--safe` runtime mode, no `@trace`, and no stuck
detector. What is already in tree, and should be reused rather than
replaced:

- **`std/log`**. A logger is a value you pass, with `Debug` / `Info` /
  `Warn` / `Error` levels, `toStderr`, `toFile`, and JSON lines. Events
  below the logger's level cost a comparison. A failed write is dropped:
  logging never fails the program it is describing
  ([std/log.fpr](../std/log.fpr)).
- **Prelude log actor**. Each severity keeps a bounded ring of recent
  lines (`Sys.logKeep`, `Sys.logSnap`), with rate-limited console echo
  ([core/prelude.fpr](../core/prelude.fpr),
  [2026-10-11-LOG-MEMORY.md](archive/2026-10-11-LOG-MEMORY.md)).
- **Compile-time safety**, not a runtime mode. Recursion must be marked
  `unsafe` unless it is a vetted scheme
  ([compiler/Safety.hs](../compiler/Safety.hs),
  [2026-08-25-SAFETY.md](archive/2026-08-25-SAFETY.md)). `--no-safety` exists;
  "safe mode" below is a different idea and should not reuse that name
  casually.
- **WCET-adjacent flags**. `--no-inline` / `FPR_NO_INLINE` keep every
  call for debugging or WCET comparison. `--cost`, manifests, and
  heap/stack budgets already report resource facts
  ([compiler/Compiler/CommandLine.hs](../compiler/Compiler/CommandLine.hs)).
- **Related proposals**. Checked recursion budgets
  ([2026-11-26-RECURSION-BUDGETS.md](2026-11-26-RECURSION-BUDGETS.md));
  `require` preconditions
  ([2026-11-29-PRECONDITIONS-SWEEP.md](2026-11-29-PRECONDITIONS-SWEEP.md)).
- **FPRLive** is a live/remote surface, not a debugger
  ([std/live.fpr](../std/live.fpr)). `fpr watch --restart-on-change`
  reloads when a *file* changes, not when arguments do.

## Main points

### 1. Sampled logging in debug / safe mode

- `@trace every k` logs every *k*-th call of a wrapped function
  (especially recursive loops), with arguments and result.
- `@trace on-change` logs only when the arguments or the result differ
  from the previous call.
- Both compile out in release builds. In debug / safe mode they can
  also be attached without annotating every function (see §3).

### 2. Stuck detection

- For self-recursive functions and `Serial` or actor loops, hash the
  arguments on each call.
- If the hash is unchanged for *T* calls or cycles, flag a likely
  livelock and show the last argument snapshot.
- Optionally name a measure that should shrink, such as `len xs` or
  `n`. Warn when the arguments change but the measure does not. This
  sits naturally next to `require` preconditions and existing
  `measure` annotations.

### 3. Heuristic auto-instrumentation in safe mode

Safe mode (runtime, not the `unsafe` marker) picks targets itself, so
you do not have to annotate up front:

- recursive functions
- `Serial` and actor loops
- transaction retries
- anything that overruns an iteration or time budget

Default behaviour is sampled `on-change` logging plus stuck detection.
Explicit annotations override the heuristic.

### 4. Zero cost in release builds

All of the above compile out of release builds. Debug instrumentation
must not change Sol bytecode WCET, native instruction counts, or
`--cost` equations for release artefacts. WCET stays honest.

## Open questions

- **Syntax.** Annotation (`@trace every k`), a CLI flag
  (`fpr --debug`, `fpr --safe`), a config file, or some mix? Can
  safe-mode heuristics be turned on for one module only?
- **Defaults for *k* and *T*.** Fixed starting values, or adaptive
  (back off on hot unchanged calls, tighten when values start moving)?
  Who can override them at run time?
- **Hashing large arguments.** Full structural hash, a sample of
  fields, or pointer identity under ownership? What is cheap enough
  for a long-lived actor loop, and when is "unchanged" allowed to
  mean "same box" rather than "deeply equal"?
- **Where logs go.** stderr, the existing prelude ring, a larger
  flight recorder, FPRLive, or a host file? ESP32 and QOS targets
  often have no console; the default sink has to work there.
- **False positives.** Legitimate fixed points, busy-wait polling,
  and servers that sit on an unchanged listen state will look stuck.
  How are they opted out, and does the heuristic ignore "no work
  pending"?
- **On stuck: trap, warn, or REPL?** A hard trap is sharp and
  reproducible. A warning keeps a server up. Dropping into a REPL
  or snapshot is the most useful, and the hardest to specify on
  bare metal.
- **Transactions and abort.** Does instrumentation run inside the
  transaction, or only at commit? Are trace effects journaled and
  undone on abort, or are they explicitly outside the transaction
  (like today's logging, which must not fail the program)?
- **WCET of debug builds.** Debug builds will be slower; that is
  expected. The question is whether we still publish a debug-build
  WCET, or treat debug as "not a WCET target." Release must stay
  unchanged.
- **Determinism.** Should traces be deterministic for a given input
  (record/replay, tests), or may they include timestamps, actor
  schedule and fuel? If both, which is the default?

## Useful additions

- A bounded ring-buffer **flight recorder**, dumped on trap or
  `require` failure, built on the existing prelude log ring rather
  than a second log system.
- **Call-tree and diff views** that show only the arguments that
  changed, not a full dump on every sample.
- **Record/replay**, which is cheap for pure code: replay the same
  argument sequence without the original environment.
- **Watchpoints** on a value or a Map key, reported when that
  location changes.
- **Time-travel stepping** through transaction journals: move to
  the statement before an abort and inspect bindings.
- A **`fpr debug` CLI** with Sol hooks, so scripts and tests can
  attach traces, dump the flight recorder, or start a replay
  without a new language surface.
- **Per-actor mailbox and depth stats** for QOS, next to stuck
  detection on actor loops.
- **`require` failures that print the violating arguments**, and
  optionally the named measure, so a precondition miss and a stuck
  warning share the same argument snapshot format.
