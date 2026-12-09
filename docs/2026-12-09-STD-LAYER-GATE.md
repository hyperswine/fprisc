# The std layer gate

9 December 2026. Kind: implemented. This is the first step of the std split by layer (Q7): the compiler now enforces the layers that [`std/layers.tsv`](../std/layers.tsv) declares. No module moved and no public name changed. It follows the [layer-enforcement review](2026-12-09-STD-API-AND-LAYER-ENFORCEMENT.md) of the same day, which asked for the gate before any file moves.

## What the compiler does now

Layers order dependencies: core < builtin < base < extbase. After imports resolve and before anything is pruned, the compiler walks the import graph and refuses three things.

| Refused | Depends on the profile | Example message |
|---|---|---|
| A layered module above the program's declared profile | yes | `src/main.fpr:3: profile base cannot import ExtBase module std/mvu` |
| A layered module importing a module of a higher layer | no | `lib/low.fpr:1: Builtin module lib/low cannot import Base module lib/high` |
| A module beside a layer catalogue with no row in it | no | `std/new.fpr: no row in std/layers.tsv` |

The first message carries the chain when the import is indirect, and names the profile line that would admit it:

```text
error: sub/helper.fpr:1: profile builtin cannot import Base module std/file
  bad.fpr:3 -> sub/helper.fpr:1 -> std/file
  This profile allows Core and Builtin.
  The program's first line decides: `profile base.`
```

The rules behind those three:

- **A module is layered by the catalogue beside it.** A directory holding `layers.tsv` is a layered library; a module in it, or one directory below it, takes the layer of its row. A local file that is only named `std/file.fpr` has no layer. The installed toolchain ships the whole `std` directory, so it ships the catalogue.
- **The graph is the resolved one.** The loader records, for every file, the module each `use` line resolved to. The gate judges that, so the installed std, a package and a relative import are treated alike.
- **Unused imports count.** An import nothing calls is still an import.
- **The ceiling is the declared profile.** `builtin` admits Core and Builtin, `base` adds Base, `extbase` and `sol` admit everything. A profile is declared by the file's profile line (`profile base.` or `unsafe base.`) or by `--profile=`. A helper's profile line does not widen it.
- **A layered root compiles at its own layer.** Checking `std/mvu.fpr` directly does not refuse its own ExtBase imports.

`FPR_LAYER_GATE=report` prints every finding as a `layer:` line and continues, including the ceiling for programs that declare no profile. `FPR_LAYER_GATE=off` skips the gate.

## A program that declares no profile has no ceiling

A file with no profile line compiles as Base. Applying the Base ceiling to those files would refuse every UI program that never wrote a profile line, so the gate applies a ceiling only when one is declared. This is the one policy choice in this change, and it has to be settled before the freeze: making the undeclared case mean "Base and no higher" after 1.0-rel would break programs that compile today.

`fpr new` already writes `profile base.` in the entry file, so a new project gets the ceiling from the start.

## Audit, report-only

Run with `FPR_LAYER_GATE=report` over every `.fpr` file in each tree, each file as a root.

| Tree | Files | Upward std imports | Modules without a row | Files above the Base ceiling |
|---|---:|---:|---:|---:|
| fprisc | 792 | 0 | 0 | 48 |
| QOS (at `2939f6b`) | 344 | 0 | 0 | 15 |

The QOS count leaves out an old fprisc snapshot under `.qos/`. Each file was checked as a plain posix compile, so a QOS file whose imports only resolve under its own build flags reported nothing.

- Every finding in both trees is the same kind: a Base program, or a library module checked as a root, importing an ExtBase module. In fprisc `std/view` appears in 23 files, `std/live` in 14 and `std/javascript` in 11; in QOS it is mostly `std/mvu`.
- 30 of the 48 fprisc files declared Base (`profile base.` in 9, `unsafe base.` in 21) and so would have been refused. They now declare `extbase` in the same spelling. Three check harnesses that generate a `profile base.` root around a UI program (`ideal`, `pagination`, `compile-budget`) were changed the same way.
- The other 18 fprisc files and all 15 QOS files declare no profile and are unaffected.
- No module resolved from the `.fpr` store in the fprisc audit. In QOS, 65 files reach 13 committed versions from the store; none of those has a layer (see below).

## What the audit found that the gate does not fix

- **Most of the Builtin layer does not compile under `profile builtin`.** That profile loads no prelude. Of the 34 Core and Builtin modules, 12 type-check when imported from a `profile builtin` program and 22 do not, `std/list`, `std/string`, `std/map` and `std/vector` among them. The missing names are prelude names: `not`, `strIndexOf`, `strIndexFrom`, `parMapList`, `parseInt`, the `W*` wire constructors. The gate admits these imports; the type checker then fails. The layer is declared and enforced, but it is not yet usable from the profile it is named after. Boards compile as `profile base` on the bare-metal system today.
- **A committed version has no layer.** A pinned import that resolves from the `.fpr` store is identified by hash, and there is no release-owned map from hash to layer. Its own imports are still walked. Report mode lists such modules.
- **Sol scripts are not gated.** `fpr sol` loads imports through its own path. The Sol ceiling admits every layer, so only the two profile-independent checks are missing there.
- **Mixed modules are still mixed.** `std/digest` (pure digest plus file reading) and `std/term` are Base as whole modules, as the review noted.

## Where it is

- [`compiler/Layers.hs`](../compiler/Layers.hs): the catalogue reader, the three checks, the messages.
- [`compiler/Modules.hs`](../compiler/Modules.hs): `lrGraph`, the resolved import graph.
- [`compiler/Compile.hs`](../compiler/Compile.hs): the call, after imports load.
- [`tests/sol-checks/layer-gate.sol`](../tests/sol-checks/layer-gate.sol) with fixtures in `tests/layer-gate/`: 14 cases covering direct, unused and transitive imports, one graph under two profiles, a lookalike local path, an upward edge, a missing row and an unknown layer word.
- [`tests/sol-checks/std-layers.sol`](../tests/sol-checks/std-layers.sol) stays as the inventory check.

## Next steps of the split

1. Decide the undeclared case (above).
2. Make `profile builtin` able to use the Builtin layer: a prelude for that profile, then a check that every Core and Builtin module type-checks under it.
3. Split `std/digest`: the pure digest at Builtin, the file wrapper at Base.
4. Give committed std versions a layer, then gate the Sol import path with the same policy.
5. Only then consider moving files into per-layer folders.
