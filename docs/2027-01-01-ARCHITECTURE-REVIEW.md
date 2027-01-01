# FP-RISC codebase architecture review: layout, nomenclature, hierarchy

Date: 1 January 2027. Kind: review, read-only. Applies to `hyperswine/fprisc` `origin/main` at `3464f79e` ("Merge pull request #265 from hyperswine/effects-io-labels", 1 January 2027, 01:30 AEDT).

Method: a fresh clone. Nothing was built, committed or pushed. Counts come from `git ls-files`, `wc`, `du` on tracked files, and a parse of `^import` lines in the 300 Haskell files under `compiler/`, `sol-vm/` and `app/`. Sizes are KiB as `du -k` reports them.

This page does not repeat the API and behaviour findings of [the 30 December inconsistency audit](2026-12-30-INCONSISTENCY-AUDIT.md), [the apps overhead audit](2026-12-30-APPS-OVERHEAD-AUDIT.md) or [the apps overused-features report](2026-12-31-APPS-OVERUSED-FEATURES.md). It points at them where a naming issue is already recorded. Two earlier layout notes are relevant: [the 18 November compiler architecture review](2026-11-18-COMPILER-ARCHITECTURE-REVIEW.md) (finding 8, non-compiler projects in the repo) and [the 17 December cleanup intent](2026-12-17-INTERNALS-AND-API-CLEANUP-INTENT.md) (section 2.5 and decision D6, `scripts/` vs `tools/` and the `sol-vm/` boundary). Both are still open in the tree, as shown below.

## Verdict

The top level is mostly right. The language, its runtime and its tooling each have a recognisable home, and the dependency direction between the big pieces holds:

- **One package, clear components.** `fp-risc.cabal` has the compiler library (`hs-source-dirs: compiler`), the `sol-vm` library, which depends on `fp-risc`, and the `fpr` executable in `app/`, which depends on both. `sol-vm` imports 53 distinct compiler modules (111 import edges) and the compiler library imports nothing from `sol-vm`. The only compiler-side file that imports `sol-vm` is `compiler/Main.hs`, the command dispatcher, reached through the `app/Main.hs` symlink.
- **No import cycles.** The file-level import graph of those 300 Haskell files has no strongly connected component larger than one module.
- **Stage directories exist and are used.** `compiler/Frontend/` (18 files), `Infer/` (11), `Core/` (69), `Codegen/` (57), plus smaller `Diagnostic/`, `Type/`, `Ownership/`, `Representation/`, `Resource/`, `Wcet/`. Every Haskell module name matches its path (checked for all `.hs` files; the only mismatches are test suites declared `module Main`).
- **The library layers are enforced, not just described.** `std/` has 99 `.fpr` modules. Its `use` graph has no cycles, and no module imports a higher layer than its row in `std/layers.tsv` (0 violations). Every std module has a row and every row has a file. `std/` and `core/` import nothing outside themselves.
- **Runtime vs machine layer is a real split**, documented in `docs/2026-09-19-HAL.md`: `runtime/` (21 files) and `machine/{virt,posix,unix,builtin,tangnano20k}/`.
- **Dated docs mostly follow the rule.** Of the 452 files directly in `docs/`, 442 are dated; all 442 use the `YYYY-MM-DD-UPPER-CASE` form. All files in `docs/archive/` are dated.

What is not right is one level down: several directories are named for something narrower than what they hold, the compiler's own modules are half sorted into stages and half left loose at the root of `compiler/`, records and programs share the name `bench`, and the layout descriptions in the README and a living register no longer match the tree. None of this breaks a build. It makes the tree harder to navigate and lets the same concept pick up two homes.

## Ranked issues

### 1. `bench/` holds result records, while the benchmark programs live in `tests/bench/`

