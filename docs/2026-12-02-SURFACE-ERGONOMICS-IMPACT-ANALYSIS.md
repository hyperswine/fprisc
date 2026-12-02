# Surface Ergonomics Impact Analysis: Unary Minus, Automatic `Unit` Discard, and Bounded Range Iteration

**Date:** 2026-12-02  
**Status:** Proposal / Pre-implementation impact analysis  
**Scope:** FP-RISC & Sol frontend (`Parser.hs`, `Lexer.hs`, `Syntax.hs`, `Infer.hs`, `Infer/Operators.hs`, `Frontend/Linearity.hs`, `Frontend/Desugar.hs`, `Frontend/Desugar/Typed.hs`, `Safety.hs`, `Cost.hs`, `core/prelude.fpr`)

---

## Executive Summary

Across real FP-RISC and Sol codebases (`std/`, `sol/lib/`, and `terra-ii/src/`), three small surface-language omissions account for the majority of recurring syntactic friction:

1. **No general unary minus** (`std/` and `terra-ii/src/` each have 50+ occurrences of `0 - x` and `0.0 - x`).
2. **No bare `Unit` expression statements** (`sol/lib/` and `terra-ii/src/` require `_ = e;` for every side-effecting call).
3. **No prelude bounded-range iteration** (`terra-ii/src/` has 50+ hand-written recursive helpers carrying `| measure (n - i)` solely to run trivial `0..n` loops).

All three can be implemented **without breaking existing code, module hashes, totality proofs, or linear ownership guarantees**, provided each avoids a specific compiler trap identified below.

| Feature | Recommended Design | Parsing Risk | Semantic / Safety Risk | AST & Hash Impact | Backward Compat | Effort |
|---|---|---|---|---|---|---|
| **1. Unary minus** | Prefix `-` at arithmetic precedence + new `SUnary` operator site (resolved in `Infer/Operators.hs`); keep `negLit` in `term` | **Medium** (juxtaposition `f -1` vs `a -b`, `-2 ^ 2`, `->` guard) | **High if naive** (`0 - x` breaks `F64`/`F32`/`I32`/`I64`/`Sig`; IEEE `-0.0` needs `F64.neg`/`F32.neg`) | New `SUnary` node; existing modules unchanged | 100% compatible if `negLit` stays | Medium |
| **2. Automatic `Unit` discard** | Left-factored `block` parser + `Unit`-typed statement (`SSeq` / `SUnit`), lowered to `CLet` / `T.Sequence` | **Medium if naive** (`try exprStmt` causes $O(2^d)$ re-parsing and swallowed errors); **Low** when left-factored | **High if naive** (`PWild` silently drops `Result`; `>>` skips linearity check); **Low** when `e : Unit` is enforced | New `SStmt` variant (or `Unit`-checked `SBin ">>"`); existing modules unchanged | 100% compatible (`_ = e;` remains valid) | Low |
| **3. Bounded range iteration** | **Phase 1:** Prelude combinators (`Int.foldRange`, `Int.fold`, `Int.times`, `Int.forRange`) with verified `\| measure` + callback specialization. **Phase 2 (optional):** dedicated `for` syntax only if `Precond.hs` needs `lo <= i < hi` | **Zero** (Phase 1) / **Medium** (Phase 2: new keywords) | **Zero** (Phase 1: linear accumulators & `Cost.hs` already work; linear captures remain safely rejected) | Zero (Phase 1) | 100% compatible | Very Low (Phase 1) |

---

## 1. General Unary Minus (`-e`)

### 1.1 Current State & Corpus Evidence

`V1-SEMANTICS.md §1` specifies: *"A `-` directly before a digit makes a negative literal; there is no unary minus, so `3 -1` applies `3` to `-1`."*

In `compiler/Frontend/Parser.hs:176-184`, `negLit` runs inside `term`:
- Matches `char '-'` immediately followed (no whitespace) by `floatLit` or `integerN True`.
- Negates `SInt` directly, or flips the IEEE sign bit (`xor 0x80000000`) inside `f64frombits`/`f32frombits`.
- `integerN True` (`Lexer.hs`) permits magnitude up to $2^{62}$ (`-4611686018427387904`), whereas unsigned `integerN False` caps at $2^{62} - 1$.

