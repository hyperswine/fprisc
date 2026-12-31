# Use effects for IO in Sol scripts

**Sol** is the scripting profile of FP-RISC. Sol scripts use the `.sol`
file extension and run with `fpr sol`.

Intent, 30 December 2026. The survey and original findings below describe
the pre-adoption tree. M1–M3 add a tested, opt-in library in
[ops.sol](../sol/lib/ops.sol) and the runtime support described below.
M4–M6 remain proposed. No consumer migration or change of default is implied.

[Direct calls with tracked effects](2026-12-31-DIRECT-CALLS-WITH-TRACKED-EFFECTS-INTENT.md)
(31 December, proposed) keeps the library work here and argues against
rewriting direct calls to `perform` across the tree (the codemod this page
first proposed). Its labels are built:
[Built-in labels for raw I/O](2026-12-31-IO-LABELS.md).

The named effects surface is already in the compiler. Sol scripts still
talk to the host with `Proc.runNow`, `sh`, `Env.get` and `readPath`. This
page proposes using the existing effects and handlers for that IO, so a
script can dry-run, log, or run without a toolchain by swapping the
handler at `main`.

Related: [effects proposal](2026-12-02-EFFECTS-PROPOSAL.md) (implemented),
[script ports](2026-12-03-EFFECTS-SCRIPT-PORTS.md),
[scripts amendment](2026-12-03-EFFECTS-SCRIPTS-AMENDMENT.md),
[v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md) §1.2 (named effects
stay experimental; Sol opts in),
[inconsistency audit](2026-12-30-INCONSISTENCY-AUDIT.md) item 3 (env-var
truthiness).

## Historical baseline

A static survey of all 48 hyperswine repos' default branches on 30
December 2026 excluded 49 files in Playground that shared the `.sol`
extension but were written in another language.

- 35 of 1,079 Sol files enable effects. All 35 are in fprisc (24 files, 10 effect
  declarations, 54 performs, 33 handlers) and qrepo (11 files, 1
  declaration, 33 performs, 10 handlers). 43 handler sites in total, many
  of them identical wrappers around a live process runner. Twenty other
  repos with Sol scripts (coscad, qos, Playground, terra-ii, simple-risc,
  pcb-planner, phantasm, cofab, …) use none. No surveyed `fpr.toml`
  enables effects.
- Among the 1,044 Sol files without effects, 226 make 507 direct process
  calls (`Proc.runNow`, `Proc.query`, `Proc.streamNow`, `Proc.pipeline`,
  `Proc.start`, `sh`).
- `.fpr`: 24 of 2,527 files enable effects, 27 handlers, nearly all in
  fprisc `tests/`. `std/` has `std/effect.fpr` and `std/txn.fpr` with no
  handlers. `examples/` has none.

A recount of this tree at `2c0af7b8` finds 25 fprisc `.sol` files with
`profile sol, effects.` or `unsafe sol, effects.`, 10 `= Effect {`
declarations, and 21 copies of `handle Ops.Process.run`. The survey's 24
belongs to the original cross-repository survey. The difference has
not been reconciled. No
root `fpr.toml` in this repo enables effects. The two manifests under
`tests/layer-gate/` set `profile = "base"` and `profile = "extbase"`.

Effects stay off unless a file (or its project default) lists them.
`compiler/Frontend/Normalize.hs` `profileDefaults` returns `[]` for every
profile, Sol included. A comment a few lines down still says "Sol has the
`effects` feature without saying so"; that comment is stale. The 8
December amendment reversed the 4 December default.

Syntax, as it ships: opt in with `profile sol, effects.`; declare
`Name = Effect { op : T }.`; `perform Name.op ...`; `handle Name.op ... ->
... in { ... }`; `forward`; coeffects `Name = Coeffect T.` and `with ...
as ... in`. `compiler/Effects.hs` checks the contracts, then lowers
coeffects and handlers to hidden arguments and handler records. A
non-exiting handler resumes with no continuation. An exiting handler
lowers through a tagged `Result`.

Good uses already in the tree:

