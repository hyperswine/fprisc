# Modules, Packages, and Versioning: FP-RISC & QOS Architectural Review

**Date:** 2026-12-04  
**Scope:** `compiler/Modules.hs`, `docs/2026-11-25-FPR-COMMIT-REPIN.md`, `docs/2026-11-30-FPR-PKG.md`, and real-world usage in `qos/` (`qos/fpr.lock`, `qos/release.toml`, `qos/fprisc.lock.json`).
**Status (9 Dec 2026):** §3.5 is done: the module hash is BLAKE3, 128 bits, `#b3:` and 32 hex digits ([BLAKE3 module hash](2026-12-09-BLAKE3-MODULE-HASH.md)).

---

## 1. Current State

FP-RISC and QOS currently operate across **two distinct versioning and dependency mechanisms** that solve overlapping parts of the problem with different models:

1. **File-level content-addressed modules** (`compiler/Modules.hs`, `fpr commit`, `fpr pin`, `fpr.lock`, `.fpr/store/`):
   - Every `.fpr` file is a module whose identity is an FNV-1a-64 hash (`hashAST`) of its position-stripped AST after pin-normalizing its own `use` specs to `name#hash`, forming a Merkle root over the transitive dependency graph.
   - Top-level definitions, types, constructors, coeffects, and effects are spliced into a single program under `name@hash`, allowing multiple hashes of the same module to coexist in one binary.
   - Bare module aliases evaluate to the module's hash string for FPRLive remote calls (`Mod.fn MyMod "f"`).
   - `fpr commit` mechanically classifies patch vs. major changes by diffing the compiled interface against the prior committed blob; `fpr pin` rewrites `use "spec"` literals in place to `use "spec#hash"`.
   - QOS relies heavily on this layer via `qos/fpr.lock`, `.fpr/versions.db`, `.fpr/store/`, and `release.toml`.

2. **Package-level static registry** (`fpr pkg`, `fpr-pkg.lock`, `.fpr/deps/`):
   - Source-only packages fetched from a static registry (`index/<name>.json`, `schema = 1`, default `github:hyperswine/fpr-registry`).
   - Zero build/install scripts; archives are read natively by `fpr` (rejecting symlinks, devices, `..`, and absolute paths) and packed deterministically via `fpr pkg pack`.
   - SHA-256 verification into a global cache (`$XDG_CACHE_HOME/fpr/pkgs/<sha256>/`), atomic swap into `.fpr/deps/<pkg>`, and `min_fpr` SemVer toolchain checks.
   - Single-version-per-package resolution with exact dependency versions; any diamond conflict causes `fpr pkg add` to refuse and leave the workspace untouched.
   - Uses a separate lockfile (`fpr-pkg.lock`) because QOS already uses `fpr.lock` for committed module-hash pins.

---

## 2. Where It Aligns Well with PL/SE Literature

| Area | Literature Principle | Current FP-RISC / QOS Implementation |
| --- | --- | --- |
| **Content-addressed code** | Unison-style Merkle AST identity; eliminate formatting churn and diamond naming collisions. | Position-stripped Merkle AST hashing (`hashAST`) + `name@hash` splicing, while preserving plain `.fpr` files and standard Git workflows. Side-by-side coexistence already works in QOS (e.g., `epclient` `v3.0` `decd41e2d3f54b1b` and `v4.0` `e843297bdf07a846` pinned in the same repo). |
| **Mechanical versioning** | Elm-style checked interface compatibility instead of human-guessed SemVer. | `fpr commit` derives the prior blob's interface (`Compile.recordedInterface`) and mechanically classifies patch vs. major changes. Historical blobs are checked with `--no-safety` so tightening future safety lints never invalidates immutable blobs. |
| **Supply-chain & hermeticity** | Nix/Bazel-style deterministic inputs; zero arbitrary install-time code execution. | `fpr pkg` is source-only, runs no install/build hooks, parses archives natively with strict path/symlink rejection, packs deterministically, verifies SHA-256 against a global cache, and makes `std/*` unshadowable in `Home.beyondImporter`. |
| **Capability-safe modules** | OCap / Wyvern-style explicit authority boundaries on imports. | Blanket `unsafe module.` is refused under `std/*` (must be marked per function), and library functions must declare explicit effect/coeffect contracts rather than relying on silent inference. |

---

## 3. Where It Doesn't Make as Much Sense

### 3.1 Two Overlapping Lock and Storage Worlds
`fpr.lock` + `.fpr/store/` and `fpr-pkg.lock` + `.fpr/deps/` embody opposite architectures:
- `Modules.hs` is built for **immutable, content-addressed, multi-version** linking.
- `fpr pkg` installs **mutable, single-version** directory trees into `.fpr/deps/` and refuses diamond conflicts.
- In QOS, this sits alongside `fprisc.lock.json`, `fprisc.path`, `release.toml`, and `qos-store/`, spreading dependency state across multiple manifests and stores.