Because `-x`, `-(a + b)`, and `-v.x` are parse errors, the corpus is littered with `0 -` and `0.0 -` workarounds:
- `std/math.fpr:14,116,145`: `abs n | n < 0 = 0 - n.`, `absF x | x < 0.0 = 0.0 - x.`
- `std/geom.fpr:68`: `neg v = { x = 0.0 - v.x, y = 0.0 - v.y }.`
- `std/string.fpr:283,292`: `if neg then v else 0 - v`, `min63 = 0 - (2 ^ 62)`
- `std/wire.fpr:79,218`, `std/toml.fpr:301`, `std/mvu.fpr:283`, and 50+ sites in `terra-ii/src/`.

### 1.2 Parsing Impact & Ambiguities

The core parsing hazard is **juxtaposition function application** (`appLayer` at precedence 12 in `Parser.hs`):

1. **Do NOT put general unary `-` inside `term`.**  
   If unary `-` lived in `term` alongside `negLit`, then `a -b` would parse as `SApp a (neg b)` instead of binary subtraction `a - b`, and `f - x` vs `f -x` would be whitespace-sensitive everywhere (not just for literals).

2. **Recommended precedence: arithmetic unary layer (between `+`/`-` at level 7 and `*`/`/` at level 8, or just below `^` at level 9).**  
   In standard ML/Haskell precedence:
   - `-f x` parses as `-(f x)` (unary `-` is looser than `appLayer`).
   - `-(a + b)`, `1 + -x`, `[-x, -y]`, `{ x = -v.x, y = -v.y }` all work naturally.
   - `a - b` and `a -b` both parse as binary subtraction `SBin "-" a b`.
   - In function-argument position, `-x` requires parentheses: `f (-x)` (same as `f (a + b)`).
   - Guard with `char '-' <* notFollowedBy (char '>')` so `->` in lambdas and case arms is never consumed.

3. **Interaction with existing `negLit` (`f -1`, `minInt`, `-2 ^ 2`):**
   - **Backward compatibility:** Existing code relies on `f -1` parsing as `SApp f (SInt (-1))` and on `minInt = -4611686018427387904` (which overflows `integerN False` if parsed as unary `-` applied to unsigned `4611686018427387904`).
   - **Keep `negLit` in `term`** so `f -1`, `[-1, -2]`, and `-4611686018427387904` remain 100% compatible and continue to produce identical `SInt (-n)` / `f64frombits` AST nodes (preserving existing module hashes).
   - **Known edge case to document:** Keeping `negLit` in `term` means `-2 ^ 2` parses as `(-2) ^ 2 = 4`, whereas `-x ^ 2` parses as `-(x ^ 2)` if unary `-` sits below `^`. Either place unary `-` at level 8.5 (tighter than `*`/`/`, looser than `^`) and document `-2 ^ 2` as a negative literal, OR place unary `-` above `^` (so `-x ^ 2 == (-x) ^ 2` matches `-2 ^ 2`). Placing unary `-` looser than `^` (standard math) with a note on negative literals is the cleanest trade-off.
   - **Patterns (`patAtom`, `Parser.hs:312`):** Currently `PInt <$> integer` does not accept negative literals. Negative literal patterns (`case x of -1 -> ...`) are an orthogonal, optional 2-line parser addition (`negIntLit`) with no ambiguity since patterns have no subtraction operator.

### 1.3 Semantic & Type-System Impact (Critical Findings)

1. **Trap: Desugaring `-e` to `SBin "-" (SInt 0) e` in the parser FAILS on non-`Int` types.**  
   In `Infer.hs:255`, `SInt 0` has monomorphic type `tInt` (FP-RISC has no polymorphic numeric literals). In `Infer.hs:537-538`, `inferBin` unifies both operands of `"-"` with the same type variable `t`. Therefore `0 - e` forces `e : Int`, which would break:
   - `F64` (`-v.x` in `std/geom.fpr`, `terra-ii/src/`)
   - `F32`
   - `I32`, `I64`
   - `Sig` carriers (`s : Arith`)
   - User-defined numeric structs (`Vec2`, `Complex`, `Money`)

