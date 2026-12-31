# FP-RISC

<p align="center">
  <img src="assets/brand/fprisc-t3.svg" width="128" alt="FP-RISC wireframe mark">
</p>

The FP-RISC language implementation: compiler, Sol interpreter, language libraries,
checks, and standalone bare-metal runtime. QOS lives in the sibling `qos` repository.

[Release notes and upgrade guides](RELEASE.md) · [FP-RISC and Sol brand assets](assets/brand/README.md)

```sh
make fpr
./fpr sol sol/examples/tabling.sol
make stdcheck
make bare-metal PROG=tests/fmath.fpr
```

Run a [Sol rewriting model](docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md)
with `./fpr srs run examples/srs/shop.srs`. LTL checking uses the
[optional Spot helper](tools/srs/README.md).

## Quickstart (Linux)

Checked on Debian trixie x86-64 with GHC 9.8.2 and cabal 3.12 from
[ghcup](https://www.haskell.org/ghcup/). CI uses trixie's own GHC 9.6, so
either should work. Ubuntu 24.04 lacks libgit2 >= 1.9. macOS setup is
described below.

Sol's binary stream APIs require the Haskell `unix` package >= 2.8 (declared
in Cabal). See the [Phase 2 API and validation record](docs/archive/2026-10-29-SOL-IO-PHASE2.md).
Sol now defaults to guarded retries after external work and provides bounded
byte pipelines and owned jobs. See the [process contract](docs/archive/2026-10-29-SOL-PROCESS-PHASE3.md)
for migration from automatic command replay and unlimited text capture.

```sh
sudo apt-get install make gcc pkg-config libgit2-dev libarchive-dev libcurl4-openssl-dev \
  libegl-dev libgl-dev libgmp-dev zlib1g-dev
cabal update
make fpr                                  # builds ./fpr (first build fetches deps)
./fpr --version
./fpr sol sol/examples/tabling.sol        # tabling: fib 27 = 196418 ...
make stdcheck                             # stdcheck: OK
cabal test test:if-precedence-check test:module-path-check
```

`make unit-tests` runs the native Cabal test suites. Current Sol checks are:

```sh
./fpr sol tools/sol-only-check.sol
./fpr sol tests/sol-main-smoke.sol
./fpr sol tests/run.sol --only assurance
```

The [semantic property suite](docs/2026-12-24-SEMANTIC-PROPERTIES.md)
compares native FP-RISC and Sol with an independent evaluator. It runs
16 fixed programs on pushes to main and PRs, and 256 rotating programs
nightly. Each also has an invalid variant.

The former Python/Bash suites and automation were deliberately removed from
`main`. See the [Sol-only transition](docs/2026-11-13-SOL-ONLY.md) for the archive
and functionality still to restore. This branch does not claim their old coverage.

Native AOT compilation uses verified typed IR and direct RV32/RV64, AArch64 and x64
selectors. The RISC-V text generator and translators are retired in the current
migration candidate. See the [retirement acceptance record](docs/archive/2026-10-23-TYPED-GENERATOR-RETIREMENT.md)
for validation scope and runtime ABI changes.

The compiler needs GHC and the dependencies declared in `fp-risc.cabal` (normally
resolved with Cabal), plus pkg-config, libgit2 >= 1.9, libarchive >= 3.6 and
libcurl >= 8.4 with HTTP/HTTPS and TLS for hosted automation. On macOS install
`pkg-config libgit2 libarchive` with Homebrew; the system libcurl 8.4+ can be used
or install Homebrew curl. On Linux install their development packages and system
CA certificates. Homebrew's `libarchive` is
keg-only, so its pkg-config metadata has to be made visible to Cabal's solver:
either link it onto the default search path,
`ln -sfn ../../opt/libarchive/lib/pkgconfig/libarchive.pc "$(brew --prefix)/lib/pkgconfig/"`,
or select the `tools/pkg-config-homebrew` wrapper in `cabal.project.local` as
`cabal.project.local.example` shows. Bare-metal builds
additionally need the RISC-V cross compiler;
`make bare-metal-run` needs QEMU. Neither building the compiler nor running Sol or
building bare-metal examples requires QOS.

`make fpr` builds the compiler at -O1 with a 64 MiB GHC nursery: the binary
deploys ship, the suites run and `fpr build` spawns; it compiles a program
about twice as fast as the -O0 build, and its own rebuilds cost the same.
`make fpr-dev` is the -O0 build at the same `./fpr` (own build dir, so the two
stay incremental); `make fpr-opt` is the -O2 experiment at `build/fpr-opt`.
See [docs/archive/2026-10-19-COMPILER-DEFAULTS.md](docs/archive/2026-10-19-COMPILER-DEFAULTS.md).

