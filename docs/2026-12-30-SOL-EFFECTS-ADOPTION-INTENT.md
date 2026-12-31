# Use effects for IO in Sol scripts

Kind: intent, 30 December 2026, read against `2c0af7b8`. Nothing here is
built. The rest is proposed for Jack.

Amended the same day after a review that ran the two proposed wrappers on
a small script (compiler at `05678455`). The wrappers in §1 and §2 as
first written do not work; "Review findings" below says why, and §1, §2
and §4 carry the corrections.

[Direct calls with tracked effects](2026-12-31-DIRECT-CALLS-WITH-TRACKED-EFFECTS-INTENT.md)
(31 December, proposed) keeps the library work here and argues against the
codemod in §6.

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

## Where the tree stands

A static survey of all 48 hyperswine repos' default branches on 30
December 2026 found:

- 35 of 1,079 Sol files enable effects (49 Ethereum Solidity files in
  Playground left out). All 35 are in fprisc (24 files, 10 effect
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
is the number to cite for the 48-repo picture; the extra file here is
likely a tests or examples file the survey classified differently. No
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
  `bundle-identity-effects.sol`, `effects-scripts.sol`: mock handlers, no
  host files or child processes.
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

## Review findings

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

`Ops.live` with the signature below type-checks as written; the
`| effect IO` that `onLive` carries is not required.

## 1. A standard IO effect set, and one live wrapper

Promote what `ops.sol` already declares. Scripts that spawn tools, read
files, write files, or consult the environment should perform those
operations rather than call `Proc.*`, `readPath`, `writePath` or
`Env.get` directly.

Keep the current operations unless a port shows a hole:

| Effect | Operations today | Add only if a port needs it |
| --- | --- | --- |
| `Ops.Process` | `run : ProcessSpec String -> Result ProcessResult String` | `query`, class `observe`: a process that only answers a question (finding 2). Needed, not optional. Then streaming (`stream`) if `liveProcess` vs `streamProcess` stays a handler choice rather than two wrappers |
| `Ops.FileRead` | `readText`, `exists` | `readBytes` if a check needs exact bytes |
| `Ops.FileWrite` | `writeText`, `remove` | `mkdir` if ports keep shelling out for it |
| `Ops.Env` (new) | `get : String -> Option String`, `flag : Bool -> String -> Bool` (the default first, as `envSwitch` has it) | one truthiness rule, `Compiler.Switch` |
| `Ops.Clock` (new) | `monotonicMs`, `now` | only for scripts that today call `Sys.mtime` / `Clock.now` and need a frozen clock in tests |

Then one wrapper at `main`:

```
# proposed; not in the tree
Ops.live : (Unit -> a | effect Ops.Process, Ops.FileRead, Ops.FileWrite, Ops.Warning) -> a .
Ops.live k = handle
    Ops.Process.run spec -> Ops.liveProcess spec
  | Ops.FileRead.readText p -> Ops.transactionalRead p
  | Ops.FileRead.exists p -> exists p
  | Ops.FileWrite.writeText p s -> Ops.transactionalWrite p s
  | Ops.FileWrite.remove p -> Ops.transactionalRemove p
  | Ops.Warning.report msg -> Ops.logWarning msg
  in { k Unit }.
```

As written this wrapper fails finding 1. Two ways to fix it, for Jack to
pick:

- **Two wrappers.** `Ops.live` for `>` statements keeps the transactional
  file handlers and has no `Process` arm. `Ops.liveNow` for `>!` scripts
  handles writes with `writeNow` and removes with an immediate remove
  (the prelude has no `rmNow` today; it would be new), so
  a tool run next sees the file. Most build scripts want the second.
- **One wrapper, immediate.** `Ops.live` is always immediate and is only
  for `>!`. A script that wants its file writes rolled back handles
  `FileWrite` itself.

Either way `Ops.live` gains a `Process.query` arm (the same
`Ops.liveProcess`), and the helpers that ask rather than act
(`Ops.queryCommand`, `Ops.testPath`) perform `query`, not `run`.

Capabilities (finding 4): say in `ops.sol` whether the live helpers stay
on the token-free primitives, and so do not run under `sol --sandbox`,
or take a `Cap.Proc` / `Cap.Fs` coeffect and use the token forms. The
second makes `Ops.live` usable in a sandboxed script and is the better
fit, but it adds a `with` at every entry.

`linux-archive.sol`'s `onLive` already has this shape for `Process` and
`Warning`. The 21 `handle Ops.Process.run` copies in this tree become
`Ops.live`. A script that must stream keeps `Ops.streamProcess` as the
handler body, or `Ops.live` grows a streaming twin. Handler abstraction
(`onHost k = handle ... in { k Unit }`) has worked since 3 December; the
wrapper is a library function, not a language change.

Mutation classes stay as declared: file operations are `| txn`,
`Process.run` is `| irreversible`. A `>` statement that performs
`Process.run` is still refused; process scripts keep `>!`.

## 2. Dry-run and logging handlers

The P4 build is the pattern: the body performs `Cmd.run`; the entry
picks the live handler or the printer. After the standard set exists,
the same script can dry-run `Process` and `FileWrite` without a
board-specific `Cmd`:

```
# proposed dry-run handler
Ops.dryRun k = handle
    Ops.Process.run spec -> (print "{spec}"; Ok (ProcessResult 0 "" ""))
  | Ops.FileWrite.writeText p _ -> (print "write {p}"; Ok Unit)
  | Ops.FileWrite.remove p -> (print "remove {p}"; Ok Unit)
  | Ops.FileRead.readText p -> Ops.transactionalRead p
  | Ops.FileRead.exists p -> exists p
  | Ops.Warning.report msg -> print msg
  in { k Unit }.
```

As written this handler fails finding 2. With `Process.query` in the
set, the dry run adds one arm, `Ops.Process.query spec -> Ops.liveProcess
spec`: questions are still asked of the host, and only `run` is printed.
A script whose question depends on something an earlier `run` would have
made (a file a compiler writes, then `test -f`) still gets the host's
answer, not the dry run's; such a script names the expected answer
itself or is not dry-runnable. Say that where the handler is documented.

A logging handler calls the live operation and prints the argv or path.
Release scripts (`linux-archive.sol`, the bundle tools) already install
live handlers at each `stage`; a `--dry-run` flag on those scripts would
swap `Ops.dryRun` in, the way the P4 entry already does.

`sol --dry-run` stays the transaction dry run. Document the two in one
place so a script author does not expect the VM flag to skip `>!`
process launches.

## 3. Mock and record handlers for checks

`effects-scripts.sol` already runs the P4 dry run and `toolchain-elf` on
a fixture, with no `readelf`. `bundle-hash-effects.sol` answers
`FileDigest`, `Process` and `FileRead` from a table. The same shape
lets a firmware check run with no QEMU and no binutils:

```
# tests/sol-checks/bare-metal.sol today (lines 19, 77-79)
have tool = ProcessResult code _ _ = H.call ["sh","-c","command -v {tool}"] [] 5000; code == 0.
...
missing = List.filter (fn t -> not (have t)) ["riscv64-unknown-elf-gcc","qemu-system-riscv64","qemu-system-riscv32"];
if missing == [] then check Unit
else if H.envOr "CI" "" == "" then print "bare metal: SKIPPED, no {missing}" else error "bare metal: CI has no {missing}".
```

After, the check performs `Host.have` and `Host.tool`. The live handler
is today's `command -v` and `Proc.runNow`. The mock handler records each
argv and returns the canned `ProcessResult` the assertions need
(`BARE METAL BOOTS`, the map-send line, and so on). CI still runs the
live handler when the tools are present. A review environment without
QEMU runs the mock and still sees whether the script asked for the
right commands.

The mock must match the whole argv, not its first word (finding 5), and
a mocked run must not print the line a live pass prints: it reports
"MOCKED: asked for N commands", so nobody reads it as "the firmware
boots".

A record handler is the live handler plus a log of every perform. Where
that log lives is open: a handler has no state of its own, so the helper
either appends to a file as it goes or threads the log through the
callback's result. Replay
feeds that log back as the mock table. That is enough to freeze a
release script's expected commands without checking in QEMU output.

Do not mock `fpr` itself in the first cut: compiling is the thing under
test for many checks. Mock the tools the check cannot assume (`qemu-*`,
`riscv64-unknown-elf-gcc`, `readelf`, `esptool`).

## 4. Coeffects for configuration; one Env effect

`build.sol` (P4) already puts the settings record in `Conf` and reads it
with `get Conf`. `tangnano20k/build.sol` does the same with `BuildEnv`.
Both still call `B.setting` / `Env.get` while filling that record, and
`build.sol` still runs `Proc.runNow ["test","-d",...]` beside `Cmd`.
The coeffect is the right place for roots, tool paths and flags. Fill
it once at the entry, from argv and from one Env handler.

Proposed Env operations:

```
Env = Effect {
  get : String -> Option String | observe,
  flag : Bool -> String -> Bool | observe
}.
```

`flag` takes the default first, as `envSwitch` does (finding 3). The
rule itself lives in Haskell. The live handler needs it in Sol: add a
prelude primitive `Env.switch : Bool -> String -> Bool` that calls
`envSwitch`, so there is one copy of the rule. Writing it again in
`ops.sol` would be the second copy the audit set out to remove.

`flag` uses `Compiler.Switch`: `1`/`true`/`yes`/`on` are true,
`0`/`false`/`no`/`off` are false, empty or missing is the default,
anything else is an error naming the variable. That is the rule the
audit asked for in item 3, applied to Sol scripts. `H.full` today is
`envOr "FPR_CHECK_FULL" "0" == "1"`, and the P4 build uses
`C.setting "P4_BLE_SAMPLE" "0" == "1"`. Both become `perform Env.flag False NAME`.

A mock Env handler is a list of pairs. Checks that today set
`FPR_CHECK_FULL=1` in the child environment can instead install that
list.

Clock is the same idea with less urgency. Tests that need a frozen
instant install a constant handler; live runs call `Sys.uptimeMs` or
`std/clock`.

## 5. Lower friction, without changing the 1.0 default

Leave `profile sol, effects.` as the opt-in. Two cheaper steps:

- A repo that wants every `.sol` file to be able to perform sets
  `profile = "sol, effects"` in `fpr.toml`. Files that write
  `profile sol.` still turn the feature off. Document this next to the
  Sol skill; the mechanism is already there.
- Keep named effects experimental through 1.0-rel, as decided on 8
  December. Suggested criteria for leaving experimental, all of them
  required:
  1. The perform-cost measurement in §6 is recorded, and a handled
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

## 6. Plan and order

**First, measure.** What a handled `perform Ops.Process.run` costs
against a direct `Proc.runNow` of the same argv, on this Sol, interpreter
and JIT. Also a handled `FileRead.readText` against `readPath`, and a
tight loop of a pure handled effect against a direct function call, so
the handler-record overhead is visible apart from process spawn. Report
wall time. The VM here did not print bytecode steps. The
`compiler/Effects.hs` comment ("zero continuation overhead") is a
lowering claim, not a measurement.

Measured on 30 December 2026 on this Linux x86-64 host (4 cores),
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

**Then ship the library.** Standard effects (promote `ops.sol`, add
`Process.query`, `Env` and, if wanted, `Clock`), `Ops.live` in the form
chosen in §1, `Ops.dryRun`, a logging handler, and a mock/record helper.
Checks: live wrapper covers every operation; a script that writes a file
and then runs `cat` on it in one `>!` statement passes under the live
wrapper; under the dry run a `query` still answers from the host; dry-run of the P4 build still prints 19 commands; a mock
`bare-metal` run records the QEMU argv and never looks for the binary.

**Then a codemod.** Rewrite direct `Proc.runNow` / `query` /
`streamNow` / `pipeline` / `start` and `sh` calls to `perform
Ops.Process.run`, add the profile line, install `Ops.live` at the
entry. Start with fprisc, then qos. Skip Playground duplicates. Leave
a call direct when it is the live handler body itself, or when the
script is a one-shot with no dry-run, mock or config story (the 3
December port of `toolchain-release.sol` gained nothing). `sh` becomes
`Process.run` of `["sh","-c",...]` only where the script already meant
the shell; prefer argv.

qrepo already uses effects in 11 files; fold its `Process` declaration
into `Ops.Process` if the operations match.

`.fpr` applications are a separate question (see below). Do not rewrite
`std/` as part of this.

### Acceptance

- The measurement above is repeated on a second host, and the file-read
  row is settled. This page records one Linux x86-64 host.
- `Ops.live { ... }` (or the function form the library actually ships)
  replaces the copied `handle Ops.Process.run` wrappers in fprisc's
  bundle, install, tangnano and linux-archive scripts.
- `tests/sol-checks/effects-scripts.sol` still passes. A new check runs
  one firmware or QEMU script under a mock handler with those tools
  absent from `PATH`.
- `Env.flag False "FPR_CHECK_FULL"` refuses `=maybe` by name. `=1` and
  `=true` both enable; unset gives the default.
- A write followed by a process that reads it, in one `>!` statement,
  passes under the live wrapper. `Ops.testPath "-d"` on a missing
  directory is False under the dry run.
- The codemod's first PR is fprisc only, and lists every remaining
  direct `Proc.*` / `sh` with a reason.
- Named effects are still opt-in. No change to `profileDefaults`.

### Open questions for Jack

1. **Naming.** Keep `Ops.Process` / `Ops.live`, or shorter names
   (`Process`, `live`) in a new `sol/lib/io`? Existing scripts already
   say `Ops.`.
2. **Which operations.** `Process.query` is needed (finding 2). Beyond
   it, does the standard set need `stream`, `pipeline` and `start`? `FileRead` today has no
   `readBytes`. `FileWrite` has no `mkdir`.
3. **Default-on criteria.** Are the five criteria in §5 the right gate,
   and what slowdown factor is acceptable given the first measurement
   (process calls within 2%, a pure handled call about 1.3× to 1.4×)?
   Does default-on wait until after 1.0-rel regardless?
4. **Profiles and layers.** Should `profile = "sol, effects"` in
   `fpr.toml` apply to `.sol` files only, given
   [the compiler-version intent](2026-12-25-COMPILER-VERSION-INTENT.md)
   rule that `.sol` files stay outside the package unless
   `include_sol`? Today `[project] profile` already reaches `.sol`
   files. The compiler-version intent would stop that unless
   `include_sol` is set.
5. **`.fpr` apps.** Should Base programs follow with the same IO
   effects, or keep `std/file`, `std/proc` and `std/os` as they are?
   `std/effect.fpr` already serves effectful traversals. Native
   handlers exist. The survey found almost no `.fpr` handlers outside
   tests.
6. **Mixed contracts.** A port that still calls `Env.get` beside
   `perform` shows `IO` in an inferred contract
   ([script ports](2026-12-03-EFFECTS-SCRIPT-PORTS.md) §2.4). Route
   every host read through an effect, or accept `IO` on scripts that
   have not finished moving?
7. **`sh`.** Ban it in new scripts once `Process` is the path, or keep
   it as the scripting convenience the prelude documents?
8. **Live writes.** Two wrappers (`Ops.live` transactional, `Ops.liveNow`
   immediate) or one immediate wrapper (§1)?
9. **Capabilities.** Do the live helpers take `Cap.Proc` / `Cap.Fs`, or
   stay on the token-free primitives and outside `--sandbox` (§1)?
