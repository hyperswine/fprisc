# The std layer gate

> Update, 17 December. The [unified MVU candidate](2026-12-17-MVU-MIGRATION.md)
> moves the ExtBase frame protocol to `std/gameframe`. The examples below
> describe the December 9 layout. The new `std/mvu` is builtin and
> `std/term` supplies the terminal driver.


9 December 2026. Kind: implemented. This is the first step of the std split by layer (Q7). The compiler and Sol now enforce the layers that [`std/layers.tsv`](../std/layers.tsv) declares, and the gate is on by default. It follows the [layer-enforcement review](2026-12-09-STD-API-AND-LAYER-ENFORCEMENT.md) of the same day, which asked for the gate before any file moves.

The first version of this page, earlier the same day, left four problems open. All four are closed below:

- a program with no profile line now has Base's ceiling;
- `profile builtin` has a prelude, so the Builtin layer is usable from it ([the Builtin prelude](2026-12-09-BUILTIN-PRELUDE.md));
- Sol's import path is gated;
- pinned std modules take their layer from a release-owned table.

Two mixed modules were split: `std/digest` into `std/sha` and `std/digest`, and `std/term` into `std/term` and `std/termapp`. No module moved to another directory.

## What the compiler does now

Layers order dependencies: core < builtin < base < extbase. The catalogue held 77 modules when this was written (Core 3, Builtin 25, Base 35, ExtBase 14) and 99 on 30 December 2026 (Core 4, Builtin 30, Base 42, ExtBase 23); `std/layers.tsv` is the count, and `tests/sol-checks/std-layers.sol` prints it. After imports resolve and before anything is pruned, the compiler walks the import graph and refuses three things.

| Refused | Depends on the profile | Example message |
|---|---|---|
| A layered module above the program's profile | yes | `src/main.fpr:3: profile base cannot import ExtBase module std/mvu` |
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
- **The ceiling is the profile.** `builtin` admits Core and Builtin, `base` adds Base, `extbase` and `sol` admit everything. The profile is the file's profile line (`profile base.` or `unsafe base.`) or `--profile=`; a file with neither is base. A helper's profile line does not widen it: only the root's counts.
- **A layered root compiles at its own layer.** Checking `std/mvu.fpr` directly does not refuse its own ExtBase imports.
- **A committed version from the store is classified by its hash** (below).

`FPR_LAYER_GATE=report` prints every finding as a `layer:` line and continues. `FPR_LAYER_GATE=off` skips the gate.

## A program with no profile line is Base

A file with no profile line has always compiled as Base. It now has Base's ceiling too:

```text
error: src/app.fpr:2: a program with no profile line is base, and cannot import ExtBase module std/mvu
  This profile allows Core, Builtin and Base.
  The program's first line decides: `profile extbase.`
```

The first version of this page applied a ceiling only when a profile was declared, so that UI programs that never wrote a profile line kept compiling. That would have frozen a second meaning of "no profile line" into 1.0: Base for everything except imports. Deciding it the strict way after 1.0-rel would break programs that compile today, so it was decided now, and the programs that relied on it were changed in the same step (see the audit).

`unsafe program.` declares no profile either. For such a file the hint says `unsafe extbase.`, which keeps its blanket marker; `profile extbase.` would drop it. Release 0.18.0 already accepts both `profile extbase.` and `unsafe extbase.`, so adding the line is safe for code that is still built with it.

`fpr new` writes `profile base.` in the entry file, so a new project has had the ceiling from the start.

## Sol

`fpr sol` loads imports through its own expansion, not the compiler's loader. It now records the same graph while it expands (the file each `use` resolved to, and the line) and hands it to the same checks with the `sol` ceiling. That ceiling admits every layer, so in practice Sol refuses the two profile-independent findings: an upward edge between layered modules and a module with no row. `FPR_LAYER_GATE` works the same way. The check runs on every run, because expansion comes before Sol's cache lookup; it adds no cost that can be measured.

## Pinned std modules

A pinned import (`use "std/actor#b3:7350…"`) whose working file is missing or has changed resolves from the `.fpr/store/`, where the file's name is its hash. Its path says nothing about what it is, so the gate classifies it by its hash instead. [`std/layer-identities.tsv`](../std/layer-identities.tsv) has one row per committed std version:

```text
b3:73500e8034eb79a75a74a6f5acaca336	actor	base	0.19.0-dev
```