- `compiler/`: shared frontend, native backends, Sol bytecode interpreter and JIT.
- `core/`, `std/`: language prelude and libraries that do not import QOS services.
- `runtime/`: the RUNTIME -- allocation, actors and the scheduler, vectors, values.
- `machine/virt/`, `machine/posix/`, `machine/builtin/`, `machine/unix/`: the MACHINE LAYER, one
  per system -- what the runtime needs from whatever it runs on (boot, context
  switch, a console byte, the doorbell and timer). Device drivers are not
  here: the HAL a program sees is QOS's. See [docs/2026-09-19-HAL.md](docs/2026-09-19-HAL.md).
- `sol/`, `tests/`, `tools/`: examples, compiler/runtime checks and language tools.
- `docs/`: language and platform design documentation, one dated page per
  topic in the order it was written; `docs/README.md` is the index.

QOS-specific `std` modules, operating-system tests, programs, application manifests,
loaders, packaging and Unix devices are maintained by QOS. The compiler still
understands QOS targets, and `runtime.c` still has an optional `FPR_QOSAPP` ABI adapter.
This split changes source ownership, not language semantics or the profile model.
Actor/Vector placement and the future Builtin/Base/ExtBase contracts remain design
work; the current runtime is not being presented as a completed minimal Builtin.

## Build scripts

Write build scripts only in Sol. Use Sol 0.13.1 or any compatible version, and keep scripts runnable on 0.13.1. Do not add build logic in Bash or Python.

For a 0.13.1 compatibility check, use the Sol executable from the FP-RISC 0.13.1 toolchain. That release prints `Sol 0.14.0-dev (scripting API 1)` for `sol --version`. The packaged compiler hash is recorded in the [0.13.1 release evidence](docs/evidence/2026-11-02-fprisc-0.13.1-release.json).

Some existing commands still invoke Bash or Python during the migration. When changing one, move its build logic into Sol, verify the replacement through the existing command, and remove the superseded implementation. See the [build migration checkpoint](docs/2026-11-13-SOL-BUILD-MIGRATION.md) for the completed core build paths, verification and qualification boundaries.

## Profiles and systems

