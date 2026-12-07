# Pipeline consolidation, Step 1: the compatibility seam is gone

5 December 2026. Branch `pipeline-consolidation`. Step 1 of
[2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md](2026-12-04-PIPELINE-CONSOLIDATION-STATUS.md).

## Result

- A definition either has a typed plan or the compile stops and names it.
  There is no second lowering. `Legacy.compileGroup` / `Legacy.liftFix` are no
  longer called by the native compiler, and `SourceSelection` and `NativeCore`
  no longer carry compatibility clauses or declaration-only interfaces.
- The erased inliner and the erased vector-read pass are deleted for Base.
  `Inline.hs` keeps only `inlineSmall`, which `--arc` still uses (Step 6).
- **Not done: the erased specializer (`Mono.specializeCompatibilityWithProducts`)
  is still called and still does work.** See "What the count missed".

## The count

`fpr compile --remarks=json` reported one `CompatibilityLowering` remark per
compatibility owner. Over 200 posix programs (the pipeline corpus, examples,
`tests/base`, `tests/std`, benchmarks; 151 compile) and 206 QOS programs
(`programs`, `apps`, `tests`; 161 compile):

| Reason | posix | QOS |
|---|---|---|
| strict recursive value is not a function initializer | 3 | 0 |
| clauses differ from the checked owner | 0 | 0 |
| structure expansion | 0 | 0 |

The three were `main` in `tests/std/fixedmap.fpr`, `mutmap.fpr` and
`supervisor.fpr`, each because of a line such as `e = e + 1;`.

## The one port: a value binding is not recursive

The checker put every local binding in scope in its own right side. For
`e = e + 1` it resolved the right-hand `e` to the new binder, the typed planner
saw a recursive value and declined, and the old lowering then compiled it as a
plain `let`, where `e` means the previous `e`. So the two halves disagreed, and
`x = x + 1` with no earlier `x` passed the checker and failed later with an
unrelated message.

The integrated checker preserves strict rebinding: `e = e + 1` reads the
previous `e`. With no previous value the checker rejects an eager self-read
during initialization. Parameterized locals and direct lambdas can recurse.
A computed initializer can also select a recursive closure. Its selector
runs once per binding, and each call uses the selected closure and its
captures. The native conformance cases are `local-value-rebind`,
`local-value-self` and `local-selected-recursion`.

After this, both corpora report zero entries.

## What the count missed

The page assumed the erased passes only touched compatibility owners, so zero
owners would make them dead. That was tested directly: each pass was replaced
by the identity and the assembly of every program compared.

- Erased inliner and vector-read pass: no function body changes in either
  corpus. Deleted.
- Erased specializer: 25 of 151 posix programs compile to different, worse
  code without it (for example `tests/base/inlining.fpr`: a known function
  value passed through a `let` is no longer called directly). It creates no
  clones any more, but its walk still resolves known partial applications in
  bodies that came from typed Core, and later passes rely on the unique local
  names it assigns. This is a live erased-only rewrite. Porting it to
  `Core.Typed` belongs with Step 2; until then `Mono` stays imported by
  `Compiler/Compile/Emit.hs`, and the Step 1 gate "no native module imports
  `Mono`" is not met.

## Other changes

- `tidFor`, `fnv32` and `collectI64Fields` moved to `Compiler.DataLayout`.
- The `Desugared` facade moved out of the compiler into
  `tests/CheckedProducts.hs`. Tests that built compatibility owners on purpose
  now check the refusal, or were removed where the situation cannot be built
  any more (a declaration-only interface, an unchecked definition colliding
  with a generated region name).
- The `CompatibilityLowering` remark and the `path` remark kind are removed.

## Checks

- Assembly of all 151 posix and 161 QOS programs is byte-identical to the
  base commit, apart from the three programs that now take the typed path.
  (Compare compilers inside their own tree: a binary run on another checkout
  resolves some modules through its own home and compiles a different set.)
- `make unit-tests`, and `tests/run.sol`: 50 run, 0 unexpected.
- Not run: the QOS sweep.

## Starting point for Step 2

`examples/logbook.fpr`, posix, this commit:

- `# typed lowering` totals: s1=2517, typed=2491, direct=2328, optimized=116,
  worker=87, refused=0.
- `FPR_TYPED_LOWER_OPTIMIZED=1` lists 279 reshaped functions: 162 `same`,
  68 `plan application vs lowered application`, 38 single-use lets sunk,
  3 `plan constructor vs lowered application`, 8 lets that differ.
- `FPR_TYPED_LOWER_STAGES=1` (root unit): s1=410, first changed at
  placed=108, at mono=19, at optimized=151.

The 19 "mono" functions are the erased specializer's share. Step 2 has to
port that rewrite as well as `BuildStrings` and the fusion cases.

## Decided (owner, 5 December)

- The local-binding rule above is the language rule.
- The erased specializer's port is part of Step 2.
