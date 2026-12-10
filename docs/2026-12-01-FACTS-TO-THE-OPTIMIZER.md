# Facts to the optimizer: audit and proposal (1 December 2026)

Status: proposal. Nothing here is implemented. Audited at `091f3ed2` on arm64
macOS, `--system=posix`.

## Summary

The checkers prove a great deal about a program, and almost none of it reaches
the passes that decide how the program is compiled. The audit found four facts
of this kind, all of which stop at the checker:

| Fact the checker proves | Where it stops | Who works it out again |
|---|---|---|
| Preconditions, `require`, refined aliases, `len` | `Precond.hs` rewrites the surface AST and prints a note. No later pass reads the result. | `Safety.hs`, `Compile/Cost.hs`, `StdBridge.hs`, `Codegen/Interval.hs`, `Codegen/StringScan.hs` |
| Integer ranges | Computed per function on the SSA IR only. Nothing crosses a call. | Every function, from nothing |
| Measures | Used for the unsafe rule and for cost equations. | `measureCheck` runs five times; tick, stack and heap bounds refuse it |
| Linearity | Diagnostics are kept. The constraints map has no reader. | At least eight passes derive uniqueness or escape for themselves |

Two further gaps are about reach, not about lost proofs:

- A call into another unit carries an arity and nothing else: every argument
  and the result are tagged words, and the callee is assumed to allocate.
- About 40 of the 68 places where an optimization is declined say nothing, and
  no tool totals the ones that do.

The proposal is six stages, F0 to F5, ordered so that each one is small, can
be measured on its own and changes no ABI until F4. F0 (count the declines)
and F1 (keep proved predicates as facts) are the two worth doing first.

## What was measured

Corpus: the 8 `tests/bench/clbg` programs, the 14 `tests/bench/apps` programs
and `examples/logbook.fpr`, 23 in all. Each was compiled with
`FPR_RECEIVE_NOTES=1 FPR_PRECOND_NOTES=1 FPR_TYPED_IR=1`, and again with
`--remarks=json`. All 23 compiled.

Two cautions on reading the numbers. They are static counts of sites, not
counts of executions. And std is compiled into every program, so sums across
programs repeat std's sites; the remark and region figures below are counted
once per distinct site, the precondition figure is a plain sum.

**Preconditions.** 407 obligations summed over the corpus: 230 discharged,
2 checked at run time, 175 left as "builtin trap". The last group is the
important one. It is 43% of all obligations, and it is the divisor of `/` and
`%` and similar builtin operands, where the checker could not prove the
predicate and the primitive keeps its own trap. For the 230 that were proved,
the code generator is not told.

**Typed inlining and callbacks** (`--remarks=json`, distinct sites):

| Decision | Applied | Declined | Declined because |
|---|---|---|---|
| Inline | 3,733 | 3,004 | recursive callee 1,655; over the weight limit 1,348; arity mismatch 1 |
| Callback specialization | 358 | 1,035 | target not known 692; no known argument 317; unsafe argument 26 |
| Fusion | (not reported) | 3 | callback effect |

Of the 1,035 generic calls left, 436 sit inside a recursive group and 19 in a
receive loop, which is where they cost something.

**Regions** (distinct functions): 98 loop regions placed; 281 declined. The
declines are: private list builder state cannot cross a region boundary, 96;
state is unbounded, polymorphic or lacks type evidence, about 98; a TRMC
builder's entry, 56; non-tail, partial or escaping recursive call, 31.

**Runtime calls left in the output** (static sites in the assembly):

| Program | Sites | What they are |
|---|---|---|
| nbody | 184 + 56 | out-of-line `$vec.get.float` and `$vec.set.float` |
| nbody | 128 + 37 | the exact-Int slow path of `+` and `*` |
| spectralnorm | 77 + 17 + 10 | slow paths of `+`, `*`, `/` |
| logbook | 81 | `fpr_apply` (generic call) out of 5,394 calls |
| logbook | 1,639 / 857 / 429 | fuel, allocation and stack-growth slow paths |