2. **Trap: `0.0 - x` is NOT IEEE-754 negation for floats.**  
   Under IEEE-754, `0.0 - (+0.0)` produces `+0.0`, whereas true unary negation flips the sign bit (`-0.0`). `negLit` already preserves IEEE `-0.0` via `xor 0x80000000`.

3. **Clean Resolution via `Infer/Operators.hs`:**
   - Add `SUnary Name SExpr` to `Frontend/Syntax.hs` (or `SUnary "-"`).
   - In `Infer.hs`, `SUnary "-" e` allocates an operator site via `newOperatorSite ctx "neg" te` (and adds it to `iPendingNumeric` so unconstrained `-x` defaults to `Int`, matching `+`/`-`/`*`/`/`).
   - In `Infer/Operators.hs`, resolve `"neg"` by zonked operand type:
     - `TC "Int"` → `OpPrim "neg"` (or `0 - x`; note `"neg"` is **already** priced in `Cost.hs:374`!)
     - `TC "I32"` → `OpPrim "I32.neg"` (**already exists** in `Infer/Builtins.hs:297` and `Cost.hs:375`)
     - `TC "I64"` → `OpPrim "I64.neg"` (**already exists** in `Infer/Builtins.hs:344` and `Cost.hs:376`)
     - `TC "F64"` → `OpPrim "F64.neg"` (**new prim needed** in builtins, bytecode/native codegen, and `Cost.hs`)
     - `TC "F32"` → `OpPrim "F32.neg"` (**new prim needed** in builtins, bytecode/native codegen, and `Cost.hs`)
     - `TV v` (sig carrier) → `OpProj pn "neg"` (if the `Sig` defines `neg`)
     - Concrete user type `T` → `OpGlobal g` via `namedOpTargets env tn "neg"` (so `std/geom.fpr`'s `Geom.neg` works automatically!)
     - Unconstrained `TV v` → default to `tInt`.

4. **Other Compiler Passes:**
   - **Linearity (`Frontend/Linearity.hs`):** `SUnary _ e` delegates to `go env e` and returns `LU` (same as `SBin`), or checks `headShape` if resolved to a user `T.neg`.
   - **Safety (`Safety.hs`):** `linE` for `| measure` expressions should handle `SUnary "-" e` by negating the linear map `M.map negate cs` and constant `-k`.
   - **Cost (`Cost.hs`):** Add `F64.neg`/`F32.neg` to `primCostOf` as `unit` (`(CN 1, CN 0)`), and handle `CApp (CVar "neg") a` in `symOf` and `SUnary "-" e` in `toCost`.
   - **Typed Core (`Frontend/Desugar/Typed.hs`):** Add `UnaryCall` / `Call1` in `PNode` mirroring `Call2`.
   - **Module Hashing:** Existing modules that do not use unary `-` keep identical ASTs and identical FNV-1a hashes.

---

## 2. Automatic `Unit` Discard (`e;` in `block`)

### 2.1 Current State & Corpus Evidence

`V1-SEMANTICS.md §3` states: *"A bare `e;` is a parse error; write `_ = e;`."*

In `Parser.hs:833-853`:
```haskell
block = do
  stmts <- many (try stmt)
  let stmts' = localClauses stmts
  e <- expr
  pure (if null stmts' then e else SBlock stmts' e)
```
where `stmt = try nameStmt <|> patStmt`.

This forces `_ =` on every side-effecting statement in Sol scripts and linear-cleanup blocks:
- `sol/lib/project.sol`: 8 `_ = ...;` lines in a 49-line file (`_ = print ...;`, `_ = check ...;`, `_ = need (Stream.closeWrite w2);`, `_ = need (Env.set ...);`).
- `terra-ii/src/cards.fpr:140`: `shuf seed acc v n | n <= 0 = _ = Vec.free v; acc.`

### 2.2 Parsing Impact (Critical Backtracking Hazard)

1. **Trap: Do NOT add `exprStmt = expr <* symbol ";"` inside `many (try stmt)`.**  
   Because `block` parses `many (try stmt)` followed by `expr`, every block's final expression `e` has no trailing `;`:
   - `try exprStmt` would parse the entire final expression `e`, fail at missing `;`, backtrack, and then `block` would parse `e` a second time.
   - In nested blocks (`if` inside `case` inside `fn`), this causes **$O(2^d)$ exponential re-parsing**.
   - Worse, any real syntax error *inside* an `exprStmt` behind `try` gets swallowed and misreported at the wrong token (the same class of bug already noted in `Parser.hs:256`).

2. **Clean Solution: Left-Factored `block` Loop (Zero Backtracking on `expr`).**  
   Replace `many (try stmt)` + `expr` with a recursive loop `blockItems`:
   - First try `try nameStmt` (commits once `=` or `|` is seen) and `try patStmt` (commits once `=` is seen). Both require `;` and recurse into `blockItems`.
   - Otherwise, parse `e <- expr` **once**.
   - Check `optional (symbol ";")`:
     - `Nothing` → `e` is the final expression of the block; return `([], e)`.
     - `Just _` → `e` is a bare expression statement (`SDiscard e`); recurse to parse the remaining items and final expression!
   - **Why `try patStmt` does not cause exponential backtracking:** Patterns (`patStmt`) are small, non-recursive in expressions, and fail immediately at the first non-pattern token or when `=` is absent (`=` never appears as an operator in `expr`, where equality is `==`).
   - **Trailing semicolon rule:** Keep requiring a final expression after `;` (consistent with `V1-SEMANTICS.md §3`: `e;` followed immediately by `.`, `)`, `else`, or `|` remains a parse error, avoiding silent `Unit` return when a user forgets the final expression).

### 2.3 Semantic, Type & Linearity Impact (Critical Findings)

1. **Enforce `e : Unit` — do NOT desugar `e;` to wildcard `_ = e;`.**
   - Desugaring `e;` to `SBindPat PWild e` would silently swallow ignored `Result` values (`Fs.write ...;`), dropped `Int`/`Bool` expressions, and typos like `x + 1;`.
   - Enforcing `e : Unit` catches every ignored `Result` and non-`Unit` value at compile time, while allowing explicit `_ = e;` whenever the user intentionally wants to ignore a non-linear return value.
   - **Audit against `sol/lib/project.sol`:**
     - `print ...`, `check ...`, `setup ...`, `writeBytesNow ...`, `writeText ...`, `report ...`, `need (Stream.closeRead r2)`, `need (Stream.closeWrite w2)`, `need (Fs.copyPublishNow ...)`, `need (Env.set ...)`, and `Vec.free v` **all return `Unit`** and immediately shed `_ =`.
     - `command argv` (`String`) and `live argv` (`Int`) still require `_ =` (which is desirable — silently discarding subprocess output or exit codes is a common scripting bug).

2. **Trap 1: Do NOT desugar `e;` to `SBindPat (PCon "Unit" []) e` in `Desugar.hs`.**  
   In `Frontend/Desugar.hs:329`, `matchPat` on `PCon "Unit" []` emits:
   ```haskell
   CIf (CTagEq 0 0 scrut) ok (CErr "let pattern: no match...")
   ```
   That would emit a redundant runtime tag check and failure branch on every bare statement!

3. **Trap 2: Do NOT blindly desugar `e;` to `SBin ">>" e rest` without type and linearity checks.**  
   - In `Infer.hs:480`, `SBin ">>" a b` does `(_, a') <- inferE ctx a` — it does **not** constrain `a : Unit`!
   - Even more critically, in `Frontend/Linearity.hs:465`:
     ```haskell
     SBin ">>" a b ->
       let (e1, c1, _) = go env a; (e2, c2, s2) = go env b
        in (e1 ++ e2, plus c1 c2, s2)
     ```
     `>>` does **not** call `demandOwnership` on `a`'s result shape! (Worth fixing as a separate small hardening pass too.)

4. **Clean Representation & Lowering:**
   - Add `SUnit SExpr` (or `SExprStmt SExpr`) to `SStmt` in `Frontend/Syntax.hs`.
   - **`Infer.hs`:** `unify "statement" te tUnit` (rejecting non-`Unit` results and, by type, any linear value).
   - **`Frontend/Linearity.hs`:** Evaluate `go env rhs`, run `demandOwnership sh "statement discards a linear value"` as defense-in-depth, and add counts `plus c1 c2`.
   - **`Frontend/Desugar.hs`:** Lower directly to `CLet u rhs' rest'` (zero runtime tag check, identical to `>>`).
   - **`Frontend/Desugar/Typed.hs`:** Lower directly to `T.Sequence (lower rhs) (lower body)` (which already exists at line 477!).
   - **Other AST passes (`Safety`, `Normalize`, `Paths`, `Traverse`, `Struct`, `ListRewrites`, `KeyedListFold`, `OwnedMapFold`):** Each has a ~1-line `SUnit rhs` case alongside `SBindPat`.

---

## 3. Built-in Bounded Range Iteration

### 3.1 Current State & Corpus Evidence

`Safety.hs` enforces termination on every recursive SCC (and every local recursive binding via `cgLocalRec`), requiring either a verified `| measure e` or `unsafe`. Because `core/prelude.fpr` has no integer-range fold or loop combinator, application code writes dozens of boilerplate recursive helpers:
- `terra-ii/src/` has 50+ functions with `| measure (n - i)` or `| measure (count - idx)` that exist solely to iterate `i` from `0` to `n - 1`.

Interestingly, `std/list.fpr:22-83` **already implements** `List.range`, `List.foldRange`, `List.mapRange`, `List.mapRangeForward`, `List.buildRange`, and `List.lengthRange` with verified `| measure (b - a)` (and the compiler already fuses `fold f z (range a b)` into `foldRange`). However:
1. It requires `L = use "std/list"` instead of living in `core/prelude.fpr` under `Int.*`.
2. `List.foldRange` is **inclusive** `[a, b]` (awkward for `0..n-1` indexing, where `n == 0` requires `foldRange f z 0 (n - 1)`), whereas most loops want **half-open** `[lo, hi)` (`i < hi`) or `0..n-1`.

### 3.2 Option A: Prelude Combinators (`Int.foldRange`, `Int.fold`, `Int.times`, `Int.forRange`)

Add verified, total combinators directly to `core/prelude.fpr` (using half-open `[lo, hi)` bounds):

```
Int.foldRange : (b -> Int -> b) -> b -> Int -> Int -> b .
# folds i = lo, lo + 1, ..., hi - 1 (no-op if lo >= hi)

Int.fold : (b -> Int -> b) -> b -> Int -> b .
# Int.fold f z n == Int.foldRange f z 0 n

Int.times : Int -> (b -> b) -> b -> b .
# applies f n times to z (no-op if n <= 0)

Int.forRange : Int -> Int -> (Int -> Unit) -> Unit .
# side-effecting half-open loop (pairs cleanly with automatic Unit discard)
```

#### Compiler Pass Audit for Option A

1. **Parsing & Module Hashing:** **Zero changes.** No new keywords, grammar rules, or AST nodes; zero hash impact on existing modules.
2. **Safety / Totality (`Safety.hs`):** **Works out of the box.** The internal helper `intFoldRangeGo : (b -> Int -> b) -> b -> (i : Int) -> (hi : Int | measure (hi - i)) -> b` passes `measureCheckCG` cleanly (`hi - (i + 1) = (hi - i) - 1`, floor `hi - i >= 1` on the `i < hi` branch). Callers need zero `| measure` annotations.
3. **Linearity (`Frontend/Linearity.hs`):**
   - **Linear accumulators WORK today:** In `intFoldRangeGo f z i hi = if i < hi then intFoldRangeGo f (f z i) (i + 1) hi else z`, `z` is consumed exactly once on each branch, so `b` is **not** added to `liUnres`. Threading a `Vector`, `MutMap`, or owned record through `z` typechecks and passes `checkLinearity` without any compiler changes!
   - **Linear captures in `f` are safely rejected:** Because `f` is invoked repeatedly, `fnVarInfo` (`Linearity.hs:597`) rejects any lambda capturing a linear value from the outer scope — which is the **only sound behavior** (consuming an outer linear value on iteration 0 would leave it dead on iteration 1).
4. **Resource Bounds / WCET (`Cost.hs`):** **Works out of the box.** Because `f` is a stable parameter forwarded unchanged on every recursive edge (`stableArgs` in `Cost.hs:646`), `Cost.hs` automatically derives:
   $$\text{work} \le (\max(0, \text{hi} - \text{lo}) + 1) \cdot (\text{work}(f) + c)$$
   with exact parametric substitution at every call site!
5. **Runtime Performance (Closure Allocation):**
   - If left unspecialized, passing `fn acc i -> ...` allocates a closure on entry and performs an indirect call per iteration.
   - Ensuring `Core.Typed.Specialize` (or a small loop-combinator specialization rule) specializes `Int.foldRange`/`Int.fold`/`Int.times` when `f` is a known lambda eliminates the closure allocation and turns the loop into a direct TCO jump — matching hand-written recursive loops.
6. **Limitation — Preconditions (`Precond.hs`):**  
   Inside `fn acc i -> Vec.get i v`, `Precond.hs` does not currently know `lo <= i < hi` because FP-RISC's precondition syntax does not propagate refined parameter predicates through higher-order callback types. Callers indexing a `Vector` inside `Int.foldRange` still rely on `Vec.get`'s normal bounds check (or an explicit guard) unless bounds propagation is added later.

### 3.3 Option B: Dedicated Surface Syntax (`for i in lo..hi with acc = init -> body`)

- **Pros:**
  - Lowers directly to a local tail-recursive loop with a compiler-synthesized measure `hi - i`, guaranteeing zero closure allocation even without specialization.
  - Exposes `lo <= i < hi` directly in the loop body's branch condition, enabling `Precond.hs` bounds-check elimination on `Vec.get i v`.
- **Cons:**
  - **Does NOT solve linear captures:** A loop body still cannot consume an outer linear value; linear state must still be threaded through `acc` (identical to Option A).
  - **Grammar & AST cost:** Introduces new keywords (`for`, `in`, and `..` range syntax — while `for`/`in` have 0 collisions in `core/prelude.fpr` and `std/list.fpr`, they must be audited across `std/*.fpr`, `sol/`, and `terra-ii/`), adds a new `SExpr` constructor, and requires updating all ~12 AST passes (`Infer`, `Linearity`, `Safety`, `Desugar`, `Desugar/Typed`, `Normalize`, `Paths`, `Traverse`, `Struct`, `ListRewrites`, `KeyedListFold`, `OwnedMapFold`).
  - Expands the intentionally minimal v1.0 surface grammar (`V1-SEMANTICS.md`).

### 3.4 Recommendation for Feature 3

Ship **Option A** (prelude `Int.foldRange`, `Int.fold`, `Int.times`, `Int.forRange` + callback specialization) first. It eliminates ~90% of `| measure` boilerplate with zero grammar/AST/safety/cost risk. Revisit **Option B** only if `Precond.hs` bounds-check elimination inside indexed range loops becomes a measured requirement.

---

## 4. Cross-Feature Interactions & Rollout Order

The three features compose cleanly without negative interactions:
- **Feature 2 + Feature 3:** `Int.forRange 0 n (fn i -> print "{i}";)` combines bare `Unit` statements with prelude range iteration cleanly in Sol and FP-RISC.
- **Feature 1 + Feature 3:** Negative range bounds like `Int.foldRange f z (-n) n` work naturally once unary minus exists.
- **Feature 1 + Feature 2:** No interaction; `-e;` is rejected by the `e : Unit` check (catching accidental dead arithmetic statements).

### Recommended Implementation Order

1. **Prelude Bounded Range Iteration (Option A)** — smallest blast radius (pure `core/prelude.fpr` + tests + verify `Core.Typed.Specialize` inlines the callback). Zero compiler risk.
2. **Automatic `Unit` Discard** — small, localized change (left-factored `block` in `Parser.hs`, `SUnit` in `Syntax.hs`, `unify ... tUnit` in `Infer.hs`, `demandOwnership` in `Linearity.hs`, `CLet`/`T.Sequence` in `Desugar`/`Desugar.Typed`, plus hardening `SBin ">>"` in `Linearity.hs`).
3. **General Unary Minus** — largest touch surface (arithmetic unary layer in `Parser.hs` keeping `negLit`, `SUnary` in `Syntax.hs`, `"neg"` site resolution in `Infer.hs`/`Infer/Operators.hs`, new `F64.neg`/`F32.neg` prims across runtime/backends, `Safety.hs` `linE`, `Cost.hs` `symOf`/`toCost`).
