# Q3 and the effects work: where purity lives (design, for decision)

3 December 2026. Kind: **design page with decisions for the owner**. It
follows the [effects implementation review](2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md)
and records the fixes made the same day. **Decided the same day: option A and
every recommendation in §6; what was built is in §7.**

**Status (8 December 2026):** the contract-level Q3 decision in §7 is
unchanged. The [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.2
freezes that contract (`| pure`, `| trusted pure`, `IO`) and the effects
gate at 1.0, keeps the named surface experimental, and requires Sol to opt
in. The type-level bit remains 2.0.

## 1. What Q3 decided, and what it is for

Core spec Q3 (19 November): "an inferred two-level effect (pure /
effectful) carried on function types, reusing the row machinery. `parMap`
meaning, fusion and WCET depend on it."

Three users of the bit:

1. **`parMap` / `parMapReduce`** mean `map` / `fold` only for a pure
   callback. Today they accept any callback, and are `unsafe` only for
   termination.
2. **Fusion** (list fusion, keyed-list rewrites) reorders and merges
   traversals, which is sound only for pure callbacks.
3. **WCET** needs to know a callee performs no unbounded I/O.

The effects work of 2 December is not that bit. It is named, opt-in
contracts (`| effect E`, `| coeffect C`, `| pure`) checked by a syntactic
pass, with no effect on types.

## 2. What exists after 3 December

- `| pure` on a function: its body may not perform, read a coeffect, or
  reach a raw-I/O primitive (the impure-primitive list: `print`, files,
  actors, memory, devices), through any helper.
- **Callbacks to a `| pure` function** must be shown pure, raw I/O
  included; one the checker cannot follow (a record field, a computed
  function) is refused (review bug 3, fixed).
- **New: a callback parameter may require purity**, `(a -> b | pure)`, in
  any signature. A callback passed there must be a named function or a
  lambda that the checker shows pure, else the call is refused. This is the
  Q3 property at a call, without types.
- Purity of every named function and lambda is decided by the same walk
  (`argImpurity` in `compiler/Effects.hs`), so it is in effect inferred.

## 3. Where a contract-level check stops

The check follows names and lambdas, not values. It cannot see purity
through:

- an **alias** of a function that requires a pure callback (`p = apply2;
  p noisy 4`): the call has no known callee;
- a function **stored** in a record, list or closure and called later;
- **`parMap` itself**: its implementation spawns actors, so the checker
  cannot tell that it is observably pure, and a callback that calls
  `parMap` (the nested tests do) looks impure. Marking `parMap`'s callback
  `| pure` today would refuse `tests/std/solparallel.sol` and
  `tests/base/parmap.fpr`.

And raw I/O is not an effect name, so `| effect E` does not stop a function
from printing (review bug 4).

## 4. Options

**A. Q3 at the contract level (extend what exists).**

1. A **trusted pure** assertion for library functions that are observably
   pure but built on actors or memory (`parMap`, `parMapReduce`, the vector
   kernels, `Durable` caches): their `| pure` is believed, not checked,
   and it is allowed only in modules on the trust list
   (`approvedLibraries`), as `unsafe` is.
2. `parMap`, `parMapReduce` (list and vector) take `(a -> b | pure)`.
3. **Raw I/O as a built-in effect `IO`**: a function with a declared
   contract that reaches an impure primitive must list `IO`; `main`, `>`
   statements and unannotated script code provide it implicitly. Fixes
   bug 4 and makes `| effect E` a real bound.
4. Fusion and keyed-list rewrites run only where the callback is shown pure.

Cost: days, in `compiler/Effects.hs`, the parser, std and the fusion gates.
Holes left: aliases and stored functions (§3).

**B. Q3 as decided: a bit on function types.**

- `TFn` gains an effect component, inferred by unification with effect
  variables (the record-row machinery), with pure below effectful.
  `parMap : (a -> b ! pure) -> List a -> List b`. Aliases, records and
  closures carry it, so §3's holes close.
- The named effects stay a contract layer on top: an effectful arrow is
  one whose contract set may be non-empty.
