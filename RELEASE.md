# FP-RISC and Sol release notes

[Latest stable release](https://github.com/hyperswine/fprisc/releases/latest) · [All downloads](https://github.com/hyperswine/fprisc/releases) · [Earlier releases](#earlier-releases)

## Unreleased (0.25.0-dev)

The compiler, Sol CLI and REPL report `0.25.0-dev` on `main`. The Cabal
package stays at `0.24.0` until release.

- **List fusion, blocked map leaves, and owned-map twins.** Chained list
  pipelines and per-element map allocations were a bottleneck in data-heavy
  programs and slowed down iteration during development. List fusion now
  eliminates intermediate lists across `map`/`filter`/`fold`, map leaves pack
  into blocked raw-Int payloads, and owned-map twins avoid rebuilding tables in
  loops.
  ```fpr
  # Before: each stage allocated an intermediate list on the heap.
  # Now: fused into one tight loop with no intermediate list cells.
  total = xs |> L.map (fn x -> x * 2) |> L.filter (fn x -> x > 10) |> L.fold add 0.
  ```
- **Wide custom hashes in `std/map`.** Custom hash functions whose outputs
  differed only above bit 63 previously split on the low word and silently
  dropped older keys once a leaf crossed four entries. Hashes now take a
  consistent 64-bit route so colliding low words stay in the collision bucket.
  ```fpr
  # Bug fixed: crossing 4 entries with hashes differing only above bit 63
  # silently dropped earlier keys on leaf split.
  wide k = k * 18446744073709551616 + 3.
  m = M.fromList wide O.int [(0,10),(1,11),(2,12),(3,13),(4,14),(5,15)].
  # Now: M.size m == 6 and all 6 entries survive insert/remove.
  ```
- **Ownership checks on discarded results and actor boundaries.** In 0.24.0,
  linear values could leak silently when discarded at the end of `main`, in
  unnamed Sol statements, or across actor return boundaries. The checker now
  rejects discarded entry/stage results and preserves transfer boundaries.
- **Sol `Vector.Lin.dup` and formatting parity.** Shared code using
  `Vector.Lin.dup` used to pass `fpr check` natively but fail under Sol. Sol
  now duplicates linear vectors into independent storage and matches native
  formatting in more cases:
  ```fpr
  # Previously rejected by Sol; now works identically on native and Sol.
  (a, b) = Vector.Lin.dup (Vector.Lin.Experimental.iota 3);
  (x, rest) = Vector.Lin.at 1 (Vector.Lin.set 1 42 a);
  (y, other) = Vector.Lin.at 1 b;   # x == 42, y == 1 (independent storage)
  ```
- **Large rewriting models step faster.** A step of a
  [Sol rewriting model](docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md) used to
  go over the whole state again, however little it changed. It now costs
  [what its rules write](docs/2026-12-29-SRS-INCREMENTAL-STEPS.md). `fpr srs`
  uses the reference matcher by default, which was as fast or faster on every
  model measured, and `--engine vm` selects the other. `--work` counts fewer
  nodes, so a run that stopped at that limit may now finish.
- **Semantic property tests.** Subtle divergences between fused native code,
  unfused native code, and Sol were hard to catch with hand-written tests
  alone. The [semantic property tests](docs/2026-12-24-SEMANTIC-PROPERTIES.md)
  compare all three against an independent evaluator (16 fixed programs on PRs,
  256 rotating nightly, with automatic shrinking into standalone conformance
  tests).

[Compare 0.24.0 with main](https://github.com/hyperswine/fprisc/compare/v0.24.0...main)

## 0.24.0 (23 December 2026)

**Most 0.23 programs need changes.** Review native `List.fold` calls even
if the program compiles. A change in callback order can silently change the result.

[Downloads](https://github.com/hyperswine/fprisc/releases/tag/v0.24.0) · [Checksums, build and test record](docs/2026-12-23-FPRISC-0.24.0-RELEASE.md) · [Full comparison](https://github.com/hyperswine/fprisc/compare/v0.23.0...v0.24.0)

### Installing and upgrading

The archives support macOS ARM64 (27.3 or later) and Linux ARM64 and
x86-64 (glibc 2.36 or later). Native builds need the Command Line Tools
on macOS or a C compiler on Linux.

```sh
fprmeta install 0.24.0
```

Select 0.24.0 for the project and check `fpr --version` and `sol --version`.
Upgrade the compiler, libraries and host together, then rebuild native objects.
Conversion return types changed at the ABI boundary. Projects with pinned
modules need one `fpr repin` for the [new module hashes](docs/2026-12-12-POSITION-FREE-MODULE-HASH.md).

### Breaking changes

The native built-in `List` had a different argument order from Sol and
`std/list`, which caused silent wrong answers when moving code between Sol and
native and also prevented the compiler's owned-map fold rewrite from firing on
built-in folds. Native built-in `List` now matches Sol and `std/list`. Leave
existing `std/list` calls and the bare native functions `listFold`, `listTake`
and `listDrop` alone.

| Native built-in in 0.23 | Native built-in in 0.24 |
| --- | --- |
| `List.fold (fn x acc -> ...) z xs` | `List.fold (fn acc x -> ...) z xs` |
| `List.take xs n` | `List.take n xs` |
| `List.drop xs n` | `List.drop n xs` |

```fpr
# Before (0.23 native): returned 60 silently, while Sol returned 123.
# Now (0.24 native & Sol): returns 123 on both backends.
List.fold (fn acc x -> acc * 10 + x) 0 [1, 2, 3]
```

When both parameters have the same type, [test with an order-sensitive example](docs/2026-12-23-LIST-ARGUMENT-ORDER.md).

| Area | What to change |
| --- | --- |
| [Strings and numbers](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md) | Use `String.len`, `String.at` and `String.sub` with byte offsets and lengths. Use `I32.toInt` and `I32.toIntU` directly. Handle `Some` and `None` for floating-point conversions to signed or unsigned I32 and I64. |
| [Indexing](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md#static-indexing) | Correct provably invalid list, string and vector indices. The compiler now rejects them during checking. |
| [Actors](docs/2026-12-13-TYPED-ACTORS-T4.md) | Replace integer handles with typed handles and consume each `Reply r` exactly once. |
| [Live and terminal apps](docs/2026-12-17-MVU-MIGRATION.md) | Move to the shared MVU drivers. The old Live serving helpers and terminal adapter were removed without a transition release. |
| [QOS](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md#hosted-programs) | Use the QOS build tools or pass `--foreign=PATH` pointing to its `core/foreign.fpr` for low-level `Mod.*` and logging declarations. |
| [ESP-IDF](docs/2026-12-20-ESP-IDF-REMOVED.md) | The ESP-IDF host was removed. The standalone bare-metal runtime remains available. |

### Other highlights

- **Linear ownership through fields and collections.** Previously, wrapping a
  linear `Vector 1` inside a plain ADT or indexing into a vector of linear
  values slipped past the checker and crashed natively at runtime with
  `"not a Vector"` (while Sol masked it via GC). The checker now propagates
  linearity through fields and rejects duplicating or dropping linear elements
  ([details](docs/2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md)):
  ```fpr
  Buf = Type (Buf (Vector 1 Int)).
  # Previously accepted and crashed natively with "not a Vector".
  # Now rejected at compile time: Buf is linear because a field holds Vector 1.
  bad b = size b + size b.
  ```
- **Large integers in maps and linear vectors.** Native linear vectors and
  Int-keyed maps assumed 63-bit raw machine words; inserting a big `Int`
  crashed with `"intHash: not an Int"` or silently corrupted `Vector.Lin.map`
  results. Columns now promote to wide storage (`VK_WIDE`) on the first big
  `Int` without rewriting existing small entries
  ([maps](docs/2026-12-23-LARGE-INT-MAP-KEYS.md),
  [vectors](docs/2026-12-23-LARGE-INTS-IN-LINEAR-VECTORS.md)):
  ```fpr
  # Previously crashed ("intHash: not an Int") or gave wrong numbers in map.
  Map.insert (2 ^ 70) "big" Map.ints
  Vector.Lin.map (fn x -> x * 4611686018427387903) (Vector.Lin.fromList [1, 2, 3])
  ```
- **Sol ML and GPU Adam.** Training loops in pure Sol were too slow on CPU for
  iterating on experiments. [Sol ML](docs/2026-12-17-SOL-ML.md) adds packed
  FP32 and BF16 tensors with automatic Metal dispatch, and
  [full-batch Adam training](docs/2026-12-18-SOL-GPU-ADAM.md) runs on the
  Radeon GPU backend.
- **Sol rewriting models.** [Sol rewriting models](docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md)
  support simulation and trace replay with `fpr srs`, and the
  [optional Spot helper](tools/srs/README.md) checks LTL properties.

### Known limitations in 0.24.0

- [Linear results](docs/2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md#not-covered)
  can still be discarded at the end of `main`, an unnamed statement or an
  actor body. Consume these values explicitly even when the checker accepts the program.
- [Sol lacks `Vector.Lin.dup`](docs/2026-12-23-RECURSIVE-RECORDS-AND-SOL-VECTORS.md).
  A native check can pass while Sol rejects the same call. Check shared code
  with both `fpr check` and `sol --check`.

## Earlier releases

Each version links to its original release record. The
[0.23.0 beta](https://github.com/hyperswine/fprisc/releases/tag/v0.23.0-beta)
and stable tags point to the same commit.

| Version | Highlight |
| --- | --- |
| [0.23.0](docs/2026-12-12-FPRISC-0.23.0-RELEASE.md) | Chunked uploads and Live frame timing |
| [0.22.0](docs/2026-12-11-FPRISC-0.22.0-RELEASE.md) | Clearer compiler diagnostics |
| [0.21.0](docs/2026-12-11-FPRISC-0.21.0-RELEASE.md) | Public-key signatures and browser-held keys |
| [0.20.0](docs/2026-12-10-FPRISC-0.20.0-RELEASE.md) | Live video |
| [0.19.0](docs/2026-12-10-FPRISC-0.19.0-RELEASE.md) | Persistent and linear collections |
| [0.18.0](docs/2026-12-04-FPRISC-0.18.0-RELEASE.md) | Effects and coeffects |
| [0.17.0](docs/2026-11-29-FPRISC-0.17.0-RELEASE.md) | Stricter numeric types in Sol |
| [0.16.0](docs/2026-11-27-FPRISC-0.16.0-RELEASE.md) | Linux toolchains |
| [0.15.0](docs/2026-11-25-FPRISC-0.15.0-RELEASE.md) | Exact integers |
| [0.14.0](docs/2026-11-15-FPRISC-0.14.0-RELEASE.md) | Runtime and generated-code optimizations |
| [0.13.1](docs/2026-11-02-FPRISC-0.13.1-RELEASE.md) | Project toolchain pin matching |
| [0.13.0](docs/2026-11-02-FPRISC-0.13.0-RELEASE.md) | Self-contained macOS toolchain |
| [0.12.0](https://github.com/hyperswine/fprisc/releases/tag/v0.12.0) | First standalone macOS toolchain |