- `machine/builtin/esp32p4/baremetal/build.sol`: a `Cmd` effect; `--dry-run`
  swaps the handler (lines 104–106). The dry run prints 19 commands (23
  with `P4_FLASH_CHECK=1`) and creates nothing
  (`tests/sol-checks/effects-scripts.sol`).
- `tools/sol-bundle-hashes.sol` lines 30–35: `FileDigest`, `Process` and
  `FileRead` handlers at the entry.
- `tests/sol-checks/bundle-hash-effects.sol`,
  `bundle-identity-effects.sol`, `effects-scripts.sol`: fixture handlers. The last check also
  launches the compiler and the P4 script in real child processes.
- qrepo `tests/harness.sol`: `QrBin` coeffect and a `Process` effect
  (from the survey; not re-read here).

`sol --dry-run` is a different thing. It runs each `>` statement and
commits nothing, and it stops at the first `>!`. Build and check scripts
that spawn processes already use `>!`, so the VM flag does not give them
a dry run. The P4 build's handler does.

Review environments have repeatedly been unable to run firmware and QEMU
checks for lack of binutils, QEMU or `fpr`. `tests/sol-checks/bare-metal.sol`
skips unless `riscv64-unknown-elf-gcc`, `qemu-system-riscv64` and
`qemu-system-riscv32` are on `PATH`. A mock handler would let the same
check record the commands and return canned output.

## What the proposals got wrong

Checked against `sol/lib/ops.sol`, `compiler/Effects.hs`,
`std/effect.fpr`, and the Sol lowering path in `sol-vm/Sol/Main.hs`.

1. **`FileWrite` is already in `ops.sol`.** The library declares
   `FileRead` (`readText`, `exists`), `FileWrite` (`writeText`, `remove`),
   `Process` (`run`), `Warning`, `FileConflict` and `ProcessFailure`. It
   already has live, dry-run and fixture helpers (`liveProcess`,
   `streamProcess`, `transactionalRead` / `Write` / `Remove`,
   `dryRunWrite`, `fixtureRead`, `mockProcessFrom`). What it does not
   have is one wrapper that installs the live handlers. Callers write
   `handle Ops.Process.run spec -> Ops.liveProcess spec` themselves.
   `tools/linux-archive.sol` has `onLive`; `tools/toolchain-elf.sol` has
   `onHost`. Those are the pattern to promote, not a new `FileWrite`.
2. **Env and Clock are not missing as host APIs.** Sol already has
   `Env.get` / `Env.all`, `Sys.mtime`, `Sys.uptimeMs`, and `std/clock`.
   Scripts wrap `Env.get` as `setting` or `envOr` and then invent a
   truthiness rule (`== "1"`, `!= "0"`, empty means unset). The compiler
   and Sol VM now share `Compiler.Switch` (`1`/`true`/`yes`/`on` or
   `0`/`false`/`no`/`off`; empty is unset; anything else is refused).
   The proposal is to put that rule on one Env effect, not to invent
   clock or env from scratch.
3. **Per-repo opt-in in `fpr.toml` already works.**
   `compiler/Frontend/ProjectProfile.hs` reads
   `profile = "sol, effects"` under `[project]` and applies it to files
   with no profile line. `docs/2026-09-19-PROFILES.md` documents
   `profile = "base, effects"`. No surveyed manifest uses it. A new
   tooling key is unnecessary unless Jack wants effects on for `.sol`
   files while `.fpr` files stay off, which the current key cannot say.
4. **Making effects the Sol default would reverse a 1.0 decision.** The
   8 December goal amendment keeps the named surface experimental
   through 1.0-rel and requires Sol to opt in. Criteria for leaving
   experimental can be written now; turning the default on before
   1.0-rel needs Jack to reopen that amendment.
5. **`std/effect.fpr` is the right library for effectful traversals, and
   it has no handlers.** `List.map` still refuses an effectful callback
   unless the script uses `Effect.traverse` / `Effect.each`. Ports that
   stay on `List.map` will keep hitting that.

## Review findings before M1

Each was checked by running the proposal, or against the tree.

