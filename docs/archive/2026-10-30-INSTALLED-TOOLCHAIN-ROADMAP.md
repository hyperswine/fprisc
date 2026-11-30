# Installed FP-RISC developer toolchain

Status: roadmap and local feasibility work, 30 October 2026. Commands explicitly
marked proposed below are not shipped interfaces. No standalone FP-RISC Homebrew
release has been published by this work.

## Intended experience

Install a versioned toolchain once, then develop outside the compiler repository.
Native applications, Sol scripts and selected cross builds should need no GHC,
Cabal, contributor checkout, Makefile invocation or environment-variable setup.
The package supplies its language libraries and internal native runtime inputs;
building native applications still requires a C compiler, assembler/linker and
platform SDK, installed or diagnosed automatically. Running Sol does not require
that native-build toolchain. Applications and durable data live outside the
Homebrew Cellar, release directories and temporary folders.

Project-level interface (implemented 31 October 2026, after 0.12.0; see
[the project workflow](2026-10-31-PROJECT-WORKFLOW.md)):

```sh
brew install hyperswine/tap/fprisc
fpr new hello --template=cli      # or service, sol
cd hello
fpr check
fpr run -- Ada
fpr build --release               # build/release/hello
fpr test
fpr doctor
sol --repl
```

The formula (0.12.0) and the explicit-file commands (`fpr build file.fpr`,
`fpr run file.fpr`, `fpr sol file.sol`, Sol's REPL) are released. The project
interface is implemented but not in 0.12.0:

- the `fpr.toml` manifest, found by walking up from the current directory;
- `new`, `check`, `test` and `doctor`;
- `build`, `run` and `build --release` with no file.

Explicit-file commands are unchanged. The project manifest is `fpr.toml`; the
existing `--manifest` flag keeps its cost-contract meaning.

## Roadmap

### 1. Standalone installed compiler and Sol package

Stage a prebuilt compiler, `fpr`/`sol` launchers, `core`, `std`, Sol libraries,
committed module inputs, runtime sources/headers and POSIX host files as one
versioned SDK. Runtime C files are internal SDK build inputs, not a contributor
checkout. Use the current C-object cache first; prebuilt runtime archives can be
an optimization once the target, ABI, hart count and build-mode contract is
defined. Do not introduce a new runtime ABI just to package this slice.

Record the exact staged bytes, compiler hash, revision/dirty status, target and
native library dependencies. Release qualification additionally needs dependency
notices, a clean versioned source/build identity, checksums and minimum-OS checks.
Reuse the QOS release experience, while keeping FP-RISC's package independent
of QOS's runtime and SDK.

Sol already has its own prefix installer
([Sol installation](2026-10-29-SOL-INSTALLATION.md): `make sol-install` /
`./fpr sol tools/sol-install.sol .`). It installs `PREFIX/bin/sol` and refuses to replace
an unrelated `bin/sol`. Decide whether the formula replaces that path or the
two stay separate install methods. Then document what happens when a prefix
install and a Homebrew install are both on PATH, and which `sol` owns the
recovery journals.

The initial host is macOS ARM64. This checkout's compiler currently records
macOS **27.0** as its minimum. Supporting older macOS needs a deliberate rebuild
and acceptance run; changing a formula requirement cannot lower that binary's
minimum. Current dynamic dependencies include Homebrew libgit2 and libarchive,
alongside Apple system libraries. Ordinary native application builds use Apple's
Command Line Tools in the local feasibility probe.

Command ownership must be resolved before co-installation is advertised. Two
QOS formulas install global commands today:

- `qos-portable` 0.1.0 installs `bin/fpr` (a wrapper around its private
  compiler) and `bin/qos`. Its builder verifies the bundled compiler's hash.
  Keep that private, matched compiler intact.
- `qos-fpr`, the source contributor toolchain (QOS
  `packaging/homebrew/qos-fpr.rb`), installs `bin/fpr`, `bin/sol` and
  `bin/qos`. `qos-portable` already declares `conflicts_with "qos-fpr"`.

**`qos build` already exists and selects QOS's private compiler**, so a new
builder entry point is unnecessary. The plan is that standalone FP-RISC owns
global `fpr` and `sol`, which takes these changes, in this order:

1. A QOS Portable release that stops exporting global `fpr`. This changes a
   published interface: the 0.1.0 quickstart, the formula caveats, the
   formula test and QOS's workflow docs all use
   `fpr build --target=qos-portable`. So it needs a new version with a
   migration note pointing to `qos build`, not only updated examples. It
   must ship before or together with the FP-RISC formula; until it does,
   Homebrew cannot link both `fpr` binaries.
2. The FP-RISC formula declares `conflicts_with "qos-fpr"`, unless `qos-fpr`
   is retired or stops exporting `fpr` and `sol` first.

`fpr build --target=qos-portable` is not a hypothetical integration. It is
already in `compiler/Build.hs` (`qosPortable`, since `32bad6f`). It runs
`tools/portable_sdk.py` found beside the running compiler, or
`QOS_PORTABLE_BUILDER`. Standalone `fpr` has no such file, so today it fails
with "install a matching QOS Portable SDK and use its bin/fpr", and once
step 1 ships no such `bin/fpr` will exist. With `QOS_PORTABLE_BUILDER` set,
QOS's builder refuses the standalone compiler because its hash does not
match. That failure is safe, but the message points nowhere. Choose one:

- **Keep the dispatch**, and have it explicitly find an installed QOS SDK
  (for example through `qos` on PATH). It must run that SDK's builder with
  the SDK's own compiler, not pass itself as `--compiler`.
- **Remove the dispatch** and replace it with a refusal that points to
  `qos build`.

Either way, it must never silently substitute a newly upgraded compiler into
an older QOS package.

First acceptance (passed locally on 30 October 2026; see the
[feasibility record](#first-step-feasibility-record) below; release
qualification remains open): from a fresh external directory and isolated caches, make the
staged SDK read-only, deny access to contributor checkouts and deny execution of
GHC/Cabal/make/Git. Build and execute a native application, run Sol with installed
library imports and its REPL, check diagnostics, and show that the generated
application can execute with the SDK inaccessible. Exercise paths containing
spaces, relocation and unchanged installed file hashes. This is local SDK
feasibility; actual Homebrew installation/upgrade is a separate gate.

### 2. Small external-project workflow

Introduce a versioned project manifest: entry point, application kind, dependency
identities, selected target and compatible toolchain. Preserve explicit-file
commands. Start with native CLI, native service and Sol templates, clear check
diagnostics, a small test convention and `fpr doctor`. Reuse installed-compiler
discovery in the editor extension; module checking must not require `main`.
Avoid adding an expansive package manager before these workflows are useful.

Avoid name clashes with QOS. QOS already has `qos new`, and its builder
finds `qos.toml` by walking up parent directories. Give the FP-RISC project
manifest a different filename, so neither tool picks up the other's project.
A proposed `fpr check` would also sit beside the existing `fpr stdcheck` (the
std proof pass); name or document the difference.

**Done on 31 October 2026**
([project workflow](2026-10-31-PROJECT-WORKFLOW.md)):

- The manifest is `fpr.toml`, format 1. It records the entry, kind
  (cli / service / sol), application version, dependency identities
  (`vX.Y#HASH` committed versions), target and compatible toolchain.
  Discovery stops at a `qos.toml`.
- `fpr new --template=cli|service|sol` scaffolds a project.
- `fpr check` checks every module without requiring `main`; `fpr --help`
  distinguishes it from `stdcheck`.
- `fpr build [--release]`, `fpr run` and `fpr test` work with no file. The
  test convention: programs in `tests/` pass by exiting 0, with `std/test` and
  `sol/lib/test` helpers.
- `fpr doctor` reports the C tools, SDK, toolchain and caches.
- `tools/toolchain-install-check.py` runs the workflow with the checkouts denied.

The editor extension finds an installed toolchain from `fpr-vscode-2` 0.6.3 on (see the project workflow page's follow-ups).

### 3. Managed cross targets

Current native target selection already supports Linux AArch64/x86-64/RV64 and
macOS x86-64; Linux cross builds require a caller-supplied `--cc`. Add versioned,
checksum-verified target toolchains and sysroots, with explicit libc/ABI and
minimum-OS contracts. Proposed interface:

```sh
fpr target add linux-aarch64
fpr build --target=linux-aarch64
```

First qualify macOS ARM64 to macOS x86-64 and Linux AArch64, then Linux x86-64 and
RV64. Each target gets build and execution evidence separately; Rosetta/QEMU
functional evidence is not physical-host performance evidence. Keep ESP-IDF and
bare-metal toolchains explicit add-ons. No Windows support is implied.

### 4. Application delivery and services

Package executable, assets, dependency inventory and application version through
a documented command. Provide service templates with launchd/systemd setup,
restart behavior, logs, permanent data paths and an upgrade/rollback procedure.
Explain login-scoped versus boot-time services. Never install mutable application
data into a toolchain version or temporary directory. Logbook's restoration is
a practical input to this contract, not a compiler-specific deployment protocol.

### 5. Release and upgrade qualification

Test actual Homebrew install and upgrade using the same public artifact as users.
Keep source checkouts inaccessible and the SDK read-only during external native,
Sol and selected cross-target workflows. Upgrading/removing the toolchain must
leave projects, service data and Sol recovery state intact. Test QOS coexistence
and preserve its private compiler identity. Keep a bounded smoke gate for each
release, with larger host/target matrices separate from everyday feedback.

## First-step feasibility record

**The installed SDK core is feasible and passed locally.**
`tools/stage-toolchain.sol` now stages a private standalone SDK without installing
global commands. `tools/toolchain-install-check.py` qualifies it with real access
denial, a minimal tool PATH and fresh caches. The
[recorded evidence](../evidence/2026-10-30-installed-toolchain-feasibility.json)
contains 22 completed steps, including negative guard probes. It covers:

- An external native application importing installed `std/list`, both build and
  run commands, module checking without `main`, module building and diagnostics.
- Installed Sol library imports, an executable shebang script and a REPL command.
- macOS x86-64 output built on ARM64 and executed successfully under Rosetta.
- SDK, project and cache paths containing spaces, SDK relocation, fresh builds
  after relocation, and unchanged installed file hashes.
- Executing the native application while access to both contributor checkouts
  and the installed SDK is denied.
- A real external counter built by the installed QOS 0.1.0 `qos build`, with the
  standalone `fpr` on PATH. QOS selected its own hash-matched private compiler;
  no package, global command or QOS compiler was modified.

The initial run exposed a native driver bug: `Compile` writes `.units` as one
path per line, but `Build` read it with `words`. A cache path containing spaces
was split into invalid assembler inputs. `Build` now reads the list with
`lines`; the same installed workflow passed after rebuilding. The evidence
retains the failing binary identity and diagnostic as well as the fixed result.
The fix covers `fpr build`/`fpr run` only. The contributor make rules still
expand `.units` with `$(cat ...)`, which splits on spaces: `fprisc/Makefile`
(virt, base and builtin images) and QOS `qos-app.mk`. They fail the same way
when unit paths contain spaces, for example under a cache directory with a
space in it. They are outside the installed workflow, but still need fixing.

Reproduce on macOS with the required system C toolchain and existing dynamic
libraries available; `--output` must be a fresh directory outside the workspace:

```sh
make fpr
python3 tools/toolchain-install-check.py --output /private/tmp/fprisc-install-check
# Optional coexistence check when QOS Portable is installed:
python3 tools/toolchain-install-check.py --qos /opt/homebrew/bin/qos \
  --output /private/tmp/fprisc-install-check-with-qos
```

The C toolchain is needed for native builds, not ordinary Sol execution. The
compiler's macOS minimum remains 27.0. This was an uncommitted local candidate,
not a clean release build or proof of older-macOS/Linux support.

Next concrete release work, in order:

1. Release a QOS Portable version that uses its existing `qos build` without
   exporting global `fpr`, with a migration note for 0.1.0's
   `fpr build --target=qos-portable`.
2. Decide what happens to the `qosPortable` dispatch in `Build.hs`: keep it
   and have it select the installed QOS SDK, or replace it with a refusal
   that points to `qos build`.
3. Generate the binary archive and formula with notices, a clean release
   identity and `conflicts_with "qos-fpr"`.
4. Settle `sol` ownership against the existing Sol prefix installer.
5. Test actual Homebrew installation, upgrade and co-installation with
   `qos-portable`. The QOS probe above establishes build-time compiler selection, not
Homebrew co-installation. Native project scaffolding and the manifest belong to
the following workflow slice; they are not required to package the already
working explicit-file commands.

## Release packaging, first pass (30 October 2026, later)

This section records work after the feasibility record above. Steps 2 and 3
of the "next concrete release work" list are done locally, and the
candidate is qualified. Nothing is published or installed into Homebrew.

**The `qosPortable` dispatch decision (step 2).** The dispatch is kept,
but it never searches. `fpr build --target=qos-portable` still runs a QOS
builder that sits beside the running compiler, which is only true of QOS's
own matched private compiler, or one named explicitly by
`QOS_PORTABLE_BUILDER`. Otherwise it exits 2 with "run `qos build` in the
project". It used to say "use its bin/fpr", which pointed at the global
command QOS is meant to stop exporting.

**Packaging (step 3).**

- `tools/compiler-licenses.sol` collects notices for the compiler's Haskell
  dependencies from its Cabal plan, the GHC docs and the source cache. It
  fails closed when one is missing. It is the QOS SDK packager's tool, moved
  here because the notices describe this compiler.
- `tools/package-toolchain.sol` takes a stage from `tools/stage-toolchain.sol`
  and refuses unless all of these hold:
  - the tree is clean and the stage was made from the current commit;
  - the version matches the compiler's `fpr --version`;
  - the host is macOS ARM64;
  - the staged file inventory and compiler hash are intact;
  - the binary's minimum macOS (27) matches the formula's
    `depends_on macos: :golden_gate`.

  It writes `fprisc-VERSION-macos-arm64.tar.gz`, `SHA256SUMS`,
  `release.json` and `fprisc.rb`, generated from
  `packaging/homebrew/fprisc.rb.in`.
- The formula installs `libexec/fprisc` and links `bin/fpr` and `bin/sol` to
  the real compiler. It depends on `libgit2` and `libarchive`, and conflicts
  with `qos-fpr` and with `qos-portable`. Remove the `qos-portable` conflict
  once a QOS release stops exporting `fpr`. Its caveats name the Xcode
  Command Line Tools for native builds, and its test runs Sol, a native
  `fpr run` and the `qos build` refusal.
- `tools/toolchain-install-check.py --release ARCHIVE` qualifies the packaged
  archive itself. It verifies the archive against `SHA256SUMS` and its own
  inventory, then lays it out the way the formula installs it, and runs
  every feasibility step plus the new refusal.

Candidate `0.12.0-rc1`, packaged from `4269300`, passed all 23 steps with
checkouts denied. QOS 0.1.0's `qos build` still selected its own
hash-matched compiler. `brew style` reports only Homebrew-internal
conventions (Sorbet sigil, frozen string literal) that the QOS formula also
omits. See the [evidence](../evidence/2026-10-30-toolchain-release-candidate.json).

```sh
make fpr
# bsdtar reads license notices from cached Hackage source archives.
./fpr sol tools/compiler-licenses.sol --plan dist-newstyle/cache/plan.json --output /tmp/fpr-notices
./fpr sol tools/stage-toolchain.sol --output /tmp/fpr-stage
./fpr sol tools/package-toolchain.sol --sdk /tmp/fpr-stage --version 0.12.0-rc1 \
  --notices /tmp/fpr-notices --output /tmp/fpr-release
python3 tools/toolchain-install-check.py --release /tmp/fpr-release/fprisc-0.12.0-rc1-macos-arm64.tar.gz \
  --qos /opt/homebrew/bin/qos --output /tmp/fpr-qual
```

Still open, in order:

1. Done later the same day: QOS Portable 0.2.0 (QOS
   `docs/2026-10-30-DESKTOP-RELEASE-0.2.md`, tag `desktop-v0.2.0`) installs
   only `qos`, and it is published in `hyperswine/homebrew-tap`. The formula
   therefore no longer declares `conflicts_with "qos-portable"`. Anyone still
   on `qos-portable` 0.1.0 gets a Homebrew link conflict on `fpr` until they
   upgrade it.
2. Decided: `sol` is a symlink to the same `fpr` binary, which runs the
   `fpr sol` path when invoked as `sol`; there is no second binary. A wrapper
   script (`exec fpr sol "$@"`) was compared on the packaged candidate and
   behaved identically for:
   - arguments with spaces, empty strings, `--`, `$HOME` and `*`;
   - `--repl`, `--help`, `--version` and `state`;
   - exit codes, panics, `-- -dash.sol` and stdin pipes;
   - SIGTERM (exit 143);
   - a user's own symlink to `sol`;
   - `#!/usr/bin/env sol`.

   It differed in two ways. It took 38 ms per start against 31 ms. And it
   broke `#!/absolute/prefix/bin/sol` shebangs, because macOS will not use a
   script as a shebang interpreter, so the file ran under bash. The Sol docs
   support that shebang, so the symlink stays. The Homebrew formula owns
   `bin/sol`, and the Sol prefix installer remains for non-Homebrew
   installs; PATH order picks between them. Both use the same per-user
   recovery state directory.
3. Done: FP-RISC 0.12.0 is published (see below).

## FP-RISC 0.12.0 published (30 October 2026, later)

[FP-RISC 0.12.0](https://github.com/hyperswine/fprisc/releases/tag/v0.12.0) is
the first standalone toolchain release. It is built from `eb7edcf`, which
merges this work with `origin/main`, so the compiler was rebuilt with that
merge's Sol changes. `Formula/fprisc.rb` in `hyperswine/homebrew-tap` is at
`31ed921`:

```sh
brew install hyperswine/tap/fprisc
```

The archive passed the 23-step `--release` qualification before publication,
and the downloaded asset matches `SHA256SUMS`. On this Mac:

- **Install.** `brew install` added only `fprisc`, with no dependency
  upgrades. `brew test` passed, and `brew linkage` resolves `libgit2` and
  `libarchive`.
- **Smoke checks.** A native build and run, `fpr run`, and an absolute
  `#!/opt/homebrew/bin/sol` shebang with arguments all worked.
  `fpr build --target=qos-portable` was refused with a pointer to
  `qos build`.
- **QOS.** QOS Portable 0.2.0's `qos build` still used QOS's own compiler.
- **Uninstall.** Uninstalling removed only `fpr` and `sol`. The project was
  unchanged, the built program still ran, and `qos build` still worked.
  The toolchain was then reinstalled.

See the [evidence](../evidence/2026-10-30-fprisc-0.12.0-release.json). On this
machine an older `~/.local/bin/sol`, from the Sol prefix installer, comes
first on PATH and shadows the formula's `sol`. Remove it or reorder PATH to
use the Homebrew one.

Still open: there is no upgrade path to test until a second release exists.
The Cabal dependency plan is not frozen, so a rebuild of the same commit can
resolve newer Haskell packages, as QOS 0.2.0 found. Managed cross targets and
other platforms remain. The project workflow (step 2) was implemented the next
day; see [its page](2026-10-31-PROJECT-WORKFLOW.md).

Related work: [Sol installation](2026-10-29-SOL-INSTALLATION.md),
[Logbook service restoration](2026-10-30-LOGBOOK-M1-RESTORE.md), and the sibling
QOS repository's `docs/2026-10-29-DESKTOP-RELEASE.md`.