**Evidence.**
- `bench/` has 327 tracked files and is 49,676 KiB, **46.7% of the 106,364 KiB tracked tree**. `docs/` is another 24.3%.
- Of the 322 files directly in `bench/`, 311 have dated names (`bench/2026-10-…` to `bench/2026-12-…`). 293 are `.json`, and 13 are `.json.gz`. The largest single files in the repository are there, for example `bench/2026-11-05-storage-scheduling.json` (4,348 KiB).
- The only benchmark *programs* under `bench/` are `bench/mutmap/` (5 `.fpr`) and six Sol/C sources (`bench/sol-ml.sol`, `bench/sol-mm-kernel.c`, …).
- The benchmark programs and their harnesses are in `tests/bench/` (222 files: `clbg/` 95, `apps/` 57, `unbox/` 17, …).
- Neither `Makefile` nor `.github/workflows/ci.yml` mentions `bench/`.
- 57 of the 293 root `.json` files in `bench/` (5,192 KiB) are not named anywhere else in the tree.

**Why it matters.** A reader looking for benchmarks finds records; a reader looking for records does not think of `tests/`. Records also dominate clone size.

**Proposal.** Move the dated records to `docs/perf/records/` (or `docs/bench-records/`), next to the existing `docs/perf/` (267 files), and move `bench/mutmap/` and the Sol/C benchmark sources into `tests/bench/` (or rename `tests/bench/` to `bench/` and keep only programs there). Keep `bench/baseline.json` and `bench/pipeline-baseline*.json` wherever the tools that read them expect them: `docs/2026-11-07-PIPELINE-PASS-INVENTORY.md` and four other docs cite `bench/pipeline-baseline`.

**Cost and risk.** Medium. Docs link to these files by path, and git history keeps the old paths only through `--follow`. Do it as one mechanical move plus a path rewrite, and check with `git grep 'bench/'`. Do not rewrite history.

### 2. `compiler/` is half organised: 29 modules sit loose at its root

**Evidence.** `compiler/` has 29 `.hs` files directly in it, 19,564 lines, next to 15 subdirectories. They mix several roles:

| Role | Files at `compiler/` root |
|---|---|
| Command drivers | `Main.hs`, `Compile.hs`, `Commit.hs`, `Publish.hs`, `Repin.hs`, `Wcet.hs`, `StdCheck.hs` |
| Semantic checks | `Effects.hs` (3,547 lines), `Precond.hs` (2,110), `Cost.hs` (1,751), `Safety.hs`, `Exhaust.hs`, `Productivity.hs`, `Interrupt.hs`, `KernelKinds.hs` |
| Modules, store, layers | `Modules.hs`, `Blake3.hs`, `Layers.hs`, `Struct.hs`, `Home.hs`, `Manifest.hs`, `StdDeprecations.hs`, `StdBridge.hs` |
| Stage facades (fine: each imports its own subdirectory) | `Arc.hs`, `Codegen.hs`, `Infer.hs`, `Representation.hs`, `Wcet.hs` |
| Compatibility facade | `FPRISC.hs` (27 lines, "New compiler code imports the owning modules directly") |
| Other | `ReceiveTurns.hs`, `Representation.hs` |

The largest modules in the compiler are among the loose ones (`Effects.hs`, `Precond.hs`, `Cost.hs`). The 17 December cleanup intent already plans to split `Effects.hs` into `compiler/Effects/`.

Also, `compiler/StdCheck.hs` still opens with the header `-- CheckPoC.hs` and "Run: runghc CheckPoC.hs" (lines 4 and 30).

**Proposal.** Group the loose files by role, without changing module names at first only if a rename is too costly; otherwise rename with the move:
- `compiler/Driver/`: `Compile`, `Commit`, `Publish`, `Repin`, `StdCheck`, and the existing `Compiler/Compile/*`, `Compiler/CommandLine.hs`.
- `compiler/Check/`: `Effects`, `Precond`, `Cost`, `Safety`, `Exhaust`, `Productivity`, `Interrupt`.
- `compiler/Modules/`: `Modules`, `Blake3`, `Layers`, `Struct`, `Home`, `Manifest`, `StdDeprecations`, `StdBridge`.

Because a Haskell module name follows its path, moving `Effects.hs` to `compiler/Check/Effects.hs` renames the module to `Check.Effects`. That touches every import.

**Cost and risk.** Medium to large in diff size, low in behaviour risk: it is a rename. Do it after, or together with, the planned `Effects.hs` split, and keep the intent headers (README, "Comments are part of the source"). Fix the `StdCheck.hs` header in the same change.