nbody is a float program; 165 integer slow-path sites in it are loop counters
and indexes whose range the compiler did not establish.

**Typed lowering** (root unit of logbook): 409 of 429 functions are in the
typed class; 388 are emitted from it; 20 are reshaped by the erased optimizer
and 9 are worker wrappers. Assembly is identical with `FPR_NO_TYPED_LOWER=1`.

## Audit findings

Paths are under `compiler/`.

### 1. Proved predicates are erased

- `applyPreconds` (`Precond.hs:787`) does all precondition work on the surface
  AST. Its output is the rewritten AST and one `PreNote` per obligation, which
  `Compile.hs:358-381` counts and prints.
- A proved `require` is replaced by `Unit` (`Precond.hs:1088`). An unproved one
  becomes a `case` in the body, which the range pass later reads as a
  dominating comparison. So a proved requirement gives the code generator less
  than an unproved one.
- For `/` and `%` the pass only writes the note. The AST is unchanged whether
  the divisor was proved non-zero or not (`Precond.hs:1004-1015`).
- A function never sees its own precondition. The check is placed at the call
  site (`buildChecked`, `Precond.hs:1195-1218`), and the range pass starts a
  function with no facts about its parameters (`Codegen/Interval.hs:207-217`).
- Case-arm length facts (`Nil` means length 0, `Cons` means length at least 1;
  `Precond.hs:1114-1127`) stay in the prover.

### 2. Ranges exist only inside one function's SSA

- `Codegen/Interval.hs` is the only range analysis. Its sources are constants,
  `strlen`, byte loads, masks, the vector length cap, `x ± k` steps, dominating
  comparisons and loop induction.
- `!=` yields no fact (`Interval.hs:36`), so a non-zero divisor can never
  remove a division trap.
- A tagged integer "bounds nothing" (`Interval.hs:115-124`), because it may be
  a big integer. Exact `Int` values are tagged almost everywhere.
- Only the raw operations `OArith` and `OArithFits` are ever discharged. The
  exact-Int operation `OArithVal` keeps its slow path whatever the bounds,
  except inside the loop copies `Codegen/RawInts.hs` makes.
- Typed Core carries no range. Binder evidence is a type scheme and a linear
  shape (`Infer/Evidence.hs:23-34`).
- No range crosses a call or a unit.

This is the cause of the 1.27x exact-Int slowdown recorded on 22 November, and
of the integer slow-path sites in nbody above.

### 3. Measures are proved and then mistrusted

- `measureCheckCG` (`Safety.hs:433-472`) gives each function a measure with a
  kind and a step. It is recomputed in five places.
- Its consumers are the cost equations (`Cost.hs:373-388`) and result sizes.
  Regions use it only through a yes or no test, "does allocation grow"
  (`ReceiveTurns.hs:423-432`).
- Tick placement keeps one tick per iteration in every recursive function and
  imports no measure (`Codegen/Placement.hs:13-22`).
- The stack bound says "No source termination annotation is trusted here"
  (`Codegen/Stack.hs:55`); the heap bound says the same (`Codegen/Heap.hs:73`).

### 4. Linearity has no reader

- `checkLinearity` returns diagnostics and a constraints map
  (`Frontend/Linearity.hs:199-219`). `Compile.hs:571-572` keeps the
  diagnostics. Nothing reads `linearityConstraints`.
- Uniqueness or escape is then derived separately by: `Reuse.hs` with
  `Reuse/Analysis.hs`; `Reuse/ListSpine`; `Core/Typed/TrmcProof`;
  `Core/Typed/VectorRead`; `Core/Opt/Vector`; `Core/Opt/PairReturns`; the
  region call-site test in `ReceiveTurns.hs`; and `Arc.hs`.

### 5. A unit boundary carries an arity

- The typed stages run on the whole linked program in memory
  (`Compile/Link.hs:22-79`), so typed inlining and callback specialization do
  see across units.
