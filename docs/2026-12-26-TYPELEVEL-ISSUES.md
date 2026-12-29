# Refine, preconditions, measures and WCET: issues found

Kind: review, no code changed. Written against fprisc `main` at `89015ed5`
(26 December 2026), which was still `origin/main` when this page was written.
It records what was found when Refine, preconditions, measures and WCET were
checked on 26 December 2026, and tells intended limits from gaps.

## 1. Scope and method

The question was whether the type-level features (Refine, preconditions and
measures) and WCET work properly on current `main`.

What was done:

- **Built** `fpr` (reported as `fpr 0.25.0-dev`) from `89015ed5` on x86-64 Linux.
- **Compiled and ran** small probe programs for each feature, with
  `fpr compile`, `fpr build`, `fpr check` and `fpr run`. The per-obligation
  notes were turned on with `FPR_PRECOND_NOTES=1`, and `fpr check` lists the
  run-time checks a file's own code gets.
- **Read** the cost report of `fpr build --cost`, with and without a
  `.fprt` manifest (`--manifest=`), and the cycle bounds of
  `fpr wcet --target-manifest=tests/wcet/manifests/rv32imac-54mhz.json`.
- **Ran** the repo's own checks `builtin-preconds`, `sol-preconds`, `cost`,
  `cost-prices`, `cost-verdicts`, `wcet` and `kernel-costs`
  (`sol tests/run.sol --only NAME`). All seven passed.

Every probe quoted below was run again while this page was written.

Not checked:

- The hardware board WCET test, `tests/wcet/board.sol`, which builds the hdl
  board model with yosys and is run by hand.
- The nightly assurance suite.

## 2. Summary

- **Refine** works as a parameter type, a result type and a constructor field.
  Two things are gaps: a direct `""` or `[]` argument is not decided
  statically, although the same literal bound to a name is (§3.3), and a
  postcondition fact is lost when a call's result goes straight into a
  constructor (§3.4). `Pos.check`/`Pos.must`, refined record fields and nested
  refinements such as `List Pos` are refused or missing as decided or planned,
  not as regressions (§3.2).
- **Preconditions** work, including through higher-order calls. The one
  remaining gap is documented: in `profile builtin`, an index that is not
  proved in range keeps its run-time guard instead of being refused (§4).
- **Measures** behaved as documented. No measure issue was found (§5).
- **WCET** is sounder than it was: unbounded `Int` arithmetic is no longer
  `PROVEN`, and placeholder manifests are labelled estimates. `print`,
  `sendFrozen`, `==` on lists and persistent `Map.insert` are still opaque,
  and Sol does not check WCET bounds (§6).

## 3. Refine

### 3.1 What works

```
Pos = Refine (n : Int | n > 0).
Nat = Refine (n : Int | n >= 0).
BoxedPos = Type (BoxPos Pos | NoPos).

inc : Nat -> Pos.
inc n = n + 1.
```

A literal that is statically invalid is refused, as a parameter, a result and
a constructor field:

| Program | Output |
|---|---|
| `usePos : Pos -> Int`, `main = print (usePos 0).` | `usePos requires (n > 0, given 0), which is false here` |
| `bad : Int -> Pos.`, `bad _ = 0.` | `the result type ensures (result > 0), which is false at this return` |
| `case BoxPos (-3) of ...` | `BoxPos requires (n > 0, given -3), which is false here` |

A value that is not known until run time is checked at run time, and the
failure names the obligation. With `n = parseInt s` read from the arguments:

```
precondition violated: usePos requires (n > 0), got n=-3 (in main)
postcondition violated: mkRes ensures result > 0, got result=-3
precondition violated: BoxPos requires (n > 0), got n=-3 (in main)
```

Each of those runs exits 1; the same program given 3 prints its result.

It also works for `I32`: `f (I32.truncN (-5))` is refused with
`f requires (n > 0, given -5), which is false here`, and a value passed through
an `I32 -> I32` function gets a run-time check that panics with
`f requires (n > 0), got n=-5 (in g)`.

`F64` predicates are refused as outside the decidable fragment:
`Refine (x : F64 | x > 0.0)` gives
`precondition on f (x): outside the decidable fragment: x > <pred>`.

### 3.2 Intended limits, not regressions