### 3. The directory `compiler/Compiler/` repeats the parent name and mixes driver code with shared vocabulary

**Evidence.** `compiler/Compiler/` has 31 files. It holds driver pieces (`CommandLine.hs`, `Compile/Emit.hs`, `Compile/Link.hs`, `Options.hs`, `Editor.hs`, `Remarks.hs`) and also low-level shared definitions: `DataLayout.hs` ("Runtime layout vocabulary shared by native lowering and compatibility APIs"), `VectorLayout.hs`, `VectorABI.hs` ("Mirrors runtime/vec_layout.h"), `Trap.hs`, `Switch.hs`, `Encoding/A64.hs`.

Those shared definitions are imported from earlier stages, which is the main layering inversion in the tree:

| Importer group | Imports from `compiler/Compiler/` | Examples |
|---|---|---|
| `compiler/Core/` | 17 | `Core/Typed/Syntax.hs`, `Core/Typed/Erase.hs`, `Core/Region/Lower.hs`, `Core/Opt/Vector.hs` import `Compiler.DataLayout`, `Compiler.VectorLayout` or `Compiler.VectorABI` |
| `compiler/Frontend/` | 5 | `Frontend/Desugar.hs` imports `Compiler.DataLayout`; `Frontend/Linearity.hs` imports `Compiler.VectorLayout` |
| `compiler/Codegen/` | 8 | `Codegen/Kernel.hs`, `Codegen/LowerTyped.hs` import `Compiler.DataLayout` / `VectorABI` / `VectorLayout` |

There is no file-level cycle, so this is a naming and placement problem rather than a build problem: the name says "the compiler driver", but the contents are used by the front end and Core.

Smaller reverse edges of the same kind:
- `compiler/Core/Opt/Vector.hs` imports `Codegen.IR (arityCeiling)`. `arityCeiling` is a constant (`compiler/Codegen/IR.hs:704`).
- `compiler/Codegen/NativeData.hs` imports `Modules (ModExport(..))`.
- `compiler/Ownership/TypeShape.hs` imports `Core.Syntax (Name)`, and `compiler/Representation/Primitives.hs` imports `Arc.Uniform (descriptorTid)`, so `Arc/` and `Representation/` import each other (different files, no cycle).

**Proposal.** Move the shared vocabulary down into a leaf namespace: `compiler/Layout/` (`DataLayout`, `VectorLayout`, `VectorABI`) and `compiler/Runtime/` or beside `Compiler/Trap.hs`'s users for `Trap`. Move `arityCeiling` to `Core/Primitives.hs` or `Layout/`. Rename what remains of `compiler/Compiler/` to `compiler/Driver/` as in issue 2.

**Cost and risk.** Small to medium. About 30 import sites change. No behaviour change. Comparable compilers keep shared IR and layout types in a leaf module that every stage may import (GHC's `compiler/GHC/Types/`, rustc's `rustc_abi`/`rustc_span`); the same shape fits here.

### 4. `sol-vm/` holds the FP-RISC project, build and package drivers

**Evidence.** `sol-vm/` contains `Sol/` (46 files) and `SRS/` (6), and also four modules at its root: `Project.hs` (1,341 lines, "FP-RISC projects: the fpr.toml manifest"), `Pkg.hs` (1,136, "`fpr pkg`"), `Build.hs` (532, "`fpr build` and `fpr run`") and `BuildCache.hs` (233). Together they are 3,242 lines. `SKILL.md` already describes the directory as "`sol-vm/` (Sol, projects, `fpr pkg`)".

This is decision D6 of the 17 December cleanup intent, which recommended deferring it until post-1.0.

**Proposal.** Move the four modules to `driver/` (or `project/`) as their own internal library, or at least to `compiler/Driver/` with issue 2. If D6's deferral stands, add one line to the README layout list saying that `sol-vm/` also holds them, so the name does not mislead.

**Cost and risk.** Medium: module renames plus a cabal component. Low behaviour risk. Reasonable to leave until after 1.0, as D6 says.

### 5. `tools/` is a flat grab bag, and `scripts/` still holds one file