### 3.2 Inline `#hash` Pins: Great for Sol, Too Fine-Grained for Base / Compiled Profiles
Inline `use "module#hash"` makes a lot of sense for **Sol**:
- **Self-contained throwaway scripts:** A standalone `.sol` script can import a pinned module and "just work" without needing a project manifest or lockfile.
- **Namespace disambiguation:** Two different modules or versions that happen to share the same short name can be imported side by side in the same script without ceremony.

Where it creates friction is when the same per-file `#hash` pattern is carried over into **FP-RISC Base and other compiled profiles** (like QOS programs and libraries), where hashes belong at the **package or bundle level** rather than on every internal `use` line.

Evidence from `qos/fpr.lock`:
- **Wide fan-out re-pinning:** `std/actor` (`v4.0`, `2de24bf2bdd5cb87`) is pinned across ~88 files (`2026-11-25-FPR-COMMIT-REPIN.md`).
- **Relative-path fragmentation:** The same committed module (`d65056c9d7dc9c18`) appears under multiple relative specs (`ep`, `mods/ep`, `../programs/mods/ep`), and internal modules routinely import via `../programs/mods/...` and `../std/...`.

For Base and other compiled profiles, internal imports within a repo should follow the working tree using canonical package-root paths, with content-hash pinning hoisted up to package/bundle boundaries (and FPRLive wire/actor boundaries where needed).

### 3.3 Whole-Module AST Hash Baked into Nominal Type Identity
Nominal types currently carry `@<module-hash>` in their runtime `tid`. Consequently, **any internal implementation change** to a module that exports a nominal type changes its Merkle hash, changes its `tid`, and forces a **major version bump** plus cascading re-pins up the dependency graph.

This explains the high major-version churn visible in `qos/fpr.lock`:
- `qlog` at `v26.0`
- `std/fs` at `v10.0`
- `std/blockio` at `v7.0`

In ML, Backpack, and Unison, a type's identity is tied to its **type definition / interface hash** (including referenced type hashes), not the enclosing module's entire implementation AST. Decoupling the two lets bug fixes and refactors ship as true patch releases without minting incompatible types.

### 3.4 Exact Single-Version Resolution in `fpr pkg`
Refusing diamond mismatches with exact dependency versions keeps `fpr pkg` simple while the package ecosystem is small, and avoids SAT-solver complexity. However, it leaves an obvious capability on the table: `Modules.hs` **already** supports side-by-side multi-version linking via `name@hash`.

As soon as two third-party packages depend on different versions of a shared internal helper, single-version exact resolution will reject valid builds unnecessarily. Distinguishing **private dependencies** (which can safely coexist via `name@hash`) from **public dependencies** (whose exported types cross package boundaries and therefore must agree via MVS or exact match) directly leverages what the compiler already does.

### 3.5 Non-Cryptographic Module Hash (FNV-1a-64) vs. SHA-256
`Modules.hs` uses **FNV-1a-64** for module identity, whereas `fpr pkg` uses **SHA-256** for archive integrity. FNV-1a-64 is fast and adequate for local builds, but a 64-bit non-cryptographic hash has a ~2^32 birthday collision bound and provides no collision resistance across untrusted boundaries. If module hashes are ever exchanged across registries or FPRLive network/actor boundaries, migrating module identity to a cryptographic hash (e.g., SHA-256 or BLAKE3, full or 128/256-bit) before the ecosystem grows avoids a breaking format transition later.

### 3.6 No Module-Level Signature Holes (Lower Priority)
FP-RISC does not have ML-style functors or Backpack signature holes for compile-time parameterization of a module over an abstract module interface. This is a smaller gap than the ones above: FP-RISC's `Sig`/`Struct` types combined with coeffects already cover most dependency-injection and capability-passing use cases at the value/type level. Full compile-time module parameterization is only worth the complexity if zero-overhead monomorphized backend swaps (e.g., OS drivers or HALs) become a concrete bottleneck.

---

## 4. Highest-Leverage Next Moves

1. **Decouple nominal type `tid` from module implementation hash.**
   Compute nominal type identity from the type's own definition (and the identities of types it references) rather than the enclosing module's whole AST hash. Genuine representation or constructor changes remain major bumps, while internal function edits stop triggering cascading major versions across QOS.
2. **Keep inline `#hash` pins for Sol; move Base/profile pinning to the package/bundle level.**
   Retain `use "module#hash"` as a first-class workflow for standalone Sol scripts and ad-hoc namespace disambiguation. For FP-RISC Base and other compiled profiles (including QOS), use canonical package-root paths for intra-repo imports that track the working tree, and hoist content-hash pinning to package, bundle, or FPRLive wire boundaries.
3. **Bridge `fpr pkg` into the content-addressed store.**
   Populate `.fpr/store` (or address installed package modules by content hash) from `fpr pkg`, and separate private vs. public package dependencies so private diamonds coexist via `name@hash` while public-type conflicts are caught cleanly.
4. **Unify on a cryptographic hash for module identity.**
   Replace FNV-1a-64 with SHA-256 or BLAKE3 for module AST hashing before module hashes become part of long-lived external registries or remote FPRLive protocols.