1. **A queued write and an immediate process do not mix.** `Ops.live` as
   first written handles `FileWrite.writeText` with
   `Ops.transactionalWrite`, which queues the write until the statement
   commits, and `Process.run` with `Ops.liveProcess`, which runs now. A
   script that writes a file and then runs a tool that reads it, in one
   statement, stops:

   ```
   *** SOL PANIC: [cat, .../conf.txt]: Proc.runNow "cat" ".../conf.txt" runs NOW,
   but this transaction has 1 queued effect(s) that only happen at commit:
         write .../conf.txt
   ```

   Build scripts do exactly this.
   [Sharp edges](2026-12-04-SOL-EFFECTS-SHARP-EDGES.md) §1 recorded the
   same trap for bytes.
2. **A dry run that answers every process with exit 0 and no output gives
   wrong answers to questions.** Under `Ops.dryRun` as first written,
   `Ops.queryCommand ["git","rev-parse","--short","HEAD"]` returned `""`
   and `Ops.testPath "-d" "/no/such/dir"` returned True. The P4 dry run
   works because `Cmd.run` returns Unit and the build's reads
   (`isDirectory`, the settings) stay outside the effect.
3. **`Env.flag : String -> Bool` has no default.** `envSwitch` in
   `Compiler.Switch` takes one (`SOL_CACHE` is on unless set,
   `FPR_CHECK_FULL` off). `Compiler.Switch` is also Haskell only: a Sol
   script has no primitive for the rule.
4. **Capabilities were left out.** `Cap.Proc` and `Cap.Fs` tokens, grants
   and `sol --sandbox` already decide who may spawn and write
   ([capabilities amendment](2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md)).
   The live helpers call the token-free primitives, which `--sandbox`
   refuses.
5. **`mockProcessFrom` matches the first word of argv only.** It cannot
   tell "asked for the right QEMU command" from "asked for QEMU". Record
   and replay also need a place for a handler to keep its log, which no
   helper has today.

## M1. Keep mutation contracts explicit

Handler coverage is exhaustive. Adding a method to `Process` would break
every existing run-only handler. Keep the original effects intact.

| Operation | Class | Live implementation |
| --- | --- | --- |
| `Process.run` | irreversible | `Proc.runNow` through `liveProcess` |
| `ProcessQuery.query` | observe | `Proc.query` |
| `FileRead.readText`, `exists` | txn | transactional reads |
| `FileWrite.writeText`, `remove` | txn | `writePath`, `rm` |
| `FileWriteNow.writeText`, `remove` | irreversible | `writeNow`, `Fs.removeNow` |
| `Env.get`, `Env.flag` | observe | `Env.get`, `Env.switch` |
| `Clock.monotonicMs` | observe | `Sys.uptimeMs` |

An observe arm cannot use `liveProcess`. A transactional arm cannot use
`writeNow`. The checker follows references in helper bodies and excludes
formal parameters that shadow unrelated top-level definitions. The runtime
still rejects immediate actions after queued writes. An immediate file
removal checks pending work and invalidates the transactional read on success.

## M2. Choose a live handler at the entry

```sol
profile sol, effects.
Ops = use "sol/lib/ops".
version : Unit -> Result String String | effect Ops.ProcessQuery.
version _ = Ops.askCommand ["git","rev-parse","--short","HEAD"].
> print (Ops.live version).
```

Use `Ops.live` for transactional files in `>`. Use `Ops.liveNow` for
immediate builds in `>!`. Both supply reads, warnings, settings, time and
queries. Only the latter supplies running commands and immediate writes.
A build that writes a config and immediately runs a tool on it must use
`FileWriteNow`. These writes cannot be rolled back. Use the narrower
`withProcesses` and `withSettings` when combining policies, or install
individual handler arms. Keep custom streaming, pipelines and jobs distinct.

Prefer `askCommand` and `pathMatches` for new queries. Both preserve failures
as Results. A predicate exit of 1 means false. Legacy `queryCommand` and
`testPath` still perform `Process.run` for compatibility and must be migrated
before relying on a dry run. Query classification is a promise by the
author. Arbitrary executables can still write.