**Evidence.**
- `tools/` has 118 tracked files; 62 of them sit directly in `tools/`. Grouping is by filename prefix: `toolchain-*` 11, `sol-*` 10, `pi-*` 9, `static-arena-*` 4, `linux-*` 3.
- Subdirectories mix purposes: `tools/pi-fixtures/` (32 files), `tools/neomath/` (9, "not part of the FP-RISC compiler, Sol VM, or their build"), `tools/fprmeta/` (6, the toolchain manager), `tools/static-arena/` (6), `tools/srs/` (2), `tools/rv32-alloc/` (1).
- `tools/rv32-alloc.sol` is a wrapper that does `A = use "rv32-alloc/alloc".`, so one tool is split across a file and a directory with the same name.
- `scripts/` holds exactly one file, `scripts/generate-printer-alert-codes.sol`. The 17 December intent (D6) said to move it into `tools/` "right away".
- Four files in `tools/` use underscores while the rest use hyphens: `tools/generate_sol_web.fpr`, `tools/printer_login.html`, `tools/printer_login.js`, `tools/printer_session.js`. The printer files are generated compatibility exports (`examples/printer-dashboard/README.md:47-48`, `--export-assets=tools`).
- `tools/neomath/` is a separate reference project living in the toolchain's tools directory.

**Proposal.**
- Move `scripts/generate-printer-alert-codes.sol` to `tools/printer/` and remove `scripts/`.
- Group `tools/` by purpose: `tools/release/` (`toolchain-*`, `sol-bundle-*`, `linux-*`, `publish-*`, `package-*`), `tools/qualification/` (`pi-*`, `qualification-*`), `tools/static-arena/` (already exists; move the four `static-arena-*.sol` beside it), `tools/fprmeta/`.
- Move the generated printer exports next to `examples/printer-dashboard/` if the export command can be pointed there.
- Decide whether `tools/neomath/` belongs in this repo.

**Cost and risk.** Small for `scripts/`. Medium for regrouping, because Makefile, CI and docs call scripts by path. Script-to-script `use` paths are relative, so moving a script and its imports together keeps them working, but callers from outside must change.

### 6. Applications and their deployment still live in the language repo

**Evidence.**
- `examples/` (100 files) includes applications that now have their own repositories, extracted from this one: `examples/pos1.fpr` (986 lines), `examples/pos1_core.fpr`, `examples/pos1_pricing.fpr`, `examples/inventory.fpr` (1,077), `examples/logbook.fpr` (355), `examples/printer-host.fpr`, `examples/printers.fpr`, `examples/printer-dashboard/` (31 files). The `ORIGIN.md` files in `hyperswine/pos1`, `inventory`, `logbook` and `printer` name these paths as their sources.
- The copies have diverged. Lines differing from the extracted repos' `src/` copies: inventory 1,016, logbook 31, pos1 14.
- The in-tree copies are still test inputs: `tests/sol-checks/compile-budget.sol:16` (pos1), `tests/sol-checks/live-client-init.sol:20` and `tests/check_inventory_console.cjs:47` (inventory), `tests/sol-checks/decline-census.sol:27` (logbook), `tests/sol-checks/host-examples.sol:24-30` (printer dashboard).
- `deploy/` (17 files) holds `deploy/printer-dashboard/` and `deploy/macmini-inventory/`. Its README says these "are not part of the FP-RISC compiler, standard library, or runtime". The 18 November review raised this as finding 8.
- `examples/` and `sol/examples/` (54 files) are two example directories, one per surface. That is defensible, but neither name says which language it holds.

**Proposal.** Keep the application copies only as named test fixtures: move them to `tests/apps/` (or `tests/fixtures/apps/`) and update the checks that read them. Move `deploy/` to the application repos that own it (`printer`, `inventory`), as `deploy/README.md` says already happened for POS1. Optionally rename `examples/` to `examples/fpr/` is not needed; a README line saying `examples/` is FP-RISC and `sol/examples/` is Sol is enough.

**Cost and risk.** Medium. The fixtures are used by checks, and the apps audit found apps breaking on compiler renames, so these copies also serve as canaries. Do not delete them; relocate them and keep them compiled in CI.

