# FP-RISC optimizations relied on: check of the zero-cost gaps

Kind: review, no code changed. Written against fprisc `main` at `faf57c9b`
(26 December 2026), which was still `origin/main` when this page was written.
It records a check, made on 26 December 2026, of whether FP-RISC still fails
to perform certain optimizations that are relied on.

## 1. Question, scope and method

The question was whether FP-RISC is still failing to perform certain
optimizations we rely on. "Certain optimizations we rely on" was taken to mean
the gaps G1 to G10 of the 23 November 2026 zero-overhead audit
([zero-overhead abstraction audit](perf/2026-11-23-ZERO-COST-AUDIT.md), tree
`512680b3`), plus list fusion.

What was done:

- **Built** `fpr` (reported as `fpr 0.25.0-dev`) from
  `faf57c9b5012f0699589c21fdc8cec46ebcc3332` (26 December 2026, 12:25:38 AEDT)
  on x86-64 Linux, and built the audit's programs
  ([sources](perf/2026-11-23-zero-cost/)) with `fpr build -o`.
- **Counted instructions** with `valgrind --tool=callgrind`, median of 3 runs,
  at most 2 at once, as the audit did. Instructions per iteration are
  (Ir − Ir of `empty.fpr`) / iterations. The iteration count is 1,000,000 for
  the string programs (those with 25 in the name) and 10,000,000 otherwise.
  Each ratio is the abstract form divided by the hand-lowered form.
- **Built the same programs with two older compilers** for comparison:
  15 December 2026 (`86c850b9`, tag `bench/linux-x64-2026-12-15`) and
  v0.24.0 (`138106ad`). The 23 November column is the audit's own
  `callgrind-medians.txt`.
- **Read the generated x86-64 code** (`objdump`) of the hot loops, the
  compiler remarks (`--remarks=all`) and callgrind call counts, to see why
  each cost is what it is.
- **Ran** the repo's `OptRegression` test suite, which passed (§4).
- **Turned list fusion off** with `FPR_NO_LIST_FUSE=1` for the list pipeline
  programs, to see what fusion saves.

Seven of the original audit sources no longer compiled on current `main`,
because names have changed since 23 November: `Vec.*` became
`Vector.Lin.*`, the type `Vector` became `VectorLin`, `Vec.at` was removed,
and `strlen` became `String.len`. Copies of those seven (`a20`, `b20`,
`c20`, `d20`, `a25`, `b25`, `h25`) were made with only those renames; in
`b20` and `d20`, `Vec.at` became `Vector.Lin.get`.

Every program that ran printed the same result on current `main`, v0.24.0 and
the 15 December compiler, with one exception: `a07_fold_prelude`
(`List.fold` from the prelude, not one of the G1–G10 gaps) runs out of heap on
the 15 December compiler (`heap exhausted (no block for a slab)`) and prints
its result on v0.24.0 and current `main`. The 15 December compiler did not
build `b20_vecat` or `d20_vecatbind`, and v0.24.0 did not build `b20_vecat`,
`d20_vecatbind` or `b25_strinterp`, because those builds used the original
sources.

## 2. Summary

- **G2 still fails.** A fresh record or newtype passed along as loop state is
  still allocated on the heap every iteration. The four G2 programs cost
  2.55x to 3.33x their hand-lowered forms, about the same as on 15 December
  and v0.24.0, so this is not a recent regression (§3.2).
- **G1 and G3 to G10 still fire**, and so does list fusion across
  map/filter/fold: each of those programs costs between 0.74x and 1.00x its
  hand-lowered form (§3).
- **`OptRegression` passes but does not clear G2.** Its G2 checks only
  evaluate the program and do not assert that the allocation was removed
  (§4).

## 3. Results

Instructions per iteration, abstract / hand-lowered, and the ratio.

