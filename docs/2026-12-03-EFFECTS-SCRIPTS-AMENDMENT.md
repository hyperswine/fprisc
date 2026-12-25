# Effects in everyday scripts: inferred contracts and effect-polymorphic lists (amendment, decided)

3 December 2026. Kind: **proposed amendment** to the
[effects and coeffects proposal](2026-12-02-EFFECTS-PROPOSAL.md). Nothing here
was decided when written; §8 records what was decided and built later the
same day. It follows the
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
   left for later. On 24 December two cases left over from this were fixed: the
   word `exit` inside a lambda or local function in a handler arm (refused), and
   an operation on the right of `and`/`or`, which ran even when the left side
   had already decided the answer. `tests/conformance/exit-*.fpr` has both.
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

## 8. Decided and implemented (3 December, later)

The owner accepted A and B ("do the handler gap and A and B"), together with
the handler-abstraction gap found by the
[script ports](2026-12-03-EFFECTS-SCRIPT-PORTS.md) (§2.1 there). All three
are in `compiler/Effects.hs`; tests are `tests/EffectsCheck.hs` group 43.

**A, as written.**

- Only an effect clause is a contract (`| coeffect`, `| effect`, `| pure`,
  `| trusted pure`). A plain type signature (`build : unsafe String -> Unit .`)
  still infers.
- The inferred contract is the least fixed point over the call graph the
  checker already builds: what a function gets, performs and calls, less
  what it provides or handles around each site. A contracted callee counts by
  its contract.
- An unmet requirement is reported where it reaches `main` or a `>`
  statement, or a function with a declared contract, in the form the
  unchecked-helper messages already used: "missing effect 'Log' (required by
  'line' via 'build')", naming where the requirement starts and the first
  function it passed through.