### 7. `tests/` has 196 loose files at its root and two separator styles

**Evidence.**
- 196 files sit directly in `tests/`: 80 `.hs` unit-test suites, 74 `.fpr`, 21 `.cjs`, 7 `.sol`, plus `.fprinc`, `.tsv`, `.json`, `.expected`, `.c` and `.hex`. Beside them are 40 subdirectories (`conformance/` 622 files, `readers/` 234, `bench/` 222, `std/` 175, `sol-checks/` 125, …).
- Directory names: across the repo, 84 directory names use hyphens and 6 use underscores. All 6 underscore names are in `tests/`: `arc_churn`, `bump_alloc`, `posix_embed`, `tangnano20k_stress`, `typed_core`, `typed_ir`.
- Of the 74 `.fpr` files at the `tests/` root, 33 use underscores (`builtin_export.fpr`, `tangnano20k_sd_clock.fpr`) and 3 use hyphens (`actor-fused-send.fpr`, `eq-cheap.fpr`, `rawint-containers.fpr`). The 21 `.cjs` files all use underscores (`check_printer_login.cjs`).
- Test-suite names in `fp-risc.cabal`: 68 of 70 are CamelCase; `if-precedence-check` and `module-path-check` are hyphenated.
- `tests/` has no README.

**Proposal.** Move the 80 `.hs` suites to `tests/unit/`, the `.cjs` browser checks to `tests/browser/`, and the loose `.fpr` programs into the existing topic directories (`tests/tangnano20k/`, `tests/actors/`, …) or `tests/programs/`. Pick hyphens for new directory and file names, and rename the 6 underscore directories when convenient. Add a short `tests/README.md` listing what each subdirectory holds.

**Cost and risk.** Medium. `tests/sol-checks.tsv` and `tests/run.sol` name paths, and the cabal suites use `hs-source-dirs: tests`. Mechanical, but it touches many files.

### 8. Board support is split by profile, and Tang Nano appears in two places

**Evidence.**
- `machine/` subdirectories are named three ways: by system (`virt/`, `posix/`, `unix/`), by profile (`builtin/`), and by board (`tangnano20k/`).
- `machine/builtin/` has 180 files, of which 122 are `esp32c3/`, 27 `esp32p4/`, 4 `esp32/`, 5 `tangnano20k/` and 3 `rv32imac-hdl/`. So board ports sit inside the profile directory.
- Tang Nano 20K has two homes: `machine/tangnano20k/` (18 files, "Base host") and `machine/builtin/tangnano20k/` (5 files). `std/tangnano20k/` (3 files) is a third board-specific place, which is fine for library modules.
- The README layout list names `machine/virt/`, `machine/posix/`, `machine/builtin/`, `machine/unix/` and not `machine/tangnano20k/`.

**Proposal.** Make `machine/` one level per system or host, and put boards under one `machine/boards/<board>/<profile>/`, for example `machine/boards/tangnano20k/base/` and `machine/boards/tangnano20k/builtin/`. Alternatively keep the current split but document it in the README and the HAL register.

**Cost and risk.** Medium to large: build scripts under `machine/` (`compile.sol`, `build.sol`, `artifact.sol`) and board tests name these paths, and Jack runs the Tang Nano hardware tests himself. Documentation-only is the cheap first step.

### 9. `docs/` index and a few undated files

**Evidence.**
- 97 of the 442 dated files directly in `docs/` are not mentioned in `docs/README.md`: 75 dated November 2026 and 22 dated December 2026. The December ones include `2026-12-27-CORRECTNESS-AUDIT.md`, `2026-12-29-OVERHEAD-AUDIT.md` and `2026-12-30-INCONSISTENCY-AUDIT.md`. The index's own rule says "add one line to the end of the list below".
- Undated files directly in `docs/`: `ASM-PROBES.md`, `ISSUES.txt`, `MCONF-DESIGN.md` (the index notes it: "Undated name, kept as committed"), `POS1-payments.txt`, `POSIX-EMBED.md`, `SEMANTICS.md`, `TESTING.txt`, `SolLanguageTheme.pdf` (3,076 KiB), `printer-alert-catalog.json`. `SEMANTICS.md` is referenced by the index; the others except `MCONF-DESIGN.md` are not.
- `docs/evidence/` (725 files, 11,560 KiB, 76 dated subdirectories) is not linked from `docs/README.md`, and neither is `docs/uml/`.
- `docs/release-indexes/` (50 files) is release data rather than documentation.