The standard live adapters use token-free calls. Under `--sandbox` supply
explicit capability handlers for restricted operations. Both query forms
now check the process grant boundary, with `Proc.queryWith` available for
an authorized executable. `Fs.removeWith` checks the filesystem token.
Handlers confer no additional privileges. A handler is not a security boundary.

Read configuration once into a coeffect at entry. Host `Env.get` and
the effect return `Result EnvValue String`, distinguishing missing, empty
and failed reads. `flag` takes the default first and returns
`Result Bool String`. Live `Env.switch` and fixture `Env.parseSwitch` use
`Compiler.Switch.switchValue`. Missing or empty uses the default. Accept
1/true/yes/on and 0/false/no/off case-insensitively. Reject other values
by variable name without echoing their contents. Preserve existing
consumer semantics until each migration has tests for changed spellings.

## M3. Choose a test policy explicitly

- `Ops.dryRun` prints operation labels and suppresses both write families
  and action processes. Reads, trusted queries, switches and time are live.
  It supplies synthetic success with empty output for actions. A script
  that needs those outputs or read-after-write must use fixtures or run
  live. VM `sol --dry-run` still stops at the first immediate statement.
- `Ops.logging` runs the immediate policy and buffers operation names
  until successful completion. Warning text, file contents, paths, argv
  and outputs stay out of these labels. Direct IO and child diagnostics
  are outside that guarantee.
- `Ops.mock tape files env tick callback` uses immutable snapshots,
  discards writes and reports `MOCKED`. Only performed operations are
  intercepted. Never treat a mocked result as firmware or hardware evidence.
- `Ops.record callback` returns the live answer and an ordered process
  trace. It retains exit status, blanks stdout/stderr and replaces errors
  with a fixed message. Use `recordWith` and an explicit pure projection
  to preserve reviewed outputs for output-dependent branches. Review any
  data before saving it. There is no implicit disk log.
- `Ops.expectRun` and `Ops.expectQuery` construct fixtures. `Ops.replay`
  and `mock` compare operation, argv, cwd, ordered environment overrides,
  stdin and timeout in order, including repeated requests. Missing, wrong
  or unused events fail the check. Keys hash length-framed UTF-8 fields.
  Fingerprints are guessable for low-entropy inputs. Ambient environment,
  filesystem and time are outside the process trace. Replay selects the
  recorded answers only. Never use executable-only `mockProcessFrom` to
  verify a command line.

The VM owns independent in-memory traces per statement attempt. Closing
consumes a trace. A retry drops unfinished traces. The typed event list
can be passed to another callback. Keep traces small. The list-based
replay cursor is intended for script checks, not long-running telemetry.

### Regression checks

Run [ops-handlers.sol](../tests/sol-checks/ops-handlers.sol) with the
compiler built from this checkout. It is registered in the push suite.

```sh
./fpr sol tests/sol-checks/ops-handlers.sol
SOL_JIT=0 ./fpr sol tests/sol-checks/ops-handlers.sol
```

Both modes exercise committed files, same-statement write → cat → remove,
real queries during planning, mock snapshots, ordered repeated requests,
redaction and replay. Child scripts check handler class errors, transaction
restrictions, sandbox denials and grants, mismatched or unused events, and
expired trace handles. Keep the existing P4, bundle and lowering checks
alongside this suite. The P4 checks exercise its own handler until M4.

## Adoption gates

Keep `profile sol, effects.` as the file-level opt-in.

- A repo that wants every `.sol` file to be able to perform sets
  `profile = "sol, effects"` under `[project]` in `fpr.toml`. This also
  affects unprofiled native files. In mixed projects prefer explicit
  profiles. Files that write
  `profile sol.` still turn the feature off. Document this next to the
  Sol skill; the mechanism is already there.