- The library rule: an inferred requirement on a library name is an error
  ("'f' is in a library module and needs a declared contract: it requires
  ..."). For native code a library name is one from a `use`d unit; for Sol,
  one not defined in the script being run.
- `--requirements` and `--effects` list inferred contracts with
  "(inferred)". `IO` is not shown for them: an uncontracted function may
  always do raw I/O.

**B, as checker transparency instead of new `std/list` signatures.** The
[profile gate](2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md), decided the
same day, keeps the prelude and `std/list` free of named effects, so their
signatures cannot change. The gate is not needed: lowering is lexical (§31 of
the proposal), so a `perform` inside a lambda already uses the handler of
the function the lambda is written in, whatever higher-order function calls
it. So:

- A callback with requirements may be passed to any higher-order function
  whose parameter is not declared `| pure`, and its requirements count at the
  place it is written. `List.map build names` and a user's `apply f x` work
  with effectful callbacks, and the requirement is inferred or checked as
  usual.
- A `| pure` callback parameter (`parMap`, `parMapReduce`, the vector
  kernels, a user's `(a -> b | pure)`) still refuses one, as before.
- Fusion does not reorder effectful callbacks: a lowered `perform` is a call
  through a handler value, which `Core/Typed/FusionSafety.hs` refuses as an
  unknown call.
- One case stays refused: a callback whose handler **exits** cannot go to a
  function without an `$exit` twin, because the exit would not stop the
  traversal. The message points to `std/effect`'s traversals, which stop at
  the exit. For that reason `std/effect`'s names are kept, not retired
  (§3's alias plan is dropped).

**The handler gap.** A function whose callback parameter has a concrete
effect or coeffect missing from its own contract now discharges it for the
callback:

```
onHost : (Unit -> a | effect Host) -> a .
onHost k = handle Host.tool argv -> B.query argv | ... in { k Unit }.
needed image = onHost (fn u -> neededOn image).
```

- The callback receives the handler (and the coeffect values) that are in
  force where the function calls it. Each call site wraps its argument to use
  them.
- If the function does not handle or provide the effect around the call, the
  requirement is the function's own: inferred, or refused by its declared
  contract.
- This is a source rewrite before checking and lowering, and it works
  across modules on both back ends. A handling function is checked like any
  other.

**Under the gate.** All three are part of the named-effects pass, so once the
gate is implemented they apply only in files that declare `effects`. Nothing
about them changes code that does not opt in.

**Effect on the ports.**

- `tools/toolchain-elf.sol` has one `onHost` instead of three copies of the
  handler. Its traversals are `List.filter`, `List.any` and `List.map` again,
  and `std/effect` is no longer imported. It keeps its seven contracts,
  because it is a library.
- `machine/builtin/esp32p4/baremetal/build.sol` lost both contracts. It uses
  `List.map` again, and its `--requirements` shows
  `build | effect Cmd (inferred)` (no `IO`).
- The check's two fixture handlers became one `onFixture`.

## 9. Inspecting Sol execution blocks (3 December)

Run `./fpr sol --requirements script.sol` to see the named coeffects and effects
for each execution block in source order. Each `>` starts a transaction, and
`>!` runs an immediate statement. A result binding such as `answer = > expr.`
has its own entry. Later uses of `answer` read its committed value. A script
whose entry point is an implicit `main` gets a single entry.

The summary follows helper calls and includes names supplied by `with` or
handled by `handle`. A name still needed at the block boundary appears under
`needs from outside`. The report considers possible branches and displays
named contracts only. For example, direct `print` can appear in a block with
no named effects. Inspection reads the script without executing its statements.

## 10. Bundle tool port results (3 December)

The bundle hash verifier and bundle identity generator now share the
`Ops.Workspace` coeffect and the existing read/process handlers. The verifier
declares one domain operation, `FileDigest.sha256`. Its live handler streams
exact bytes, while a test can supply digests without creating files. The test
drives the direct-read failure into the realpath fallback, verifies the exact
process request, and then runs the same helper under a policy that exits before
launching that process. The generator's test gives it a virtual output root,
supplies inventory text, checks the sort/deduplication requests, and inspects
manifest writes in memory. The command-line entry points retain their live
handlers and output format.

On a live fixture containing a duplicate entry, a symlink and a space in a
filename, both tools reproduced the original hashes, printed bundle identity
and two manifests byte for byte. A corrupted hash reference still failed.
The two fixture checks ran under both the interpreter and JIT. Reproduce them
with the Sol checks named `bundle-hash-effects` and `bundle-identity-effects`.

The most useful separation was between a workflow and its failure policy:
the caller could refuse a fallback without adding a branch to the verifier.
The main ergonomic cost was handler completeness. A fixture interested only
in reading text still needed an arm for `FileRead.exists`, and one inspecting
writes needed an arm for `FileWrite.remove`. The block summaries cover the
named operations; the CLI's direct printing is outside them.

During fixture development, a separate minimal script importing
`std/jsondoc` with just `> Unit.` exhausted a 350 MiB compiler heap under
`sol --requirements` locally. That also occurred without the bundle code.
The final write fixture inspects the emitted text directly. The compiler
cost of the JSON import remains undiagnosed.

## 11. Two implementations reconciled (3 December, evening)

A and B had also been implemented in the main checkout, in two commits that
were never pushed (`02a3fbb1`, `9b181563`). Their B made `std/list` and the
prelude `List` effect-polymorphic, which the profile gate rules out. The
design in §8 was kept.

Brought over from that work, onto §8:

- Patterns Slice 2 (payload-free enums).
- The `sol/lib/ops.sol` helpers and about a dozen operational scripts ported
  to effects, including `board-host.sol`.
- `--requirements` and `--effects` reports limited to what the script itself
  uses.
- The per-block requirements report (§9).
- The bundle tool ports with their two fixture checks (§10).
- A fix for repeated walks in the callback-purity check (the `seen` set is
  now passed on).
- `List.each` in Sol's prelude `List` (with no effect signatures, which are
  not needed under §8).
- The script edits the two commits had made: contracts dropped where they
  are inferred, `List.*` where they had used `std/effect`.

Not kept: their changes to `compiler/Effects.hs` for A and B, the
effect-polymorphic signatures in `core/prelude.fpr`, `std/list.fpr` and Sol's
prelude, and the `std/effect` header that called its traversals
transitional.

Three adjustments were needed so the ported scripts pass the rules already on
main:

- Eleven declared contracts that do raw I/O now list `IO` (the Q3 decision).
- `sol-bundle-hashes.sol` verifies digests with `Effect.traverse`, because its
  fixture's fallback policy exits.
- Six scripts had put several `stage`s in one statement or definition:
  `esp-idf/build.sol`, `tangnano20k/build.sol`, `build-softfloat.sol`,
  `linux-archive.sol`, `sol-bundle-build.sol` and `sol-bundle-stage.sol`. The
  stage rule refuses that (review bug 8): the stages share one transaction, so
  a later failure would undo an earlier stage. Their `stage` wrappers were
  removed, which is how these scripts ran before the ports.

Still to do: give each of those stages its own `>` statement, passing values
between statements with result bindings, so `--resume` gets real boundaries.
That needs the toolchains these scripts drive.

## 12. One statement per stage (3 December, night)

The six scripts from §11 now give each stage its own `>!` statement. A first
statement binds the configuration (`cfg = >! ...`), and each stage provides it
with `with cfg as ...`. A stage whose value later stages need binds it as a
result: the ESP-IDF version (`version = >! stage "Copy Units" {...}`), and the
bundle build's runner version and identity. `sol-bundle-stage.sol` either
stages a bundle or verifies one in a run, so it has a single stage
("Stage or Verify Sol Bundle") around its dispatch, as `sol-bundle-archive.sol`
does.

Splitting them found two faults in `--resume` itself (`sol-vm/Sol/Main.hs`):

- Stage labels were numbered by counting only `> e.` statements, while the
  run loop also numbers result bindings (`x = > e.`). In a script with a
  result binding, the journal recorded the wrong statement, and `--resume`
  skipped the wrong one.
- A skipped stage's result was not restored, so a later statement that read
  it panicked ("statement result read before its statement committed"). The
  journal now saves a stage's result with its `done` line, as a
  `result:INDEX:VALUE` line holding plain data (integers, floats, strings,
  bytes, constructors and records of them). A stage whose result holds
  anything else, such as a handle or a function, is not marked done and runs
  again on `--resume`, with a note on stderr.

Statements that are not stages, the configuration among them, run again on
every resume. EffectsCheck group 38 has a case for both faults.

`sol-bundle-build.sol` and `sol-bundle-identity.sol` still expected
`Sol 0.14.0-dev`, so `sol-install.sol` had failed since the version moved on.
The build now accepts any runner that reports `(scripting API 1)`, and the
bundle id is derived from the version the runner reports
(`sol-0.18.0-dev-api1-...`).

All six were run on this Mac:

- the SoftFloat and RV32 Tang Nano builds, plus a Link failure resumed with
  Compile skipped;
- the ESP-IDF image (with the vendor environment from the retired `env.sh`,
  which `machine/esp-idf/README.md` still names);
- the Linux arm64 archive, including the clean smoke test;
- `sol-install.sol` into a scratch prefix, which runs the bundle build and
  stage scripts.

One gap remains: the per-block report from §9 does not look inside a function
that handles its callback's effects (the `onHost` pattern). It lists those
effects as needed from outside, so `linux-archive.sol` writes its handler in
each stage instead of using such a function.

## 13. The block report sees handling functions (3 December, late night)

The gap at the end of §12 is closed. `formatBlockRequirements` now applies the
same handled-param rewrite (`desugarHandledParamsWith`) that `sol --check`
uses, to the helpers and to each statement, before it walks them. An argument
at a handled position then sits inside its own `with`/`handle`, so effects a
function like `onHost` handles are no longer listed as needed from outside.
EffectsCheck group 44 has a case, both with a lambda and with a named function
as the callback.

`linux-archive.sol` goes back to one handler: `onLive` streams processes and
prints warnings, and each stage is
`>! stage "..." { with cfg as ArchiveEnv in { onLive buildImage } }.`.
`sol --check` passes and `--requirements` prints the same four blocks as the
inlined version, with nothing needed from outside.