| Gap and program | 23 Nov audit | 15 Dec (`86c850b9`) | v0.24.0 (`138106ad`) | current `main` (`faf57c9b`) |
|---|---|---|---|---|
| G1, b14 newtype built and matched | 117.26/32.33 = 3.63 | 18.27/18.27 = 1.00 | 18.27/18.27 = 1.00 | 18.27/18.27 = 1.00 |
| G1, a15 `area (mk i)` | 121.32/54.11 = 2.24 | 27.10/27.21 = 1.00 | 27.11/27.21 = 1.00 | 27.11/27.22 = 1.00 |
| G1, b15 `area (Circle x)`, no `if` | 119.23/51.56 = 2.31 | 22.52/22.63 = 1.00 | 22.52/22.63 = 1.00 | 22.53/22.64 = 1.00 |
| G2, a14 newtype as loop state | 117.29/32.33 = 3.63 | 60.79/18.27 = 3.33 | 60.80/18.27 = 3.33 | 60.81/18.27 = 3.33 |
| G2, a14r single-field record | 107.23/32.33 = 3.32 | 54.72/18.27 = 2.99 | 54.73/18.27 = 3.00 | 54.73/18.27 = 3.00 |
| G2, a19 F64 3-field record | 73.89/29.28 = 2.52 | 56.55/22.21 = 2.55 | 56.58/22.21 = 2.55 | 56.56/22.22 = 2.55 |
| G2, a19i Int 3-field record | 152.51/51.51 = 2.96 | 77.16/26.42 = 2.92 | 74.07/26.42 = 2.80 | 74.04/26.43 = 2.80 |
| G3, a20 `case Vector.Lin.get` | 168.80/26.53 = 6.36 | 21.44/21.44 = 1.00 | 21.44/21.42 = 1.00 | 21.43/21.44 = 1.00 |
| G4, a05 compose | 151.46/32.33 = 4.68 | 17.27/17.29 = 1.00 | 17.27/17.27 = 1.00 | 17.28/17.29 = 1.00 |
| G4, a27 record of functions | 123.14/33.33 = 3.69 | 18.30/18.28 = 1.00 | 18.28/18.28 = 1.00 | 18.29/18.29 = 1.00 |
| G5, a25 literal string `+` | 650.19/37.35 = 17.41 | 33.25/33.23 = 1.00 | 25.28/25.28 = 1.00 | 25.27/25.27 = 1.00 |
| G6, a08 map/filter/sum | 107.23/53.92 = 1.99 | 28.71/37.60 = 0.76 | 28.71/37.60 = 0.76 | 27.75/37.60 = 0.74 |
| G6, b08 same, no capture | 90.15/53.92 = 1.67 | 27.90/37.60 = 0.74 | 27.90/37.60 = 0.74 | 27.97/37.60 = 0.74 |
| G7, a13 enum dispatch | 54.87/43.49 = 1.26 | 25.44/28.94 = 0.88 | 25.94/28.69 = 0.90 | 25.95/28.69 = 0.90 |
| G8, a26 Bool helpers | 57.68/40.21 = 1.43 | 28.41/28.43 = 1.00 | 28.43/28.43 = 1.00 | 28.42/28.43 = 1.00 |
| G9, a17 row-polymorphic `getX` | 54.55/43.40 = 1.26 | 22.33/22.33 = 1.00 | 22.34/22.32 = 1.00 | 22.33/22.33 = 1.00 |
| G9, a11 Option from recursion | 84.80/74.93 = 1.13 | 49.58/51.70 = 0.96 | 50.59/51.70 = 0.98 | 50.59/51.74 = 0.98 |
| G10, a23 precondition | 75.69/62.51 = 1.21 | 41.52/41.46 = 1.00 | 41.52/41.46 = 1.00 | 41.53/41.47 = 1.00 |

The hand-lowered forms are `h14` for b14, a14 and a14r, `h15` and `h15b`
for a15 and b15, `c20` (the binding spelling) for a20, and `hNN` for the
rest. For comparison, a16 (record loop state through the `{s | ...}` update
form) costs 24.42/24.42 = 1.00 on current `main`.

### 3.1 G1 fires

The shape loops (a15, b15) and b14 have no allocation in the loop, and their
costs match the hand-lowered forms (1.00).

### 3.2 G2 still fails