- Keep named effects experimental through 1.0-rel, as decided on 8
  December. Suggested criteria for leaving experimental, all of them
  required:
  1. The perform-cost measurement below is recorded, and a handled
     `Process.run` is within a stated factor of `Proc.runNow` on the
     same argv (the factor is Jack's to pick after the measurement).
  2. The standard effects, `Ops.live`, `Ops.dryRun` and a mock helper
     ship, with checks that fail if a live wrapper is missing an
     operation.
  3. fprisc and qos have rewritten their direct `Proc.*` / `sh` calls
     in the scripts the daily checks run, or listed the ones that stay
     direct and why.
  4. Diagnostics for a missing handler name the effect, the operation
     and the entry that should have installed it.
  5. Jack reopens the 8 December amendment if the default is to change
     before 1.0-rel. After 1.0-rel, default-on is a 1.x decision.

A project default is not the same as a language default. The first can
happen now. The second waits.

## Measurement baseline

**First, measure.** What a handled `perform Ops.Process.run` costs
against a direct `Proc.runNow` of the same argv, on this Sol, interpreter
and JIT. Also a handled `FileRead.readText` against `readPath`, and a
tight loop of a pure handled effect against a direct function call, so
the handler-record overhead is visible apart from process spawn. Report
wall time. The VM here did not print bytecode steps. The
`compiler/Effects.hs` comment ("zero continuation overhead") is a
lowering claim, not a measurement.

Originally measured on 30 December 2026 on a Linux x86-64 host (4 cores),
`fpr 0.25.0-dev` built from `2c0af7b8` with GHC 9.8.2 and `cabal build
exe:fpr -j2`. Each figure is the median of 9 runs after one warmup.
Startup of a one-line `print` script was 13.8 ms with the default JIT
and 17.0 ms with `SOL_JIT=0`. Net times subtract that median.

| Comparison | Loop | JIT default, direct | JIT default, handled | `SOL_JIT=0`, direct | `SOL_JIT=0`, handled |
| --- | --- | --- | --- | --- | --- |
| `Proc.runNow ["true"]` vs handled `Process.run` | 400 | 1,386 ms (3,465 µs/op) | 1,404 ms (3,511 µs/op), 1.013× | 1,495 ms (3,738 µs/op) | 1,510 ms (3,775 µs/op), 1.010× |
| `readPath` vs handled `FileRead.readText` | 20,000 | 356 ms (17.8 µs/op) | 312 ms (15.6 µs/op) | 344 ms (17.2 µs/op) | 451 ms (22.6 µs/op), 1.313× |
| direct `add1` vs handled `Tick.add1` | 2,000,000 | 599 ms (0.299 µs/op) | 850 ms (0.425 µs/op), 1.420× | 617 ms (0.308 µs/op) | 830 ms (0.415 µs/op), 1.345× |

Spawning `true` dominates: a handled process call is within 2% of a
direct one on this host. A pure handled operation costs about 1.3× to
1.4× a direct call in these loops. The file-read comparison is noisy:
under the default JIT the handled runs came out faster than the direct
ones, which is not a real speed-up (the nine-run ranges overlap). With
`SOL_JIT=0` the handled reads were 1.3× the direct ones. Treat the read
row as unresolved until a quieter machine repeats it. These are
wall-clock numbers from one host, not a ratchet.

## Remaining milestones

- **M4. Port representative consumers.** Compare the P4 plans (19 and
  23 commands, no build outputs), Linux archive stages and bundle checks.
  Keep real compilation and live integration tests. The bare-metal Sol
  check invokes `make`. Mocking it verifies make arguments only. QEMU argv
  is owned by the Makefile and needs a separate planner or integration
  check. Preserve separate live, mocked and skipped outcomes.
- **M5. Repeat the benchmark on ARM.** Record compiler revision, hardware,
  warm-up, raw medians and dispersion with JIT on and off. Revisit file
  reads and agree on a regression budget before broad adoption.
- **M6. Audit before rewriting.** Start with a report. Only suggest automatic
  conversion of exact immediate captured `Proc.runNow` calls after checking
  error and result types, handler scope, capabilities and statement mode.
  Leave deferred `sh`, queries, streaming, pipelines, jobs, token calls,
  handler bodies and mixed contracts for manual review. Preserve cwd, env,
  stdin, timeout, exit policy and scheduling. Compare observable behavior
  before expanding to QOS or qrepo.

Keep project-wide defaults separate from a future Sol-only default in
mixed native/Sol projects. Open decisions include the adoption threshold,
a capability-aware write adapter and whether ports need a persistent trace
format. No migration of native applications or `std/` is proposed here.
