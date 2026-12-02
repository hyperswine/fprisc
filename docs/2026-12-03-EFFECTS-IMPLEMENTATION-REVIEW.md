# Effects and coeffects: implementation review

Kind: **assessment**. Written 3 December 2026. Nothing here changes code.

Reviewed fprisc main at `d8330587` (Effects Milestone 6, slice 4), fetched
around 1:45 AM AEDT on 3 December. Built on the Linux box as `fpr 0.18.0-dev`
with GHC 9.8.2 (`cabal build -w ghc-9.8.2 exe:fpr`). The checks and probes
were run against that binary. Main had already moved to `11de2b87` by the
time this page was written (see [CI at review time](#ci-at-review-time)).

The work implements
[the 2 December proposal](2026-12-02-EFFECTS-PROPOSAL.md). It is a
restricted, opt-in contract system for Sol-style operational code. It is
**not** core-spec Q3 (an inferred pure / effectful bit on function types).

## What it is

Nine milestone commits on 2–3 December, after the proposal
(`545c1ac1`): M1 `0af9e3b0`, M2 `9dc29f45`, M3 `b996cd3a`, M4 `38ce00e2`,
M5.1–2 `03c32685`, M5.3–4 `7a740800`, M6.1 `4dec8818`, M6.2 `53e121da`,
M6.3 `128da464`, M6.4 `d8330587`. The checker and lowering live in
[compiler/Effects.hs](../compiler/Effects.hs) (1,903 lines). Tests are in
[tests/EffectsCheck.hs](../tests/EffectsCheck.hs) (37 groups). Libraries:
[std/effect.fpr](../std/effect.fpr), [sol/lib/ops.sol](../sol/lib/ops.sol).

**Declarations and syntax.**

```fpr
coeffect Cfg : Int.
effect Log { info : String -> Unit }.

f : A -> B | coeffect Cfg | effect Log.
g : Int -> Int | pure.
traverse : (a -> b | coeffect c | effect e) -> List a -> List b
         | coeffect c | effect e.
```

A lowercase name in a clause is a variable and only propagates the
callback's requirements to the caller. `(a -> b | pure)` is a parse
error. Expressions: `get C`, `with v as C in { … }`,
`with managed {acquire, release} as C in { … }` (the `with managed`
expression has type `Result`), `perform E.op args`,
`handle E.op p -> body | … in { … }`, `forward E.op args`, `exit v`,
and `stage "label" { … }`.

**Checking** ([compiler/Effects.hs](../compiler/Effects.hs):222–535) is a
separate syntactic pass over surface `STop`, using name-based sets. Effects
and coeffects are not part of `Ty` and are not inferred. A value of type
`Int -> Int` may still be effectful. A function with a contract is
"checked", but an unannotated function that calls a checked effectful
function is still an error: contracts are viral. `| pure` also forbids
reaching the impure-primitive list in
[compiler/Compiler/Compile/Support.hs](../compiler/Compiler/Compile/Support.hs):363
through unannotated helpers. Raw I/O is not itself an effect: a function
declared `| effect E`, and any unannotated function, may call `print`,
`fileWrite` or `spawn` freely. Mention is use: naming an effectful
function as a value requires its effects at the mention site.

**Lowering** ([compiler/Effects.hs](../compiler/Effects.hs):639+) turns
coeffects into hidden leading arguments (`$ce.i`) and effects into hidden
handler records (`$ef.i`). Closures capture them at the creation site
(lexical). If any handler block in the program uses `exit` for effect
`E` (`collectExitingEffects`, :539–575, per `handle` block, not per arm),
every `| effect E` function is lowered to return `Result r $ex`.
Higher-order functions with effect variables get `$exit` twins, which
drop `$work` / `$alloc` / `$live` / `$size` markers (:729–732). Ordinary
inference then runs on the rewritten program, so type errors mention
`$ce_check.Cfg`, `$ce.0`, `Result`, or "case arm".

[V1-CORE-SPEC](2026-11-19-V1-CORE-SPEC.md) Q3 and
[V1-SEMANTICS](2026-11-26-V1-SEMANTICS.md) §4 and §8 still say types
carry no effect, and that remains true. `parMap` is still `unsafe`
([std/list.fpr](../std/list.fpr):365,
[std/vector.fpr](../std/vector.fpr):27).

## Verdict

The simple cases work: direct calls, `with` / `get`, local handlers,
`forward`, `exit` in straight-line code, and `Effect.traverse`. The
implementation is not sound for closures, higher-order code or `exit`
from a lambda, and it does not discharge Q3, so it cannot make `parMap`
safe.

## What works

`cabal test test:EffectsCheck` reported "all 37 test groups passed".
Probe ids below were run natively and on the Sol VM, and they agreed.
The seven also run under the Sol JIT (p12, p13, p14c, p15, p16, p30,
p32) agreed with native and the VM as well.

- A `| pure` function calling an effectful one is rejected (p01), as is
  one that reaches `print` through an unannotated helper (p02).
- An effectful lambda passed to `List.map` is rejected (p04). `parMap`
  given a named effectful function is rejected (p08). A missing coeffect
  is rejected (p09).
- `Effect.traverse` works, including an exiting callback via the `$exit`
  twin: `[10, 20] [-1] [10, 7, 20]` (p32). A missing effect on the
  caller is reported (p26). Nested `forward` / `exit` works (p16).
  Straight-line `exit` and resume work (p15).
- Preconditions still fire, with blame, through the hidden arguments
  (p24). `exit` releases a managed provider (p30). `get` twice on a
  linear coeffect is caught (p29). A `| pure` function that handles an
  effect locally is accepted; `print` in that handler arm is rejected
  (p25).
- Sol `--requirements`, `--effects`, `--plan`, `--check` and `--trace`
  (with secret redaction) work (s01). `--resume` skips a finished
  top-level `> stage` statement (s02).

## Bugs and holes

Ranked worst first. Each repro is a minimal snippet of the probe that
failed. Line numbers are for `d8330587` (Effects.hs was unchanged
through `11de2b87`).

### 1. `exit` inside a lambda is silently ignored

The computation resumes instead of exiting. Native, Sol VM and Sol JIT
all printed the continuation and `r=5`:

```fpr
effect Abort { stop : String -> Unit }.
main = r = handle Abort.stop s -> exit (0 - 1) in {
  g = fn x -> _ = perform Abort.stop "stop now";
                _ = print "continued past exit (BUG)"; x;
  g 5 };
  print "r={r}".
```

If the result of `perform` is used, the error leaks a lowered type
(`Result o65 Int`, p14d). Escaped closures (p14b) and actors (p22b) do
the same. Cause: `exprMayExit` treats every lambda as non-exiting
([compiler/Effects.hs](../compiler/Effects.hs):1152,
`SLam _ _ -> False`), and `lowerPureE`'s `perform` (:963–968) ignores
the exit tag.

### 2. Name capture in callback summaries

`summarizeArg` builds a lambda's sites with only that lambda's
parameters bound ([compiler/Effects.hs](../compiler/Effects.hs):1882).
A user top-level effectful or coeffectful function whose name matches a
free local in a prelude or `std` lambda then fails compilation with
errors attributed to the prelude. On native, the names `f`, `h` and
`n` did this; on Sol, `f` and a nullary `v` did (p21, p23):

```fpr
effect Log { info : String -> Unit }.
f : Int -> Int | effect Log.
f x = _ = perform Log.info "f"; x.
main = print "{handle Log.info s -> Unit in { f 1 }}".
```

The same capture also produces false errors in user code (p21b).

### 3. `| pure` is not sound for higher-order code

Raw-I/O callbacks are never checked. This `| pure` function printed
(p36):

```fpr
noisy x = _ = print "io"; x.
viaArg : (Int -> Int) -> Int -> Int | pure.
viaArg g x = g x.
main = print "{viaArg noisy 2}".
```

Declared-effect callbacks also get through any argument that is not a
bare variable or a lambda (`ident eff`, a record field, an alias): p07c,
p27, a `List.map` alias (p05), and `parMap` (p08b). Cause:
`ArgOther` carries no obligations
([compiler/Effects.hs](../compiler/Effects.hs):456, :1885–1886).
`| pure` therefore cannot justify making `parMap` safe.

### 4. `| effect E` does not bound raw I/O

A function declared `| effect Log` may call `print` freely (p03). That
breaks the proposal's §24 property 5 ("unchecked or native operations
cannot silently bypass checked effect contracts"):

```fpr
effect Log { info : String -> Unit }.
step : Int -> Int | effect Log.
step x = _ = print "raw IO, undeclared"; x + 1.
```

### 5. Scoped values can escape

A managed resource is readable after `release` has run (p11b). An
escaped closure still uses the handler from the dead scope (p12).
Proposal §6.3 forbids both.

```fpr
coeffect Res : Int.
prov = { acquire = fn _ -> (print "acquire"; Ok 42),
         release = fn v -> (print "release {v}"; Ok Unit) }.
mk _ = with managed prov as Res in {
  fn x -> _ = print "closure reads Res after release"; x + get Res }.
main = r = mk Unit; case r of Ok f -> print "result {f 1}" | Err e -> print "err".
```

### 6. Handlers bind at the closure's creation site

Not at the nearest handler at run time, which is what proposal §10
says. In p13, OUTER handled the call even though `run` installed INNER.
That is a defensible choice, but it is undocumented and it contradicts
the proposal. Handlers also cross actor boundaries (p22).

```fpr
effect Log { info : String -> Unit }.
run f x = handle Log.info s -> print "INNER {s}" in { f x }.
main = handle Log.info s -> print "OUTER {s}" in {
  g = fn x -> _ = perform Log.info "who?"; x;
  run g 1 }.
```

### 7. Which effects can "exit" is decided across the whole program

One `exit` anywhere, including in a library, changes the lowered return
type of every `| effect E` function. A non-exiting effect in the same
`handle` block is also marked `[exiting]` (`sol --effects` on s01 marked
Log). The `$exit` twins drop `work` / `alloc` / `live` / `size` bounds
([compiler/Effects.hs](../compiler/Effects.hs):729–732). Proposal §21
says a handler must not be a route around those bounds.

### 8. `stage` inside a statement is not a publication boundary

When two stages share a Sol statement, a panic in the later one rolls
back the earlier write (s03). Natively, `stage` is just a block (p28).
Only a top-level `> stage` statement is journaled and skipped by
`--resume`, and those statements are already their own transactions.

```sol
> stage "A" { writePath "a.txt" "a" }; stage "B" { 10 / 0 }.
```

### 9. Linear coeffects are unusable in practice

The hidden argument is used exactly once. A requiring function that
never calls `get`, or two callees that both need the coeffect, both
fail, and the error names `$ce.0` (p29c).

```fpr
Tok 1 = Type (Tok Int).
consume t = case t of Tok n -> n.
coeffect Key : Tok.
a : Unit -> Int | coeffect Key.
a _ = consume (get Key).
unused : Unit -> Int | coeffect Key.
unused _ = 3.
both : Unit -> Int | coeffect Key.
both _ = a Unit + unused Unit.
```

### 10. The builtin profile skips effect errors

[compiler/Compile.hs](../compiler/Compile.hs):326,
`unless (oBuiltin opts || null effErrs)`. A `| pure` function that
performs an unhandled effect then fails later with
`unbound name: $ef_missing.Log` (p34).

### 11. A managed provider is not released on panic

p31 acquired, then divided by zero, and never printed `release`. That
is acceptable if it is documented: a panic is not controlled unwinding.

### 12. `get` is now syntax

`get Key` is a coeffect read even when `get` is a user function and
`Key` is a constructor, and the error is "unknown coeffect 'Key'"
(p37). No real uses of `get` applied to a constructor were found in
fprisc, terra-ii, newstorygame, qos or the printer dashboard.

```fpr
Key = Type (Key | Other).
get k = case k of Key -> 1 | Other -> 2.
main = print "{get Key}".
```

**Message quality.** Native effect errors use hashed names
(`parMap@2cfc2c8a`, `traverse@15ae3476`); Sol often prints `L.parMap`
and often has no file:line (p09, p19). Type errors after lowering leak
internal names: `$ce_check.Cfg` (p19), `$ce.0` (p29), "case arm: cannot
unify String with Int" for a bad `exit` value (p17),
`(+): cannot unify Int with String` for a wrongly typed handler arm
(p18), and "declared type of useCfg" for a wrong `perform` argument
type (p20). The pure, missing and unknown messages are good: they name
the callee and any helper in between.

## CI at review time

At about 1:45 AM AEDT on 3 December, while checking `d8330587`:

- `sol-native` and `archive-smoke` had passed on 03c32685, 7a740800 and
  4dec8818.
- `sol-checks` had failed on those three: compile-budget (`hello`
  allocation +10.4%, over the 10% margin) on all three, and from
  7a740800 also `trust: std/effect.fpr` was not on the safety allow-list
  in [compiler/Safety.hs](../compiler/Safety.hs).
- The runs for 53e121da, 128da464 and d8330587 were still in progress.

By the time this page was written, those later runs had also failed
`sol-checks` the same way. `11de2b87` ("Trust std/effect.fpr: add it to
the approved libraries") fixed the allow-list. The latest completed
run on that commit at 2:27 AM AEDT,
[46908708001](https://github.com/hyperswine/fprisc/actions/runs/46908708001),
still failed `sol-checks` only on compile-budget: `hello` allocated
2,494,309,408 bytes, 10.4% over baseline (peak live +12.0%). `std-live`
allocation was +9.0% (peak +28.0%, informational). `trust:std/toml.fpr`
remained a known failure. `sol-native` and `archive-smoke` passed.

## Design suggestions

- **Reconcile this work with Q3.** There are now four purity-like
  notions: `unsafe` (termination), the game-view purity list,
  `fusionSafe`, and `| pure`. Sol's `>` / `>!` and
  `Proc.later` / `afterCommit` policy also sit beside the new
  `ops.sol` FileWrite and Process effects.
- **Make raw I/O a built-in effect** (one `IO`, or a small set such as
  Console, Fs, Proc, Actor), so `| effect` actually bounds it and
  `| pure` means the empty set.
- **Put a pure / effect set on arrow types**, so `parMap` can demand
  `(a -> b | pure)`, or infer the Q3 bit and keep named effects
  opt-in.
- **Choose handler binding explicitly.** If it stays lexical, document
  that and forbid escape of closures that capture handlers or managed
  resources (for example: a lambda body that `perform`s or `get`s may
  not be returned or stored, unless the closure's type carries the
  requirement). If it should be the nearest handler at run time, change
  the lowering.
- **Lower `exit` per handler site**, not per effect across the whole
  program; or restrict `exit` to a direct (non-lambda) handler body and
  reject it otherwise.
- **Treat managed providers as linear borrows**, rather than a plain
  `get`. Hidden coeffect arguments otherwise overlap with passing a
  record, and they sit beside `Sig` / `Struct` and actors.
- **Fix `stage`:** make it a real publication boundary, or allow it
  only as a top-level statement.
- **Refuse effectful nullary definitions**, as decided on 26 November.
  An `| effect` contract now makes that detectable for declared
  effects (not for raw I/O). p23 still evaluates such a nullary on
  every reference.
- **Skip the pass when a program declares no effects, coeffects or
  `| pure`.** That should remove the compile-budget failure on `hello`.

## Breaking, so it should land before 1.0

- New keywords: `get`, `with`, `perform`, `handle`, `forward`, `exit`,
  `stage`, `managed`, and `as` / `in` in `with`; also the `| pure`
  clause.
- The return-type change for exiting effects, which alters the ABI
  program-wide.
- Whether effect sets live on function types. That affects every
  higher-order signature and should be decided together with Q3, before
  a freeze.
- The handler-binding and closure-escape rules.
- Effectful nullary definitions, which currently run on every reference
  and should be refused under the 26 November rule.
