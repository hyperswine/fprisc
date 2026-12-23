# FP-RISC and Sol release notes

[Latest stable release](https://github.com/hyperswine/fprisc/releases/latest) · [All downloads](https://github.com/hyperswine/fprisc/releases) · [Earlier releases](#earlier-releases)

## Unreleased (0.25.0-dev)

The compiler, Sol CLI and REPL report `0.25.0-dev` on `main`. The Cabal
package stays at `0.24.0` until release. This cycle adds list fusion, blocked map
leaves and owned map operations. Custom hashes now use a consistent
64-bit route so distinct high words cannot hide entries after a split.
Ownership checks cover discarded entry and Sol stage results, and
actor results retain the transfer boundary. Sol also handles linear
vector duplication and matches native formatting in more cases.

The [semantic property tests](docs/2026-12-24-SEMANTIC-PROPERTIES.md)
compare default and unfused native FP-RISC and Sol with an independent evaluator. CI runs
16 fixed programs on main pushes and pull requests, and 256 rotating
programs nightly. Each valid program has an invalid counterpart.
Reproducible failures shrink into standalone conformance tests.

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

The native built-in `List` now uses the same argument order as Sol and
`std/list`. Leave existing `std/list` calls and the bare native functions
`listFold`, `listTake` and `listDrop` alone.

| Native built-in in 0.23 | Native built-in in 0.24 |
| --- | --- |
| `List.fold (fn x acc -> ...) z xs` | `List.fold (fn acc x -> ...) z xs` |
| `List.take xs n` | `List.take n xs` |
| `List.drop xs n` | `List.drop n xs` |

For example, `List.fold (fn acc x -> acc * 10 + x) 0 [1, 2, 3]` now
returns `123` on both backends. Native 0.23 returned `60`. When both
parameters have the same type, [test with an order-sensitive example](docs/2026-12-23-LIST-ARGUMENT-ORDER.md).

| Area | What to change |
| --- | --- |
| [Strings and numbers](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md) | Use `String.len`, `String.at` and `String.sub` with byte offsets and lengths. Use `I32.toInt` and `I32.toIntU` directly. Handle `Some` and `None` for floating-point conversions to signed or unsigned I32 and I64. |
| [Indexing](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md#static-indexing) | Correct provably invalid list, string and vector indices. The compiler now rejects them during checking. |
| [Actors](docs/2026-12-13-TYPED-ACTORS-T4.md) | Replace integer handles with typed handles and consume each `Reply r` exactly once. |
| [Live and terminal apps](docs/2026-12-17-MVU-MIGRATION.md) | Move to the shared MVU drivers. The old Live serving helpers and terminal adapter were removed without a transition release. |
| [QOS](docs/2026-12-17-PRE-1.0-LANGUAGE-MIGRATION.md#hosted-programs) | Use the QOS build tools or pass `--foreign=PATH` pointing to its `core/foreign.fpr` for low-level `Mod.*` and logging declarations. |
| [ESP-IDF](docs/2026-12-20-ESP-IDF-REMOVED.md) | The ESP-IDF host was removed. The standalone bare-metal runtime remains available. |

### Other highlights

- [Sol ML](docs/2026-12-17-SOL-ML.md) adds packed FP32 and BF16 data and
  automatic Metal dispatch. [Full-batch Adam training](docs/2026-12-18-SOL-GPU-ADAM.md)
  also runs on the Radeon GPU backend.
- [Sol rewriting models](docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md)
  support simulation and trace replay with `fpr srs`. The
  [optional Spot helper](tools/srs/README.md) checks LTL properties.
- The checker tracks [linear ownership through fields and collection elements](docs/2026-12-23-LINEAR-FIELDS-AND-ELEMENTS.md).
  Runtime fixes cover [large integer map keys](docs/2026-12-23-LARGE-INT-MAP-KEYS.md)
  and [large integers in linear vectors](docs/2026-12-23-LARGE-INTS-IN-LINEAR-VECTORS.md).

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