- Cost: `TFn` appears on 695 lines in 36 files (inference, typed Core,
  the typed lowering, callbacks, regions, Sol's inference). Weeks, and
  every higher-order signature in std gains an effect variable when
  printed.

**Recommendation.** Do A now: it delivers Q3's three uses for the code that
exists (direct callbacks, which is how `parMap` is called everywhere in the
tree) at a fraction of the cost. Amend Q3 to say purity is a contract-level
property, with B deferred to 2.0 unless the alias and stored-function holes
turn out to matter for `parMap` safety in real programs. Choosing B later
stays compatible with A's surface: `(a -> b | pure)` reads as the type-level
annotation.

## 5. The review's bugs, after 3 December

| Bug | Status |
|---|---|
| 1 `exit` inside a lambda lost | **fixed**: refused unless the lambda is passed where an effectful traversal has an `$exit` twin. The word `exit` itself, in a lambda or a local function inside a handler arm, was still accepted and left only that function: refused since 24 December |
| 2 name capture in callback summaries | **fixed** |
| 3 `| pure` with callbacks | **fixed** (aliases still open, §3) |
| 4 `| effect E` does not bound raw I/O | **needs decision** §4 A3 |
| 5 scoped values escape | **partly fixed**: a `with managed` that returns a function reading its coeffect is refused; a value stored elsewhere is not caught. A resuming handler captured by an escaping closure is allowed, see 6 |
| 6 handlers bind where the closure is made | **needs decision**: recommended to keep lexical binding and document it. With bug 1 fixed, an escaping closure can no longer exit into a dead handler, so lexical binding is coherent |
| 7 exiting decided program-wide | **partly fixed**: only an effect whose own arm exits is exiting (a resuming effect beside it was marked too), and `$exit` twins keep declared `work`/`alloc`/`live`/`size` bounds. The whole-program ABI flip remains until `exit` is lowered per handler site |
| 8 `stage` inside a statement | **fixed**: one stage per statement (Sol) or definition (native) |
| 9 linear coeffects | **fixed**: a coeffect of a linear type is refused |
| 10 builtin profile skips effect errors | **fixed**: effect errors are reported in every profile |
| 11 no release on panic | **needs a line in the proposal**: a panic ends the actor and is not unwinding |
| 12 `get` is syntax | **fixed**: `get K` calls a user `get` when `K` is not a coeffect |

Tests: `tests/EffectsCheck.hs` groups 39 to 41.

## 6. Decisions for the owner

1. Option A or B for Q3, and whether to amend Q3's wording to A.
2. Under A: the trusted-pure assertion (A1) and raw I/O as a built-in
   effect `IO` (A3).
3. Bug 6: keep lexical handler binding and document it (recommended).
4. Bug 11: record in the proposal that a panic does not release managed
   providers.

## 7. Decided and built (3 December, later)

The owner took every recommendation in §6. Q3 now reads as a contract-level
property; the bit on function types (option B) is deferred to 2.0, unless
the alias and stored-function holes of §3 turn out to matter for `parMap`
safety in real programs.

**A1, trusted pure.** A signature may end `| trusted pure`. Its purity is
believed and its body is not checked, and it is allowed only on names from the
prelude, a module on the trust list (`approvedLibraries`, `core/trusted-modules.txt`)
or a trust-listed file compiled as the root; anywhere else it is refused
("allowed only in modules on the trust list"). A `| trusted pure` function is
`| pure` to its callers, so a callback that calls it stays pure.

**A2, `parMap`.** `parMap` and `parMapReduce`, list (`std/list`) and vector
(`std/vector`), are `unsafe (a -> b | pure) -> ... | trusted pure`; the
combining function of `parMapReduce` is `(b -> b -> b | pure)` too. A
callback must be shown pure. Two gaps of the 3 December slice were closed to
make this usable:

- a block-local name bound to a lambda, a local function, a named function
  or a partial application is judged by its definition
  (`marker = fn x -> ...; L.parMapReduce marker combine "" xs`);
- a parameter declared `(a -> b | pure)` may be passed on to another pure
  position; an undeclared one is refused with a hint to declare it. Inside a
  helper or a lambda, a callback passed on from upstream is not judged again:
  its own call site is.

`tests/base/parmap.fpr` sampled `myself` and `hartId` inside parMap callbacks
as instrumentation; those two probes now call the prelude's `parMapList` and
`parMapVector` directly, which carry no purity requirement.

**A3, raw I/O is the built-in effect `IO`.** A function with a declared
contract (`| effect ...` or `| coeffect ...`) that reaches an impure
primitive must list `IO` (`| effect Log, IO`), else: "missing effect 'IO':
it reaches the impure primitive 'print' (declare '| effect IO')". The walk
goes through unannotated helpers and through the callbacks the function
passes, and stops at callees with a contract (a callee that lists `IO`
counts as I/O). `main`, `>` statements and functions without a contract may
do I/O as before. `IO` has no operations: it cannot be declared, performed
or handled, and it is never lowered (no hidden argument). `| effect E` is
now a real bound: such a function does no raw I/O.

**A4, fusion.** Nothing to build. Typed list and vector fusion
(`Core/Typed/Fusion.hs`, `Core/Typed/ListFusion.hs`) already fuse only when
`Core/Typed/FusionSafety.hs` proves every callback uses arithmetic and
comparison primitives only, which is stricter than "pure" (it also refuses
callbacks that may trap, for rules that drop calls).

**Bug 6.** Handlers bind lexically, where a closure is made; this is the
rule, recorded in the effects proposal §31. With bug 1 fixed, an escaping
closure can no longer exit into a dead handler.

**Bug 11.** A panic ends the actor; it is not unwinding, and managed
providers are not released by it. Recorded in the effects proposal §31.

Tests: `tests/EffectsCheck.hs` group 42 (12 cases); the existing groups gained
`IO` in three contracts that print.

What is still open: aliases and stored functions (§3), `exit` lowered per
handler site (bug 7), and a value stored outside its `with managed` (bug 5).