- **`Pos.check` and `Pos.must` are not in scope.** `Pos.check 5` gives
  `I can't find 'Pos.check' in scope`, and `Pos.must 5` gives
  `I can't find 'Pos.must' in scope`. The
  [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) moved generated
  `Pos.check`/`Pos.must` to 1.x, and
  [Shape/Refine S2](2026-12-09-SHAPE-REFINE-S2.md) lists them as still to do.
  This is a deferred feature.
- **A refined record field is refused, as decided for 1.0.**
  `R = Record { x : Pos }.` gives:

  ```
  the refined type Pos is used in field x of the record R: a record field cannot be refined in 1.0 (a record is structural, so nothing marks which records carry the predicate); use a constructor field instead, e.g. `R = Type (R Pos)`, which is checked where it is built
  ```

  [Refined constructor fields](2026-12-09-REFINED-FIELDS.md) records that
  record fields stay refused in 1.0.
- **A nested refinement is refused.** `f : List Pos -> Int.` gives:

  ```
  the refined type Pos is used inside a parameter type of f: a refined type can only be a parameter's, a result's or a constructor field's type (nothing checks it there)
  ```

  [Declaration formers and refinements](2026-12-05-DECLARATION-FORMERS-AND-REFINEMENTS.md)
  §11.4 puts refined type arguments such as `List Pos` in later work.

### 3.3 A direct `""` or `[]` argument is not decided statically

```
NonEmpty = Refine (s : String | len s > 0).
firstChar : NonEmpty -> Int.
firstChar s = String.at s 0.
main = print (firstChar "").
```

This compiles. `fpr check` reports
`fpr check: refine_string_bad.fpr: 1 run-time precondition check`, and the
notes say `main -> firstChar requires (len s > 0): runtime check inserted`.
Running it panics:

```
precondition violated: firstChar requires (len s > 0), got s= (in main)
```

The same happens for lists: `hd []` with `hd : NonEmptyList -> Int` and
`NonEmptyList = Refine (xs : List Int | len xs > 0)` compiles with one
run-time check and panics with
`hd requires (len xs > 0), got xs=[] (in main)`. A direct literal also keeps
the check in a constructor field: `BoxS ""` and `BoxL []` each get
`runtime check inserted`.

Binding the same literal first is decided statically:

```
main = s = ""; print (firstChar s).
```

```
in main: firstChar requires (len s > 0, given s), which is false here
```

and `xs = []; print (hd xs).` is refused with
`hd requires (len xs > 0, given xs), which is false here`. A bound valid
literal is proved: `s = "hi"; print (firstChar s).` gives
`main -> firstChar requires (len s > 0): discharged statically`.

The direct literal is not decided either way. `firstChar "hi"` and
`hd [10, 20]` also compile with the run-time check inserted
(`1 run-time precondition check`), although both are valid. So a direct
string or list literal argument gets a run-time check whatever its length,
while the same literal under a name is proved or refused. An `Int` literal
argument is decided statically (`usePos 0` above). This is an inconsistency
between the two spellings.

### 3.4 An unbound nested call loses a postcondition fact

```
main = print (unwrapBox (BoxPos (inc 5))).
```

compiles with `main -> BoxPos requires (n > 0): runtime check inserted`
(`fpr check`: `1 run-time precondition check`), although `inc` promises
`Pos` as its result and `inc ensures (result > 0)` is
`discharged statically`. Binding the result first proves it:

```
main = k = inc 5; case BoxPos k of BoxPos p -> print p | NoPos -> print 0.
```

gives `main -> BoxPos requires (k > 0): discharged statically`, with no
run-time check. Both programs run and print their result (12 and 6). The
check is redundant rather than wrong, but the fact from the callee's result
type is not used at the nested call.

## 4. Preconditions

Preconditions mostly work. In one program, `caller -> need requires (x > 0)`,
`guarded -> need requires (x > 0)` (after `if x > 0`),
`shortc -> (/) requires (x != 0)` (in `x != 0 and 100 / x > 5`) and
`main -> caller requires (5 > 1)` are all `discharged statically`, and the
summary reads `20 obligations: 15 discharged, 0 runtime-checked, 5 builtin traps`.