A file declares what it is written against -- `profile builtin.`,
`profile base.` (the default), `profile extbase.`, `profile sol.`, or
`unsafe base.` to mark it blanket-unsafe at the same time (avoid this blanket
form; see [Writing FP-RISC programs](#writing-fprisc-programs)) -- and the compiler
is told where it runs: `--system=bare-metal | qos-native | qos-portable |
posix`.  See [docs/2026-09-19-PROFILES.md](docs/2026-09-19-PROFILES.md) for the matrix.

## The Base profile: programs for this machine

```sh
./fpr build tests/base/hello.fpr -o hello && ./hello
./fpr run tests/base/args.fpr one two
```

For editor-style validation, `fpr compile --system=posix --check-only file.fpr
out.s` checks definitions and imports without generating output or requiring
`main`. Executable compilation and `fpr build` still require an entry point.

`fpr build` makes an ordinary executable for the host (x86-64 or AArch64
on Linux/macOS, or RV64GC/LP64D on Linux): the same core runtime as bare metal, with libc as the board
(`machine/posix`).  A program gets the command line, the environment, stdin,
stdout, stderr, files, the clock and the exit status -- see
[docs/2026-09-18-BASE.md](docs/2026-09-18-BASE.md).  The checks are in `tests/sol-checks/`, run by `tests/run.sol`.

On Apple Silicon, `fpr build --embed` links a Base or ExtBase program into
a native host library. See [POSIX embedding](docs/POSIX-EMBED.md).

Cross-build Linux RISC-V programs with `fpr build prog.fpr
--target=linux-riscv64 --cc riscv64-linux-gnu-gcc`. Shared modules use the
same command with `--module`. See [Linux RV64 support](docs/archive/2026-10-14-LINUX-RV64.md)
for the ABI, QOS images and hardware checks.

On any Mac, `fpr build prog.fpr --target=macos-x86_64` builds an x86-64
Mach-O executable or module with the system clang; Apple Silicon runs it
under Rosetta. See [macOS x86-64](docs/archive/2026-10-24-X64-MACOS.md).

ESP32 boards run Builtin programs on our own bare-metal BSPs, with no
ESP-IDF: the [ESP32-C3](machine/builtin/esp32c3/README.md) (RV32IMC, USB
serial, flash journal, Wi-Fi and BLE in
[baremetal/radio](machine/builtin/esp32c3/baremetal/radio/README.md)), the
[ESP32-P4](machine/builtin/esp32p4/baremetal) and the shared drivers in
[machine/builtin/esp32](machine/builtin/esp32). The ESP-IDF posix host was
removed on 20 December 2026 ([why](docs/2026-12-20-ESP-IDF-REMOVED.md)).

## Working with QOS

Set `FPRISC_ROOT` to this checkout when working in QOS, for example:

```sh
export FPRISC_ROOT=/path/to/fprisc
cd /path/to/qos
export FPR_HOME="$PWD"
export FPR_PATH="$PWD/programs:$FPRISC_ROOT"
./qbuild build host
```

`./qbuild` is a Sol launcher (release 0.13.1). An installed QOS Portable SDK
uses `qos build` instead, with its own matched compiler; see the QOS README.
QOS invokes the compiler and compiles runtime sources directly from
`FPRISC_ROOT`. There are no cross-repository source links or setup-generated
overlays.
`FPR_HOME` selects the primary module home; `FPR_PATH` adds module roots separated
by the platform path separator (`:` on Unix). Importer-relative resolution takes
priority, then the home, then the extra roots in order. QOS sets these automatically.
Standalone FP-RISC still needs neither variable.

Both repositories retain the original monorepo history and tags; the split is a new
working-tree change on `main`. Old tags describe the old combined layout. The split was taken from `qos-fpr` at
`8936d1967e654304ff12755219e7e380583763f1` (manifest `../qos/docs/SPLIT-MANIFEST.json`).
See `../qos/docs/2026-09-18-REPOSITORY-SPLIT.md` for ownership and release migration.

For the unsafe, scheduler-free RV64 build and memory/bit API, see
[BareMetal–Builtin](docs/archive/2026-09-18-BAREMETAL-BUILTIN.md). Start with
`make bare-metal-builtin-run PROG=tests/builtin.fpr`.

Raw-ABI units (`--raw`) are allocation-free and are what `--lib`, `--export` and
`machineInterrupt` use; `make bare-metal-builtin-run RAW=1 PROG=...` builds a raw
image on the FP-RISC allocator. The automatic-ARC images (`ARC=1`, `--arc`) were
removed by the [ARC amendment](docs/2026-11-25-V1-ARC-AMENDMENT.md); only
`--heap-budget` library units still manage ownership, internally.

For a small unboxed integer library shared with Phantasm, select
`--raw-word-v1 --lib` with explicit exports. For example, with a sibling
Phantasm checkout containing the word-v1 fixture, run

```sh
./fpr compile --profile=builtin --system=bare-metal --target=rv32 \
  --raw-word-v1 --lib --export=triple:triple,combine:combine,edge:edge \
  --foreign=../phantasm/test/word-v1/peer32.fpr \
  ../phantasm/test/word-v1/word32.fpr word.s
```

Use `I32` for RV32 and `I64` for RV64. Each reachable function needs a
signature with one to eight words and one word result. The first argument
and result use a0, and the remaining arguments use a1 through a7. Direct
calls, parameters, lets, addition, subtraction and bitwise AND, OR and XOR
are supported. The program cannot use managed data, the heap, floating
point, indirect calls or refinements. The ordinary I32 representation is
unchanged outside this mode.

The compiler writes `word.s.wordabi` alongside `word.s.abirev`. The first
file names the stable profile, directions, linker symbols and arities.
The second contains the code generation revision. Use the matching
`--contract word.s.wordabi` with Phantasm. Foreign declarations in the
word profile use the `fpr_fn_` symbol spelling recorded in that file.
See the sibling Phantasm test `test/word_abi.sol` for both QEMU images.

The [machine primitive API](docs/archive/2026-09-18-MACHINE-PRIMITIVES.md) adds assembly-backed bit/memory
operations, CSR access, interrupt masking, atomics and fences. Try
`make bare-metal-builtin-run PROG=tests/builtin_machine.fpr`.

For a chronological account of the QOS review, repository split, profile design
and BareMetal implementation, see the [project progress summary](docs/archive/2026-09-18-PROJECT-PROGRESS-SUMMARY.md).

## Printer tooling

Native printer application sources remain. The Python demo/transport tools are
archived in the final legacy source release; use that release for the old demo.

Sol can also be installed as a versioned source-plus-runner bundle with
`make sol-install SOL_PREFIX="$HOME/.local"`. See the
[installation and recovery guide](docs/archive/2026-10-29-SOL-INSTALLATION.md) for host
dependencies, shebangs, writable state, library resolution and release checks.

## Compiler architecture

Four UML diagrams of the fprisc compiler, drawn from the source on `origin/main` at `d9925456`. The [module-role table](docs/uml/README.md) lists what each module does.

![Modules by stage: each package holds the .hs modules of one stage, and dashed arrows are imports](docs/uml/modules.svg)

Modules by stage: each package holds the .hs modules of one stage, and a dashed arrow is a dependency (the package at the tail imports from the package at the head).

![Compile pipeline: the shared front end splits into the native backend and the Sol backend](docs/uml/pipeline.svg)

Compile pipeline: the shared front end, then the native backend (typed Core, SSA, assembly) and the Sol backend (erased Core, bytecode, optional JIT).

![Core data types: surface AST, checked types, typed Core, lowering plan, erased Core, SSA and Sol bytecode](docs/uml/core-types.svg)

Core data types: from the surface AST through checked types, typed Core, the lowering plan and erased Core to the SSA IR and Sol bytecode.

![Module system and hashing: use declarations, pin checking, BLAKE3 over the printed AST, the store and version history](docs/uml/module-hashing.svg)

Module system and hashing: how a module's BLAKE3 hash is computed from its pinned uses and its printed AST, and where it is written.

## Writing FP-RISC programs

Use the type or library function that matches the job. The
[full list in SKILL.md](SKILL.md#dont--write-instead) has examples and exceptions,
based on the [apps report](docs/2026-12-31-APPS-OVERUSED-FEATURES.md).
Import the std modules you use, such as `List = use "std/list".`.

| Don't | Write |
|---|---|
| Index or positionally update lists in a loop (`L.get`, `L.setAt`, `!`) | Linear `Vector 1` with `Vector.Lin.*`; `List.indexedMap` or a fold for sequential passes |
| Search lists by key with `L.find` | `std/sortedmap` or `std/map` |
| Use `L.member` or `L.unique` on growing sets | A `SortedMap` as a set; `L.unique` is quadratic |
| Rebuild a map at every step | Keep the map and use `SortedMap.alter` or `SortedMap.union` |
| Represent status, kind, mode or role as strings | `Type` variants, decoding external text once |
| Use integer flags and codes, or `-1`, `0` and `""` for missing values | `Bool`, variants and `Option` |
| Write list recursion by hand | `List.map`, `List.filterMap`, `List.fold`, `List.sum`, which the compiler can fuse |
| Write manual index loops or walk `L.range` | `List.foldRange`, `List.mapRange`, `List.indexedMap`, `String.codes` |
| Add wrappers that duplicate std | Direct calls to std |
| Mark finite recursion or a whole file `unsafe` | A termination measure or refinement; `unsafe` only on unbounded loops and FFI |
| Call `error` on bad input or failed IO | `Result` or `Option`, with `std/result`, `String.toInt` and `File.readText` |
| Append one element at a time (`acc + [x]`) | Cons (`x :: acc`), then `List.reverse`; or `List.concatMap` |
| Sleep and retry while waiting for IO | `Poller.awaitResult`, `Poller.awaitWritable` (`std/poller`), or `Clock.receiveWithin` |
| Pass long primitive tuples between modules | Named `Record { ... }` types |
| Build JSON as text by hand | `std/json`, such as `Json.render (Json.object [("file", Json.Text name)])` |
| State input requirements only in comments | Preconditions and `Refine` types |
| Concatenate strings repeatedly | `String.join` or `String.concat` |

Small constant lists can stay lists. Persistent vectors are right for shared
frozen snapshots, actors for concurrent state, `std/proc` for real external
tools, and environment reads at startup.

## Comments are part of the source

Each compiler module opens with a header, and the code below it carries its own
comments. Keep both when you edit, move, split or reformat code:

- The **intent header** says what the module is for, the invariants it holds and
  where it sits among its neighbours. Update it when those change; do not drop it.
- The **comments beside the code** hold what the code cannot show: why a pass does
  what it does, the soundness argument, what broke before, measurements. A header
  summarises them and does not replace them.
- A refactor moves a comment with the code it explains. Shorten one only when no
  reason, constraint or contract is lost. Delete one only when it is no longer
  true, and say so in the commit.
- Before pushing a refactor, read the comment lines the diff removes
  (`git diff --color-moved=dimmed-zebra`) and account for each.

The same holds for `runtime/`, `machine/`, `core/`, `std/` and `sol-vm/`. The
reasoning is in the [low-context programming proposal](docs/2026-12-09-LOW-CONTEXT-PROGRAMMING-PROPOSAL.md).

## VS Code extension

The FP-RISC/Sol extension lives in [`lsp/`](lsp/README.md). From that directory,
run `npm ci` and `npm run package`. The former shell release wrapper is archived.

## Scripting

Scripts around this project (build, test, release and other tooling) are written in [Sol](sol/SKILL.md), the scripting language of the FP-RISC toolchain, and run with `sol script.sol`. Write new scripts in Sol only: no new Bash or Python scripts. Bash and Python scripts already here stay until they are ported. This is about tooling scripts, not programs written in those languages.