**Proposal.** Add the 97 missing index lines. Leave `SEMANTICS.md` if it is deliberately a stable name, but say so in the index as was done for MConf. Move `ISSUES.txt`, `TESTING.txt` and `POS1-payments.txt` to `docs/archive/` if they are notes, and give `ASM-PROBES.md` and `POSIX-EMBED.md` dated names only if nothing links to them by the current name. Add a short "Other directories" list to the index for `evidence/`, `perf/`, `uml/` and `release-indexes/`.

**Cost and risk.** Small, docs only.

### 10. Layout descriptions that no longer match the tree

**Evidence.**
- `README.md:90`: "`compiler/`: shared frontend, native backends, Sol bytecode interpreter and JIT." The Sol VM moved to `sol-vm/` in `06414ad2` (25 November 2026, "Decouple Sol VM into sol-vm Cabal library"). The README layout list does not mention `sol-vm/` (`sol-vm/` appears once elsewhere, at README.md:310), `examples/`, `bench/` or `lsp/`.
- `cabal.project:2`: "the fold put all the Haskell under compiler/". Haskell is also under `sol-vm/` (56 files).
- `docs/2026-09-19-HAL.md`, a living register, still says `runtime/` and `machine/unix/` are "to be renamed" to the names they already have (lines 11–12), and still describes the `esp-idf` host (lines 39–44), which was removed on 20 December 2026 (`docs/2026-12-20-ESP-IDF-REMOVED.md`). It does not mention `machine/tangnano20k/`.
- `SKILL.md` is the most accurate layout list ("`sol-vm/` (Sol, projects, `fpr pkg`)").

**Proposal.** Update the README layout list to match `SKILL.md` and add the missing directories; fix the `cabal.project` comment; update the HAL register in place, as living registers are meant to be kept current.

**Cost and risk.** Small, docs only.

### 11. Library nomenclature: `core/`, "prelude", `std/` and `std/std`

**Evidence.**
- `core/` holds `builtin.fpr` ("the builtin profile's prelude, and the start of everyone's") and `prelude.fpr` ("the Base prelude"). So the directory is `core`, the files are preludes, and `std/layers.tsv` also uses "core" as a layer name for four std modules (`listcore`, `option`, `order`, `result`).
- `std/std.fpr` is a module named `std` inside `std/`, described as "the safe tier". `std/std.sol` sits beside it.
- The prelude's `List` structure and `std/list` share the member names `fold`, `map`, `take` and `drop`. The prelude comment says the argument orders were aligned on purpose. `SKILL.md:72-76` has to explain that "std modules have their own names".
- `std/` is flat, and its layers are recorded only in `std/layers.tsv`, not in the directory structure. Some names are near-synonyms whose difference is only in the header: `std/sha.fpr` (Builtin calculation) and `std/digest.fpr` (Base wrapper, "The calculation is std/sha"), `std/json.fpr` and `std/jsondoc.fpr` ("`std/json` is the other model"), `std/poller.fpr` and `std/readiness.fpr`.

The overlapping `foldRange` definitions (`std/list.fpr`, `std/std.fpr`, `std/effect.fpr`), `Clock._two`, and compiler-internal helpers exported from std are already covered by the 30 December inconsistency audit (items 6, 14 and 16). They are API naming, not repository layout.

**Proposal.** Do not move files for this. Add a short "Library map" to the README or `docs/2026-09-20-STD.md`: `core/` = the two preludes, `std/` = importable modules, with the layer of each family. Consider whether `std/std.fpr` should be named for what it is (for example `std/safe.fpr`) before 1.0, since a rename after 1.0 is breaking.

**Cost and risk.** Docs: small. Renaming `std/std.fpr`: breaking for users, so only before 1.0 and with `StdDeprecations.hs`.

### 12. Command-line families are spread through the help text