An unknown precondition is checked at run time, including through a
higher-order call. `apply : (Int -> Int) -> Int -> Int`, `apply f x = f x`,
called as `apply need (parseInt s)`, gets
`main -> need requires (n > 0): runtime check inserted`. Given 3 it prints 6;
given -3 it panics with
`precondition violated: need requires (n > 0), got n=-3 (in higher-order call)`.

In Sol, `need 0` is refused (`need requires (n > 0, given 0), which is false here`),
and `wrap (-2)` through an untyped `wrap` panics with
`SOL PANIC: precondition violated: need requires (n > 0), got n=-2 (in wrap)`.

Two things that were gaps before now hold:

- **In `profile builtin`, an unproved precondition is refused** (rule 3,
  landed 24 December; [Builtin code proves its preconditions](2026-12-24-PROVED-PRECONDITIONS.md)).
  `wrap x = need x` with `need : (n : Int | n > 0) -> Int` gives:

  ```
  in wrap: need requires (n > 0), which is not proved here (profile builtin has no run-time check: guard the call, or state it as a precondition of wrap)
  ```

- **The precondition summary prints to stderr.** `fpr compile` writes
  `precond: 20 obligations: ...` on stderr. `fpr build` did not print it.

**Remaining documented gap: indexes in `profile builtin`.**

```
profile builtin.
at : String -> Int -> Int.
at s i = String.at s i.
main = at "abc" 1.
```

Compiled with `fpr compile --system=bare-metal`, this is accepted (exit 0),
and the generated code calls `fpr_g_charAt_call2`, so the index keeps its
run-time guard instead of being refused. The same page documents this: "An
index into a list, a String or a vector keeps its run-time guard in Builtin
too." A statically out-of-bounds index is refused: `String.at s 5` on
`"abc"` gives `String.at requires (i >= 0 and i < 3, given 5), which is false here`.

## 5. Measures

Measures behaved as documented, and no measure issue was found.

| Program | Result |
|---|---|
| `countdown`, `measure n`, recurses on `n - 1` | accepted |
| `lenL`, `measure xs` on a list, recurses on the tail | accepted |
| `sumRange lo hi`, `measure (hi - lo)` | accepted |
| mutual `evenM`/`oddM`, both with `measure n` | accepted |
| recurses on `n + 1` | `the measure does not decrease at the call to bad (delta 1, need <= -1)` |
| recurses on `n` | `the measure does not decrease at the call to bad (delta 0, need <= -1)` |
| stops only on `n == 0`, recurses on `n - 1` | `the measure decreases at the call to bad but its FLOOR (measure >= 0) is not derivable from the guards` |
| mutual, `oddM` declares no measure | `measure declared but the recursion is MUTUAL with oddM, which declares no measure -- every function in the cycle needs one` |
| `halve`, recurses on `n / 2` | `the call to halve has arguments outside the linear fragment and is not a structural descent -- the measure cannot be verified` |
| recursive, no measure and no `unsafe` | `loop is unsafe (recursive) but has no explicit \`loop : unsafe ...\` signature` |

Measures work together with preconditions and Refine: `sumTo` with
`n >= 0 and measure n` is accepted for `sumTo 5`, and with
`n : Nat` (`Nat = Refine (n : Int | n >= 0)`) the call `sumTo (-1)` is
refused with `sumTo requires (n >= 0, given -1), which is false here`. In Sol,
a measure that grows is refused with the same message as natively.

The `n / 2` refusal matches the documented linear fragment.

## 6. WCET

### 6.1 What holds now

**Unbounded `Int` arithmetic is no longer `PROVEN`.** `fpr build --cost` on

```
fact : (n : Int | measure n) -> Int -> Int | work fact <= 6 * max 0 n + 6 .
fact n acc = if n <= 0 then acc else fact (n - 1) (acc * n).
```

reports:

```
fact: declared work <= 6·max(0, n) + 6   derived 6·(max(0, n) + 1)   CONDITIONAL (holds while every Int stays small; unbounded Int: fact *, fact -)
```

The bounded version, `sumSmall` with `n` in 0..100 and `acc` in 0..100000,
reports `PROVEN`.

**Placeholder manifests are labelled estimates.** With a manifest whose
`ns_per_op 1.5` is a placeholder and budgets `budget addOk 100ns` and
`budget addOver 1ns`:

```
target test-host: compiler fpr, runtime posix, x86-64; 1.5 ns/op, a placeholder: times are estimates
  addOk     work 1 ops → 1.5 ns   ESTIMATE (placeholder ns_per_op) within budget 100 ns
  addOver   work 3 ops → 4.5 ns   OVER budget 1 ns
```

The build is refused with `addOver: work 3 ops → 4.5 ns   OVER budget 1 ns`.
A budget without a unit is refused by the manifest reader:
`cost_manifest.fprt:6: not a duration: 100 (write 5ms, 250us, 800ns, 1s)`.

**RV32 cycle bounds.** `fpr wcet` on `wcet_rv32_probe2.fpr`
(`profile builtin`) with `tests/wcet/manifests/rv32imac-54mhz.json`:

```
boundedAdd    bounded      <= 212 cycles, 3926 ns
                           for arguments its precondition allows
collatz       UNBOUNDED    the loop at 0x80002a4e in fpr_fn_collatz has no verified measure
sumSmall      bounded      <= 13506 cycles, 250111.2 ns
                           loop: at most 50 turns, from measure n <= 50
                           for arguments its precondition allows
unboundedAdd  conditional  <= 341 cycles, 6314.9 ns  [if small-ints]
```

`boundedAdd` takes refined `Small` arguments (0..100). `collatz` is
`unsafe` and has no verified measure. The exit status is 4.

### 6.2 Still open

- **Some operations are still opaque (`ω`).** In `fpr build --cost`:
  - `doPrint x = print x`: `work <= ω(print) + 1`, `opaque: print`.
  - `eqL a b = a == b` on `List Int`: `work <= ω(== on List)`, `opaque: == on List`.
  - `doSend p x = sendFrozen p x` with `p : Actor Int`:
    `work <= ω(sendFrozen) + 1`, `opaque: sendFrozen`. Plain `send` is
    opaque too (`ω(send)`).
  - `mIns m k v = M.insert k v m` on `std/map`: the bound is built from
    `ω(?)` and `ω(varying-recursive-parameter:...)`, `opaque: ?, varying-recursive-parameter:...`.

  `Vector.len`, `Vector.get` and `Vector.set` (`work <= 1`, `1` and
  `len v + 1`), `Bytes.len` (`work <= 6`) and string concatenation
  (`len a + len b + 2`) are priced.
- **Sol does not check WCET bounds.** A Sol script declaring
  `f : (n : Int | n >= 0 and n <= 10) -> Int | work f <= 1 .` with
  `f n = n + n + n + n.` runs, prints `12`, exits 0 and warns:

  ```
  warning: bounds not checked by Sol: f (work); compile natively to check them (fpr check on a .fpr file)
  ```

- **Machine cycle WCET is narrow.** `fpr wcet` compiles the program for RV32
  in the builtin profile, and by default judges the functions whose parameters
  and result are `Int`, `Bool` or `Unit`
  ([fpr wcet](2026-12-12-FPR-WCET.md)).

### 6.3 Not tested

- The hardware board WCET test, `tests/wcet/board.sol`.
- `kernel-costs` did not run in the earlier check only because `sol` was not
  on `PATH`. With the `fpr` built from `89015ed5` available as `sol`, it
  passed: `kernel-costs: 19 loops on 4 machines, ... PASS`.

## Review comment, 27 December 2026

Sections 3.3 and 3.4 describe actionable differences between equivalent expressions. Tests should check both the verdict and retention of the producer’s result check when its promise requires runtime enforcement. The documented limits on measures and Sol WCET have separate contracts.

The local checker now uses literal length and saturated-call result facts when settling contracted arguments. The Preconditions suite covers direct empty and nonempty strings and lists, a nested call in a constructor, and a locally shadowed producer. The Sol precondition integration suite passed with the rebuilt compiler.

The mini reproduced the original kernel-cost pass at `89015ed5`. At `15eb1ce0`, cheaper RV32 pair and record loops left fewer recycled slots for the loops measured after them. Running each loop in a fresh actor gave the same heap readings for `piped`, `built` and `word32` on both compilers. Reversing the two workload groups preserved all 19 RV32 heap readings. The updated table uses isolated measurements and checks the pair and record loops against the plain sum on RV32 as well as RV64.