- The erased optimizer and code generation run per unit. An imported call is
  `Callee h Imported (replicate n TVal) TVal` (`Codegen/Lower.hs:512`): tagged
  words in, a tagged word out.
- Scalar workers and pair returns are local to a unit
  (`Core/Opt/Pipeline.hs:71-72`). Only the root unit receives imported bodies
  for specialization (`Compile/Emit.hs:524-526` against `683-690`).
- The "never allocates" set treats every call that is not local as allocating
  (`Codegen/Simplify.hs:222-241`).
- The only thing stored per unit is assembly. A cache hit gives no facts to
  the units that call it (`Compile/Emit.hs:518-522`).
- Roadmap phase P1 (summaries) has its analyses but no stored summaries; the
  roadmap says so itself.

### 6. About twenty fact tables, none shared

There is no table keyed by binder identity. `Core/Identity.hs` defines the
identities only. The pipeline threads about twenty separate maps:
`ScalarSignatures`, `ProductParameters`, `CheckedKinds`, the kernel kinds
recomputed in lowering, layouts, pool resetters, spine builders, map bodies,
the allocation-free set, three arity maps, code declarations, linked symbols,
the callback catalog, inlining candidates, region interfaces, the precondition
and measure tables, resource equations, stack and heap facts, the callable
analysis and the type-instance catalog. The callable-flow summary
(`Core/Typed/Callable.hs:3`) is computed and has no consumer.

### 7. Declines are mostly silent

68 decision points decline an optimization. By the kind of information that
was missing:

| Missing | Points |
|---|---|
| Nothing: a size or policy limit | 25 |
| Type or layout | 13 |
| Uniqueness, aliasing or escape | 10 |
| Callee or body not known | 9 |
| Effect or trap behaviour | 6 |
| Termination or a bound | 4 |
| Integer range | 1 |

The single range point is misleading: range gaps show up as code that is
never specialized, not as a decline anyone records.

`--remarks` is the only structured channel and covers the typed inliner,
callback specialization, fusion and region placement. About 40 points print
nothing, among them generic-apply fallback in lowering, raw-Int loop copies,
overflow checks kept by the range pass, reuse, TRMC and monomorphization.
`Representation.declined` is never written, so its remark is always empty.
No tool totals remarks across a corpus.

## Proposal

Each stage states what it delivers, how it is checked, and what it lets go.

### F0. A decline census

**Deliver:** a Sol check that compiles the corpus above with `--remarks=json`
and writes one table: decision, reason, count, count in a recursive group or
receive loop. Extend `--remarks` to the silent points that matter first:
generic apply in lowering (`Lower.hs:1081-1100`), exact-Int operations left on
the slow path, overflow checks kept, reuse and TRMC refusals. Record the table
in `bench/` so a change shows as a difference.

**Check:** the table for `091f3ed2` reproduces the numbers in this page.

**Why first:** it costs little, changes no output, and turns every later stage
into a number that goes down.

### F1. Proved predicates become facts

**Deliver:** a primitive `$assume` that the precondition pass leaves wherever
it discharged or placed a check:

- at the entry of a function, one per own precondition (the caller has proved
  or checked it);
- in place of a proved `require`, where `Unit` is written today;
- after a runtime check, on the passing arm;
- at a proved `/` or `%`, on the divisor.

`$assume` evaluates nothing and emits no code. Lowering turns it into range
facts for `Codegen/Interval.hs` and then drops it. Teach the range pass two
things it lacks: a fact from `!=` against a constant, and bounds on a tagged
integer that is known to be small.

**Check:** assembly differs only by removed checks; the conformance suite and
`unit-tests` pass; the census shows fewer integer slow-path sites and fewer
division traps. An `$assume` whose predicate the evaluator finds false is a
compiler error in the test build, so a wrong fact is caught, not trusted.