The loop worker `$worker.fields.loop` still has inline bump-allocation sites:
4 in a14 and a14r, and 2 in a19 and a19i. After allocating, the worker loads
fields back out of the allocated object (in a14, `mov 0x8(%rax),%rax`). The
hand-lowered loops (`h14`, `h19`, `h19i`) and the `{s | ...}` update form
(a16) have none.

This is not a recent regression: the ratios were already about the same on
15 December (3.33, 2.99, 2.55, 2.92) and v0.24.0 (3.33, 3.00, 2.55, 2.80).
The [0.15.0 release notes](2026-11-25-FPRISC-0.15.0-RELEASE.md) list
"Zero-cost passes G1 to G11", but G2's measured gap was never closed.

### 3.3 G3 fires

The `case` spelling (a20) and the binding spelling (c20) cost the same
(21.43 and 21.44 per iteration), and the worker reads with
`$vec.get.int`. The renamed `b20` and `d20` also cost 21.45.

### 3.4 G4 fires

In a05 and a27, `main` calls specialized copies (`$typed.mono.main.2` and
`$typed.mono.main.0`) with no indirect calls, and the remarks say callback
specialization was applied. The unspecialized `applyN` (a05) and `loop`
(a27) still contain indirect calls, but `main` does not use them. Both
programs cost 1.00 of their hand-lowered forms.

### 3.5 G5 fires

The renamed a25 uses `String.len`. Its loop loads the constant `"k=v;x"`
from read-only data and calls `fpr_g_strlen_call1` (the length call) and the
integer `+` and `-`, with no string concatenation call and no allocation.
It costs 25.27 per iteration, the same as the hand-lowered `h25` (25.27).

### 3.6 G6 and list fusion fire

The remarks show `$typed.listfusion` rewrites applied in `rep` (two in a08
and b08, one in d08). `rep` has no allocation sites and makes no
list-building calls. With `FPR_NO_LIST_FUSE=1`, the same programs cost
99.85 (a08), 89.25 (b08) and 66.89 (d08, map/sum) per iteration, against
27.75, 27.97 and 24.41 with fusion on. The unfused runs also make
region-cycle calls (5,000 each in a08 and b08, 3,333 in d08) and many
slow-path allocations (`alloc_slow`: 20,630, 18,885 and 13,230).

### 3.7 G7 fires

The a13 loop dispatches on immediate values, with compares against 1, 3 and
5, and costs 0.90 of the hand-lowered form.

### 3.8 G8 fires, in the sense that the audit gap is closed

a26 costs 1.00 of the hand-lowered form. Both versions still build the
comparison result with `setl`/`movzbq`, so the Bool result is still
materialized in both.

### 3.9 G9 mostly fires

a17 no longer has the `cmp $0x80000` region-budget check, and costs 1.00.
a11 still has one in `$loop.in.loop`, but costs 0.98 of the hand-lowered
form.

### 3.10 G10 fires on cost

a23 costs 1.00 of the hand-lowered form. It still keeps the `cmp $0x80000`
region-budget check and the precondition error path (`$strcat3` + `error`)
in the loop, but the cost matches the hand-lowered form.

## 4. The OptRegression suite

`OptRegression` passes:

```
Opt regression: G1-G10 properties, CaseKnown/record/strcat/linear probes and dropPhantom exhaustive match PASS
```

It does not clear G2. Its G2 checks (`tests/OptRegression.hs`, `g2Records`)
only evaluate the program:

```
expectInt "G2 record field fold / loop state" core "run" [10] 10
expectInt "G2 zero trips" core "run" [0] 0
```

They check the answer, not that the per-iteration allocation was removed, so
they pass while the allocation is still there. The G4 checks are also
evaluation-only (`expectInt "G4 record-of-functions specialisation"`,
`expectInt "G4 no-callback program (Link gate skip path)"` and
`expectInt "G4 callback arg-let lifting"`), although G4 itself fires on the
measured programs.

## 5. Not checked

- AArch64 or RISC-V code generation. Everything here is Linux x86-64.
- Fusion shapes beyond the audit's map/filter/sum pipelines.
- Sol's fusion.
- An exhaustive instruction sweep.
- Physical hardware.