- **Who writes it.** `fpr sol` [`tools/std-identities.sol`](../tools/std-identities.sol) `write VERSION` appends a row for every std module whose hash has none, or whose last row names another module or layer. A release runs it when std is committed. `check` refuses malformed rows, a hash naming two modules, and a hash of this tree whose last row disagrees with `layers.tsv`; the `std-layers` check runs it. `check --release` also requires a row for every module of the tree.
- **Where it is found.** Where std modules are found: `FPR_HOME`, then the `FPR_PATH` roots. QOS builds set `FPR_HOME` to QOS and reach fprisc's std through `FPR_PATH`, so they find fprisc's table.
- **What a missing row means.** A blob whose hash has no row stays unclassified. The gate does not guess its layer from the name it was imported under. It is admitted, and report mode lists it: `layer: .fpr/store/b3-….fpr is a committed version from the store, and std/layer-identities.tsv has no row for its hash: its layer is not known`.

The table starts with the 77 modules of 0.19.0-dev. Earlier releases were not added:

- A hash is taken from the parsed module (`fpr pin` prints it), and 33 of 0.18.0's 86 std modules no longer parse with today's compiler.
- The QOS store holds two fprisc std blobs, both `std/actor`. `7350…` is today's and has a row. `61a3…`, shipped from 0.15.0 to 0.18.0, fails today's safety checker, so a layer would not make it compile.

Between releases the table can lag the tree. A std module edited since the last `write` has a hash with no row, so a store blob of that version is unclassified until the next release writes it. Closing that gap is the first of the next steps.

## The first splits

| Was | Now | Layers |
|---|---|---|
| `std/digest`: SHA-256 and SHA-1, plus `sha256File` | `std/sha`: the calculation over a String, no file or vector; `std/digest`: the same names, plus `sha256File`, over `std/sha` | Builtin; Base |
| `std/term`: keys, the decoder, the screen, and the application loop | `std/term`: keys, `decode`, the screen, `paint`; `std/termapp`: `run`, `Ev`, `Cmd`, `Sub` | Base; ExtBase |

- **Digest.** No program changes: `std/digest` keeps every name it had. A `profile builtin` image can now use `std/sha`. Programs that reach `std/digest` compile `std/sha` too: a program importing `std/live` (through `std/ws`) allocates 0.45% more while it compiles.
- **Terminal.** A terminal application adds `App = use "std/termapp".` and writes `App.run`, the events `App.Key`, `App.Resized`, `App.Msg`, and the effects `App.Run`, `App.Quit`, `App.Every`, where it had `Term.`; the keys themselves (`Term.Escape`, `Term.Ctrl "q"`) and drawing stay in `std/term`. `examples/todo.fpr`, `examples/ideal/todo.fpr` and `examples/swarm.fpr` were changed. No repository outside fprisc used `Term.run`.

## Audit

Every `.fpr` file in each tree was compiled as a root with `FPR_LAYER_GATE=report`, for the posix system, or for bare metal if it says `profile builtin`. QOS files, and apps built with the QOS SDK, were also compiled the way QOS's CI compiles plugins (`--target=qx64 --plugin`, QOS's `FPR_HOME` and `FPR_PATH`).

Every finding was of one kind: a program that reaches an ExtBase module without saying extbase. No tree had an upward edge or a module without a row. The fix is the file's first line:

- `unsafe program.` or `unsafe module.` becomes `unsafe extbase.`;
- `profile base.` or `unsafe base.` becomes `profile extbase.` or `unsafe extbase.`;
- a file with no line gets `profile extbase.`.

Every toolchain these repositories are built with accepts both lines (fpr 0.15 to 0.18, QOS SDK 0.4.0 to 0.6.5), so they took the change before this compiler ships. A profile line changes the module's hash, and no pin in any of these trees names a file that changed.