**Lets go:** the runtime `i >= 0` test in `Codegen/StringScan.hs:150` where a
precondition covers it; the predicate re-reading in `StdBridge.hs:302` and
`Compile/Cost.hs:57-61`.

**Risk:** a fact must only be assumed where the check really ran. Function
values enter through `$precond` wrappers (`Precond.hs:837-853`); the entry
`$assume` belongs after that wrapper, not in the raw body an unchecked caller
could reach. This is the one place to get right.

### F2. Ranges on types

**Deliver:** an optional interval on `Int` binders in typed Core, filled from
literals, guards, `len`, refined aliases, `$assume` and measures. The typed
optimizer keeps it through inlining and monomorphization. Lowering picks the
raw representation when the interval fits a word, and the exact one otherwise.

**Check:** the same answers on the whole suite, including the exact-Int
conformance cases at the word boundary; nbody and spectralnorm lose their
integer slow-path sites; the 22 November exact-Int benchmark is measured again.

**Lets go:** `Codegen/RawInts.hs` loop copies become a fallback for ranges
known only at run time, and the opt-in `$scalar.isInt` guard in `Workers.hs`
is no longer the only cross-function case.

**Depends on:** F1 for the facts, and typed lowering being the path that is
emitted.

### F3. Measures and linearity reach their users

**Deliver, measures:** compute the measure table once and pass it on. Where a
loop's trip count is bounded by a measure and the body is bounded, tick
placement charges the fuel once at entry. Region placement reads the bound to
size a region. Stack and heap bounds stay as they are: their refusal to trust
source annotations is a stated policy for admission, and this proposal does
not change it.

**Deliver, linearity:** export the checker's result as "this binder is
uniquely owned here" on typed Core. Move the uniqueness tests in `Reuse`,
`TrmcProof` and `Core/Typed/VectorRead` to read it, one at a time, each with
the old test kept as an assertion until the two agree on the corpus.

**Check:** fuel accounting matches the scheduling contract of the semantic
policy (decision D2 of 8 November); the region census shows fewer declines in
the "state is unbounded" and "list builder" groups; reuse counts do not fall.

**Lets go:** four of the five `measureCheck` runs; the separate escape proofs
that the assertion shows to be equal.

### F4. Summaries across units

**Deliver:** a small record per exported function, stored beside the unit's
assembly and part of the cache identity of the units that read it:
allocates or not; may trap or not; result range; which arguments are consumed;
the scalar or pair convention, if it has one. Callers use it for the
allocation-free set, for ranges across calls, and to call a worker entry
directly.

**Check:** a QOS pin trial for the convention part, as roadmap P3 requires for
anything that changes a calling convention. The other four fields change no
ABI and can land first.

**Lets go:** the name-prefix selection of std/map bodies
(`Reuse/Analysis.hs:211-216`) and the rule that only the root unit sees
imported bodies.

This is roadmap P1 finished, with the convention field as the first slice
of P3.

### F5. One fact table

**Deliver:** a single table keyed by binder identity that the stages above
write to and read from, replacing the maps they touched. Do this last and
only for the tables F1 to F4 already unified; it is a tidy-up of what those
stages produce, not a goal of its own.

## What this proposal leaves out

- **Profile-guided feedback.** Output would depend on a training run, which
  works against reproducible cost and WCET.
- **A new iteration form for collections.** The roadmap already defers it.
- **Raising size limits.** 1,348 inline declines are "over the weight limit"
  and 25 decision points are limits. Those are tuning, and F0 gives the data
  to tune them; they are not missing information.
- **Recursive inlining.** 1,655 declines are recursive callees. That is
  correct behaviour.
- **Trusting measures for stack and heap admission.** A separate decision.

## Relation to the pipeline roadmap

| This proposal | Roadmap |
|---|---|
| F0 | completes the P0 inventory with counts |
| F1, F2 | new; they need P2 (typed lowering emitted) and are cleaner after P4 |
| F3 linearity | part of P3's ownership evidence |
| F4 | P1 summaries, and the first slice of P3 |
| F5 | what P3 calls one plan read by every consumer |

