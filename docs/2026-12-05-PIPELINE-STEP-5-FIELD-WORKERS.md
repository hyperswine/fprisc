# Pipeline consolidation, Step 5, slice 1: field workers on typed Core

5 December 2026. Branch `pipeline-consolidation`. First slice of Step 5 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md),
after [Step 4](2026-12-05-PIPELINE-STEP-4.md).

## Result

- Field workers are made on typed Core, by `Core.Typed.FieldWorkers`, as the
  last checked link stage (after TRMC). A worker is a private entry of the
  definition it serves and is verified like any other closed code.
- The erased field-worker pass is removed: `Workers.hs` goes from 680 to 185
  lines and keeps scalar workers only. `FPR_NO_TUPLE_SCALARS` is gone with
  it. `FPR_NO_FIELD_WORKERS=1` now switches the typed pass off.
- The two passes do not make the same workers. Over the posix corpus the
  erased pass made 76 distinct workers and the typed pass makes
  125; 48 are common. See "What differs".
- Run time and memory are unchanged on the benchmark programs (0.97 to 1.03).
  Emitted code is 0.16% smaller on the posix corpus and 0.41% larger on QOS.
  Compiles take about 2% longer.
- **The gate as written cannot be run.** The QOS `check-all` no longer
  exists. See "The gate".

## What a field worker is

    step (a, b) n = if n <= 0 then a + b else step (b, a + n) (n - 1)

allocates a tuple at every turn only to take it apart at the next. `step`
gets a private worker that takes `a` and `b` in the tuple's place. `step`
itself keeps its interface and becomes a wrapper that takes its argument
apart once and calls the worker. Calls that build the product in place, in
the worker and anywhere else in the image, pass the fields to the worker
directly.

## The rules

A parameter gets a worker when exactly one product shape reaches it. A shape
is a tuple, one constructor with its fields, or a record. Evidence of a shape:

1. **Rebuilt in the loop.** The function's own recursive calls build the
   product at that position. A record update counts: `{ s | n = s.n + 1 }` is
   the record of its type with some fields replaced. A record literal counts
   when its fields are written in name order, or when they are plain
   arithmetic over locals, which may be evaluated in either order
   (`{sum = sum + n, count = count + 1}`); a literal with calls in fields
   written out of name order keeps its order and gets no worker.
2. **Built by a caller.** A call anywhere in the image builds the product
   there. A shape every value of the type has (a tuple, a record, the only
   constructor of a type) also arrives through functions that pass the
   parameter straight on (`vstack s kids = box Column s Nil kids`); one
   constructor of several does not.
3. **Handed to a worker.** The function passes the parameter to a function
   that has a worker for it.

For evidence of kind 2 alone, two more conditions hold:

- the body takes the parameter apart (a match, a pattern binding, a field
  read, an update);
- every turn of a loop stays in the worker: each recursive call passes the
  parameter itself or builds the product, and a code entry does not call
  back into its owner or the owner's other workers. Otherwise the worker
  would be one turn of the loop copied out, and the next round would copy
  another. Before this rule a literal list passed to `rev` produced an
  eight-deep chain of workers, each a copy of the body.

The wrapper of a shape every value has is a pattern binding and the worker
call. For one constructor of several it is a match: that constructor calls
the worker, any other runs the original body.

Inside the worker every use of the parameter must be one of: a match or
pattern binding that takes it apart, an alias, a field read, an update, the
product position of a call that has a worker, or the result of the function,
where the product is built once from the fields. Any other use (a capture, a
call the pass does not know, a field of another product) keeps the function
as it is.

Other limits:

- the worker's arity stays within the native bound of a private entry (64);
- at most eight product layers per function per round, eight rounds;
- a function named inside a vector operation, and what it calls, is left as
  written: the vector planner derives its kernels from the callback's body;
- list-builder (TRMC) bodies are left alone;
- a record that holds something linear is not split at a call (its fields
  would be read from the base more than once);
- a call becomes a worker call only if the result is one consistent instance
  of the worker's contract. See "Verifier facts".

## Where it runs

`Compiler.Compile.Link`, stage "checked field workers", on the targets the
optimizer's private workers serve: 64-bit, not `--arc`, not `--builtin`.
`Core.Typed.Pipeline.fieldWorkersPrograms` sees every artifact of the image at
once, as the fusion and TRMC stages do, so a call in the program can supply
the shape for a function of a library and then reach its worker.

## What differs

Distinct `$worker.fields.*` functions over each corpus, erased pass (the
compiler before this slice) against typed pass:

| | posix (151) | QOS (161) |
|---|---|---|
| erased pass | 76 | 94 |
| typed pass | 125 | 250 |
| in both | 48 | 66 |
| erased only | 28 | 28 |
| typed only | 77 | 184 |
| emitted assembly lines | 17,632,930 -> 17,605,273 (0.9984) | 23,235,113 -> 23,329,690 (1.0041) |
| functions in the `worker` emission class | 1,569 -> 1,202 | 1,448 -> 13 |
| functions emitted directly from the typed plan | 90,193 -> 91,564 | 130,684 -> 135,463 |

**Erased only.** Two kinds.

1. *The shape shows only after inlining.* The erased pass ran after the
   erased optimizer had inlined and specialized.
   `renderResponse (text status body)` in `std/http` is one: `text` returns
   the record, and only its inlined body shows it at the call. Most of the
   posix residue is specialized lambdas (`$typed.mono.NAME.N`). They come
   back when the inlining that exposes them runs on typed Core.
