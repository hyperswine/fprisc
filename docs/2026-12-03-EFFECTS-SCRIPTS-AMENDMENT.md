# Effects in everyday scripts: inferred contracts and effect-polymorphic lists (amendment, draft)

3 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md). Nothing here
is decided. It follows the
[implementation review](2026-12-03-EFFECTS-IMPLEMENTATION-REVIEW.md) of the
same day, and a trial of writing ordinary Sol scripts with the features.

The owner's aim: effects and coeffects should be used often in Sol scripts.
Today 2 of fprisc's 263 Sol files use them (the library `sol/lib/ops.sol` and
its example), and none of the 499 in QOS, coscad and qrepo.

## 1. What stands in the way

Writing a small build script (a `Log` effect, an `OutDir` coeffect, a helper,
a map over names) met three refusals before it ran:

1. **Every helper must spell out its full contract.** A two-line helper with
   no signature that calls an effectful function is an error: "missing effect
   'Log' (required by 'build')", and again for each coeffect. Scripts are
   mostly small helpers without signatures, so this is the largest cost.
2. **`List.map build names` is refused** ("cannot pass effectful/coeffectful
   callback to pure higher-order function 'List.map'"). The script has to
   import `std/effect` and call `E.traverse`, which a script writer does not
   know to reach for.
3. **The two names for one operation** (`List.map` and `Effect.traverse`,
   `List.fold` and `Effect.fold`, ...) double what has to be learned.

## 2. Proposal A: infer the contract of a function without one

- A function **with** a contract (`| coeffect ...`, `| effect ...`, `| pure`)
  keeps it as a check, exactly as today. A contract is an interface promise.
- A function **without** one gets an inferred contract: the coeffects it
  reads and the effects it performs and does not handle, including those of
  what it calls and of the callbacks it is given, to a fixed point over
  recursive groups. It is not an error.
- An inferred requirement must still be met somewhere: by a `with` or
  `handle` around the call, by a caller's declared contract, or at the top.
  A `>` statement or `main` that leaves a requirement unmet is the error, and
  the message names the chain of functions that carried it.
- **Where inference stops.** A function exported from a library module (one
  `use`d by others) needs a declared contract when it has any requirement, so
  a library's interface does not change silently when its body does.
  Scripts and a program's own modules infer freely.
- `--requirements` and `--effects` print inferred contracts beside declared
  ones, marked as inferred.

What this changes: no program that compiles today changes meaning. Programs
refused today for a missing contract on a helper are accepted when the top
meets the requirement.

## 3. Proposal B: effect-polymorphic `std/list`

- `map`, `fold`, `filter`, `each`, `all`, `any`, `find` in `std/list` (and
  the prelude `List` struct) take the signatures `std/effect` already uses:
  `map : (a -> b | coeffect c | effect e) -> List a -> List b | coeffect c | effect e`.
  A pure callback gives empty sets, so pure code is unchanged.
- `std/effect`'s traversals stay as aliases for one release, then go, under
  the alias rule of D11.
- **What must respect it:** list fusion and the keyed-list rewrites reorder
  or merge traversals (`map f (map g xs)` into one pass interleaves the calls
  of `f` and `g`). They apply only when the callbacks are known pure; with an
  effectful callback the traversals run as written, left to right.
- `parMap`, `parMapReduce` and the vector kernels stay pure-only: a callback
  with any requirement is refused, as now.

## 4. Fixed on 3 December (bugs 1 to 3 of the review)

These were plain bugs, fixed without a design change:

1. **`exit` inside a lambda.** A `perform` of an effect whose handler exits,
   inside a lambda that does not handle the effect itself, was lowered as an
   ordinary function value and the exit was lost (the computation resumed).
   It is now refused with a message, unless the lambda is passed where an
   effectful traversal has an `$exit` twin (that case was always lowered
   correctly). Lowering `exit` per handler site, so the lambda can exit, is
   left for later.
2. **Name capture in callback summaries.** A lambda's summary saw only its
   own parameters, so a captured local named like a user's top-level
   effectful function was taken for that function. The enclosing locals are
   now in scope.
3. **`| pure` and callbacks.** A callback passed to a `| pure` function must
   now be shown pure, raw I/O included (it was unchecked), and a callback the
   checker cannot follow (a record field, a computed function) is refused for
   a `| pure` callee. A `| pure` function used through an alias is still not
   checked at the alias's calls; that needs effect sets on arrow types (the
   review's suggestion), which this page does not propose.

Tests: `tests/EffectsCheck.hs` group 39.

## 5. Not proposed here, and still open

- **Raw I/O as a built-in effect** (review bug 4 and its suggestion). Scripts
  do most of their work through files and processes; until those are effects,
  a contract covers only what a script routes through declared effects such
  as `sol/lib/ops.sol`'s. Proposal A makes routing through `ops` cheap, which
  is the practical path for now.
- **Q3**, effect sets on arrow types, handler binding, scoped-value escape,
  `stage` as a boundary, linear coeffects (review bugs 5 to 12).

## 6. Order of work, if accepted

1. Proposal A in `compiler/Effects.hs`: inference over the site graph the
   checker already builds, reports, and the library-export rule.
2. Proposal B: the `std/list` signatures, fusion and keyed-list guards, the
   `std/effect` aliases.
3. Port two real tools to prove it: the board runner
   (`machine/tangnano20k/board-host.sol`) and the Linux archive script, through
   `sol/lib/ops.sol` for files and processes. Fix what they expose.

## 7. Decisions for the owner

1. Proposal A as written, including the library-export rule.
2. Proposal B, including retiring `std/effect`'s names after one release.
3. Whether raw I/O becomes an effect before 1.0, since it decides how much a
   script's contract means.