F0 and F1 need nothing from the roadmap and can start now. F2 is where
making the typed lowering authoritative starts to pay: a range on a typed
binder has nowhere to live in erased Core.

## Decisions for the owner

1. Is `$assume` acceptable as a primitive, given the rule that a false one is
   a compiler error in test builds and silently trusted in release builds?
   The alternative is to keep every proved check as a real comparison and let
   the range pass remove it, which is safer and leaves more work for later
   passes.
2. Should a measure-bounded loop charge its fuel once at entry? It changes
   where a yield can happen, within the scheduling contract.
3. F4's convention field needs QOS pin trials. Start it now, or hold it until
   the next planned pin move?

## F2 measured before building (3 December 2026)

F2's check named nbody and spectralnorm losing their integer slow-path
sites. Before building it, the payoff was measured on an M4 at `46c08cbf`:
a temporary build that treated every overflow test in the raw-Int loop
copies (`OArithFits`) as passed, which is unsound and was not kept, against
the normal build, best of three, the same output.

| Benchmark | With the tests | Without |
|---|---|---|
| spectralnorm 2000 | 0.61 s | 0.60 s |
| nbody 5,000,000 | 0.50 s | 0.53 s |

The tests are well-predicted branches. spectralnorm's inner loop runs about
ten of them an iteration (`a i j` computes `(i + j) * (i + j + 1) / 2 + i + 1`
from counters bounded only by `n`, which comes from the command line), and
removing all of them changes nothing measurable. So the first slice
considered, a range test on `n` at the raw loop's entry that would let the
range pass drop the per-operation tests, is not worth its code size, and was
not built.

What F2 can still buy is outside the loops: an `Int` that crosses a call
boxed and tagged, and fields. Those were not measured here; a census of tag
and untag work at call boundaries should come before any F2 slice.


## Decisions taken (10 December 2026)

The three decisions above, as they stand at `14a66c76`.

1. **`$assume`: accepted, 1 December.** Recorded in
   [assume facts](2026-12-01-ASSUME-FACTS.md). It landed without a new
   primitive, as a test whose failing arm is a dead arm. It is trusted in an
   ordinary build and kept as a trap with `FPR_ASSUME_CHECK=1`.
2. **Fuel once at the entry of a measure-bounded loop: declined.** Every
   loop iteration keeps its tick.
   - Decision 2 of the
     [semantic policy](2026-11-07-PIPELINE-SEMANTIC-POLICY.md) requires a tick
     on every cycle and a finite bound between safepoints. Charging once at
     entry removes the tick from the cycle, and when the trip count comes from
     a run-time value such as `n` the segment has no static bound. So this
     would need an amendment to that decision, not a move within it.
   - The [WCET review](2026-12-10-WCET-REVIEW.md) found `PROVEN` bounds that
     real runs exceed. Measures are not yet trusted enough to place fuel.
   - With [register fuel](2026-11-10-REGISTER-FUEL.md) a tick is close to
     free, so the gain is small.

   F3's measure work goes on without it: one measure table passed on, and
   region placement reading the bound. Fuel refinements are 1.x
   ([release criteria](2026-12-03-V1-RELEASE-CRITERIA.md) §4). Revisit with a
   cycle model, as an amendment to Decision 2.
3. **F4's convention field: held until after the 1.0-rel pin trial.** It is
   not started now, and it does not ride the release pin.
   - Exit criterion 5 of the release criteria makes the next planned pin move
     the release pin. An ABI change there adds risk to the trial 1.0 depends
     on, and F2–F5 are 1.x, cost only.
   - The payoff is not measured. The 3 December measurement above found the
     loop overflow tests cost nothing measurable. A census of tag and untag
     work at call boundaries comes first.

   F4's other four fields (allocates, may trap, result range, consumed
   arguments) change no ABI, need no pin trial, and can land whenever F4
   starts.