2. *Untyped fields read at two types.* QOS has state types whose fields carry
   no types (`NsSt = Type (NsSt ents grants)`, `Meta` in `mods/qlog`). Each
   function's pattern gives such a field the type its body needs, and a
   function that never looks at a field leaves it a variable. `ensureFix`
   hands its `Meta` to `sbW`; `sbW`'s worker says field 2 is `Int`,
   `ensureFix` says it is anything. A worker call is checked as one instance
   of the worker's types, so that call cannot be made and `ensureFix` keeps
   its body. `nsMsg` and `nsReceive` (`mods/ep`, `mods/epservice`) are the
   same case. The pass must not make the types agree: the field may hold
   another type on a path that never reaches the callee, and an `Int` field
   is free to travel raw. Giving these QOS types field types closes it
   (39 of the 161 QOS programs link one of the three).

**Typed only.** Shapes the erased pass did not follow: records updated in a
loop, a caller in another artifact, a shape passed through wrappers, and
constructors whose fields their type does not fix.

The `worker` emission class still holds the product-return and pack functions;
they are the next slice.

## Measured

Benchmarks, best of five, erased pass against typed pass (M4, same machine,
same session):

| Program | erased | typed | ratio |
|---|---|---|---|
| apps/format | 0.164 s | 0.165 s | 1.009 |
| apps/records | 0.210 s | 0.210 s | 0.999 |
| apps/sim | 0.174 s | 0.175 s | 1.004 |
| apps/treemap | 0.312 s | 0.309 s | 0.990 |
| apps/treemap_mutmap | 0.139 s | 0.139 s | 1.006 |
| clbg/binarytrees 18 | 0.372 s | 0.370 s | 0.994 |
| clbg/fannkuchredux 10 | 0.362 s | 0.361 s | 0.996 |
| clbg/nbody 5000000 | 0.490 s | 0.503 s | 1.025 |
| clbg/spectralnorm 2000 | 0.602 s | 0.601 s | 0.999 |
| clbg/mandelbrot 4000 | 1.092 s | 1.090 s | 0.998 |
| clbg/fasta 2500000 | 0.450 s | 0.446 s | 0.991 |
| sha | 0.045 s | 0.045 s | 1.001 |
| strbuild | 0.039 s | 0.038 s | 0.968 |
| helpers | 0.071 s | 0.071 s | 0.999 |

Peak memory is the same to 0.1 MiB on every row and the outputs are
identical.

Compile time, best of three with fresh unit caches, pass on against
`FPR_NO_FIELD_WORKERS=1`: `examples/pos1.fpr` 39.1 s against 38.3 s,
`examples/logbook.fpr` 28.7 s against 28.0 s (about +2%).

## Verifier facts

Three properties of typed Core shaped the pass.

- An `Apply` spine is checked argument by argument, each head carrying its
  own instance. A `CodeCall` is checked as one instance of the code's
  contract: every type variable of the contract must map consistently. Typed
  Core has functions whose body names an argument at one instance and its
  result at another (a constructor with a field its type does not fix, such
  as `MApp` in `std/mvu`). So before a call becomes a worker call the pass
  checks that the argument and result types form one instance (`fits`), and
  leaves the call alone otherwise.
- For such a constructor the declared field types use other variables than
  the body's patterns. The worker's field types are taken from the first
  pattern on the parameter in the body.
- A `case` has one scrutinee. A match on the parameter with nested patterns
  becomes a match over its fields, which is a clause match
  (`FunctionMatch`).

## The gate

Step 5's gate is "green QOS `check-all` at a recorded `fprisc`/`qos` commit
pair and P0 corpus drift review". The 163-leg `check-all` was retired from
QOS. What was run in its place, from QOS `0121251` with this tree as
`FPRISC_ROOT`:

- `fpr sol tools/sweep.sol`: Sol build, package and run smoke passed.
- `fpr sol tools/native-fixtures.sol plic blockrange`: 2 passed.
- `fpr sol tools/native-image-check.sol rv64`: 3 passed.
- All 161 programs of the QOS corpus compile for `qa64` (0 failures).

The same four passed at the baseline pair, fprisc `91910c2d` + qos `0121251`,
before the slice. The pair for this slice is this commit + qos `0121251`.
This is weaker than the gate as written: it does not run the QOS programs
beyond the smoke, the two fixtures and the image checks.

Corpus drift is the table above: every difference is a field worker made or
not made, and the functions around it.

## Verification

- `make unit-tests`: 54 suites pass, among them the new `TypedFieldWorkers`.
- Sol checks (`tests/run.sol --jobs 6`): 50 run, 0 unexpected outcomes;
  conformance 29 cases, 0 failed; std golden 64 cases, 0 failed.
- Posix corpus: 151 programs compile, 0 failures. QOS corpus: 161, 0.
- Benchmarks above: identical outputs.

## Not done

- The workers that need inlining first, and worker calls between functions
  that read an untyped field at two types ("Erased only").
- A record literal with calls in fields written out of name order: binding
  the fields first, in written order, would keep the order.
- A product bound to a name in the caller and then passed (`m = Meta ..;
  f m`) is not evidence; only a product written at the call is.
- Nested record updates (`{ s | a.b = 1 }`) are not split.
- Mutual recursion across definitions is not recognised as a loop by the
  "built by a caller" rule; the layer and round bounds stop it.
- Product returns, packs, reuse and regions: the later slices of Step 5.