- **fprisc** (815 files). 31 files said `profile base.` or `unsafe base.` and reached ExtBase modules. The first version of the gate refused them, and they now say extbase. 18 files had no profile line and gained `profile extbase.`. Now only the fixtures in `tests/layer-gate` that exist to be refused report anything. The 37 `profile builtin` programs, compiled for bare metal, all compile under the Builtin prelude, apart from those fixtures. Eight files do not load from the repository root: three performance notes that name `std/mutmap`, which was removed, two fixtures meant to fail, and the three store fixtures, which load from their own directory, where the layer-gate check runs them.
- **QOS** (343 files, compiled both ways). 53 files reach ExtBase modules, most through `mods/qsys`, which imports `std/mvu`, and the rest through `std/game` or `std/livejs`.
  - 51 are QOS's own: 31 said `unsafe program.`, one said `unsafe module.`, and 19 had no line. The other two are in the `external/qos-guishell` submodule (below).
  - QOS's CI checks `mods/gamerun`, `mods/qsys` and guishell through wrapper programs that said `unsafe program.`. They now say `unsafe extbase.`.
  - The `desktop/` and `apps/` programs that CI checks needed nothing.
  - One store blob stays unclassified, as intended: QOS's own `mods/ep` (`b3:cccc7065…`), which is not a std module.
  - Three files do not load: an old evidence file, `native/tests/sound.fpr` and `tools/desktop-counter.fpr`.
  - With the change, no QOS file has a finding, and the steps of QOS's CI job that compile, check and run FP-RISC code pass against this compiler.
- **qos-guishell, dungeon and newstorygame** (QOS SDK apps): 2, 3 and 3 files, changed on their main branches. With them, no file has a finding.
- **terra-ii** (a QOS SDK app, 120 files): 58 files reach `std/game`. The change is prepared but not pushed yet, because the repository has work in progress.
- **No change needed**: Playground, hdl, grapher, simple-risc, HaskPlayground and pin-trial-logs import no ExtBase module. qchat and fpr-registry have no `.fpr` files. Of Playground's four `profile builtin` ESP32 examples, three compile under the Builtin prelude, and the fourth stops at `Rc.release`, which v1.0 removed earlier.
- **Not changed**: printer, inventory and logbook are copies of fprisc examples taken at 8a25e670 and built with 0.18.0. Today's compiler already refuses them for older reasons (the record syntax, and std modules removed since). They need copying again from fprisc's examples, which already have the line. qrepo's `.fpr` files are a vendored fprisc snapshot.

## What came of the review's findings

| Found in the first audit | What happened |
|---|---|
| A program that declares no profile has no ceiling | It is Base, with Base's ceiling (above) |
| Most of the Builtin layer does not compile under `profile builtin`: 12 of 34 Core and Builtin modules type-checked | `profile builtin` loads a Builtin prelude, pruned to what the program reaches; the 28 Core and Builtin modules (after the splits and moves) all type-check under it, and the 24 that need no board link into one image that boots under QEMU ([the Builtin prelude](2026-12-09-BUILTIN-PRELUDE.md)) |
| A committed version has no layer | `std/layer-identities.tsv` (above) |
| Sol scripts are not gated | Gated (above) |
| `std/digest` and `std/term` mix layers | Split (above) |

## Where it is

- [`compiler/Layers.hs`](../compiler/Layers.hs): the catalogue and identity readers, the three checks, the messages.
- [`compiler/Modules.hs`](../compiler/Modules.hs): `lrGraph`, the resolved import graph.
- [`compiler/Compile.hs`](../compiler/Compile.hs): the call, after imports load.
- [`sol-vm/Sol/Main/Imports.hs`](../sol-vm/Sol/Main/Imports.hs): the graph Sol records while it expands, and the same call.
- [`std/layers.tsv`](../std/layers.tsv) and [`std/layer-identities.tsv`](../std/layer-identities.tsv), with [`tools/std-identities.sol`](../tools/std-identities.sol).
- [`tests/sol-checks/layer-gate.sol`](../tests/sol-checks/layer-gate.sol) with fixtures in `tests/layer-gate/`, 23 cases:
  - direct, unused and transitive imports;
  - one graph under three profiles, and no profile line;
  - the hint for an unsafe program;
  - a lookalike local path, an upward edge, a missing row and an unknown layer word;
  - Sol: an upward edge, a missing row, every layer admitted, report mode;
  - store blobs: classified by hash under two profiles, a hash with no row, report mode.
- [`tests/sol-checks/std-layers.sol`](../tests/sol-checks/std-layers.sol): the inventory, and `tools/std-identities.sol check`.
- [`tests/sol-checks/builtin-prelude.sol`](../tests/sol-checks/builtin-prelude.sol): every Core and Builtin module under `profile builtin`.

## Next steps of the split

1. Close the table's lag between releases: have CI require `check --release` on main, so every std change writes its rows, or have `fpr commit` write them.
2. Cut the next release with `tools/std-identities.sol write VERSION` and `check --release`.
3. Split further modules only where a lower layer needs part of one.
4. Move files into per-layer folders only if that is still wanted. Since a module's layer is its row, moving is not needed for the gate.