**Evidence.** The `fpr` help in `compiler/Main.hs` lists 26 subcommands in this order: project commands (`new`, `check`, `build`, `run`, `describe`, `test`, `pkg`, `cache`, `doctor`), then file commands (`build`, `run`, `compile`), then `srs`, `sol`, `stdcheck`, `wcet`, then the versioning family `commit`, `pin`, `repin`, `versions`, `publish`, `watch`, `push`, `pull`. `build` and `run` appear twice because each has a project mode and a file mode. Versioning is split across `commit`/`pin`/`versions` (source versions), `publish`/`watch` (host modules), `push`/`pull` (a pkgstore) and `pkg` (packages).

Flag styles and help completeness are already covered by item 17 of the 30 December inconsistency audit.

**Proposal.** Group the help under headings (Project, Files, Sol and SRS, Proofs, Versions and packages) without renaming commands. Consider later whether `push`/`pull` should become `fpr pkg push`/`fpr pkg pull`.

**Cost and risk.** Small for help grouping. Renaming commands is breaking; not recommended.

## Smaller observations

- `models/` (5 `.srs` files) and `assets/brand/` (10 files) are clear and fine.
- `compiler/cbits/` (23 files) holds C and Objective-C shims for both the compiler (BLAKE3) and Sol (HTTP, serial, Metal, ML). Its location is acceptable because the `sol-vm` library compiles some of them from that path (`fp-risc.cabal:372-385`), but the name does not say that.
- `sol/web/` holds two `.fpr` files (`client.fpr`, `presentation.fpr`), the authoring sources for generated web assets. The generated output `sol-vm/Sol/WebAssets.hs` says "Generated by tools/generate_sol_web.fpr" and `make sol-web-assets-check` checks it, so committing it is deliberate.
- Generated printer exports in `tools/` are also deliberate (issue 5 only questions their place and spelling).
- `lsp/` is self-contained, with its own `package.json`, tests and README. Its extension name is `fpr-lang`, while the package is `fp-risc`, the repo is `fprisc` and the binary is `fpr`. Four names for one project is worth one glossary line, not a rename.
- Duplicate Haskell basenames (7 `Syntax.hs`, 5 `Analysis.hs`, 3 `VectorRead.hs`: `Core/VectorRead.hs`, `Core/Typed/VectorRead.hs`, `Codegen/VectorRead.hs`) are fine because module names are qualified by directory. They only become confusing in grep output.

## Proposed target tree (short)

```
compiler/
  Frontend/  Infer/  Check/        surface, inference, effects/preconditions/cost/safety
  Core/      Layout/               typed and erased Core; shared layout/ABI vocabulary (leaf)
  Codegen/   Driver/               native backends; compile/commit/publish/repin drivers
  Modules/   Diagnostic/  Wcet/
  cbits/
driver/                            Project, Build, BuildCache, Pkg (today sol-vm/*.hs at root), optional post-1.0
sol-vm/Sol/  sol-vm/SRS/           the Sol VM and SRS only
app/Main.hs                        the fpr dispatcher
core/  std/  runtime/
machine/
  virt/  posix/  unix/  builtin/   (shared parts)
  boards/<board>/<profile>/        board ports, one place per board
sol/lib/  sol/examples/  sol/scripts/
examples/                          small FP-RISC examples
tests/
  unit/  browser/  programs/  conformance/  apps/  bench/  ...
tools/
  release/  qualification/  static-arena/  fprmeta/  printer/
docs/
  README.md  YYYY-MM-DD-*.md  archive/  perf/  perf/records/  evidence/  ...
lsp/  packaging/  models/  assets/
```

## Suggested order

1. Issue 10 and issue 9: docs only, and they make every later move easier to check.
2. Issue 5, the `scripts/` move already decided in D6.
3. Issue 3: move the shared layout vocabulary to a leaf namespace.
4. Issue 1: separate benchmark records from benchmark programs.
5. Issue 6: relocate application copies as test fixtures and move `deploy/`.
6. Issues 2, 4, 7 and 8: larger renames, best done together before 1.0 if at all, since module and path renames ripple into imports, tests and docs.
