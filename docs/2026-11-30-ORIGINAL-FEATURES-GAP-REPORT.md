# Original features gap report: WCET, preconditions, parMap, FPRLive, Sol and QOS (30 November 2026)

Kind: assessment and prioritized roadmap; it changes no code. Bases read on 30
November 2026, AEDT (UTC+11): fprisc main `386b707`, qos `8d649db`, simple-risc
`7a54f77`, terra-ii `5ed3398`, inventory `cd438dc`, grapher `e0b940d`. Designs
labelled proposal are not claims about the tree.

**Status note (8 December 2026).** This body is a 30 November assessment and
is not rewritten. Later facts and the [v1.0 goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md)
supersede several rows: `List.parMap` and `Vector.parMap` now exist (the
"zero implementations" / "Missing" line is stale); 1.0 ships `| work` /
`| alloc` / `| live`, and a board-falsifiable WCET (including Sol bytecode)
is 1.x, not a 1.0-rel exit criterion; FPRLive / Server.qa / Native Main are
not language-freeze gates; Lean 4 is not a gate for wrappers; Layer 2
automatic `map` / `fold` remains deferred. Preconditions (`require`, `len`
atoms) and Git wrappers have also moved since 30 November; see the living
v1 pages rather than the glance table below.

WCET, preconditions and parMap were meant to be headline features and still do
not feel like it. The machinery exists as accounting, contracts and design
docs. What is missing is a bound a board can falsify, a guard you can drop into
ordinary code, and a `parMap` you can call. Those three, plus a LAN dashboard
over the ESP32 ports already in tree, are the shortest path back to the
original pitch.

## Status at a glance

| Area | Intent | Today | Blocker |
|---|---|---|---|
| WCET | Always-on type-system bounds on cached SDRAM simple-risc | Partial | Abstract ops times placeholder `ns_per_op 1.3`; no cycle model |
| Preconditions | Refinement-like contracts; `Option` or a proved guard, never a silent trap | Partial | No `require` helper; no `len` atom (decided, not built) |
| parMap | Ergonomic data-parallel map/fold across harts | Missing | 15 November design only; zero implementations |
| FPRLive / IoT | LiveView apps and simple LAN device manage-and-log | Partial | Live and ESP32 exist; no registry, discovery or dashboard |
| Sol formal + wrappers | A clear semantics; `Git.push` and friends in the transaction model | Partial | Written semantics, no Lean; Git wrappers exist |
| QOS apps | Complex MVU apps on Portable and Main | Partial | Terra II and shell apps; thin desktop API |
| Terra II | Positional card game, later a 4X/RTS in the same universe | Partial | Playable V1 cut; four factions, two not selectable |

## WCET, including Sol bytecode

### Original intent

The 29 August 2026 QOS review already named "WCET-composed std" as one of the
project's core ideas. The 1 November roadmap, with Jack's decisions the same
day, made that concrete:

> Reference WCET target: the cached SDRAM simple-risc configuration. WCET is
> not a profile. It always exists and lives in the type system with the
> existing `| work f <= ...` syntax.
>
> — [2026-11-01-RELIABILITY-CORRECTNESS-WCET-ROADMAP.md](2026-11-01-RELIABILITY-CORRECTNESS-WCET-ROADMAP.md), decisions

The 7 November follow-up kept those decisions and set the first useful
end-to-end result: one bounded message-processing callback, with checked input
sizes, stack and heap admission, and a cycle bound for a frozen Tang Nano 20K
configuration ([2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md](2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md)).
Analysis was to be IPET over the selected instruction stream, then a board
check with `mcycle` that fails if observed time exceeds the bound. The Sol VM
was proposed only as a reference interpreter for correctness, not yet as a
WCET target.

### Today

- `compiler/Cost.hs` (1,270 lines) derives symbolic `work` / `alloc` / `live`
  equations from Core. Recursion is bounded only by verified `measure`s.
  Unknowns stay visible as ω (`Cost.hs:3-29`).
- Signatures already take `| work f <= ...` and `| alloc f <= ...`.
  `std/list.fpr:114` is a worked example. About 81 such annotations sit in 16
  std and core files. The LSP resource hover agrees with the CLI
  (`lsp/test/resource-inference.js`).
- `compiler/Codegen/Bounds.hs` reports `native-insns-v1`: the longest
  selected-instruction run between safepoints. It is not elapsed time, and
  calls into C are counted but not costed (`Bounds.hs:1-16, 47-51`).
- `compiler/Manifest.hs` turns abstract ops into time by multiplying a
  supplied `ns_per_op`. The shipped test manifest is explicit that the numbers
  are placeholders: `ns_per_op 1.3` and `assume "single hart, no cache model,
  no interrupts"` (`tests/manifests/host.fprt:1-11`).
- simple-risc still has no published per-instruction worst-case table. Exact
  BRAM cycle counts and measured averages exist in docs; the cached SDRAM
  miss, refresh and clock-crossing bound does not.

This is the same verdict as 1 November: a resource-accounting system, not a
WCET analysis. No IPET pass, no cache must/may model, no `fprisc-81` target
file, no board job that compares `mcycle` to a bound.

### Gap

A declared `work` bound cannot be judged in cycles on the reference board.
QOS admission and Sol script budgets have nothing trustworthy to consume. The
7 November Phase 2 (freeze the target, executable cycle model, program-level
IPET, physical qualification) is still open. The 1 November Sol "reference
mode" also remains a proposal.

### Proposal: Sol WCET on bytecode and a known platform

Proposal, not in the tree. The Sol instruction set is already small enough to
cost directly. `sol-vm/Sol/Bytecode.hs:41-63` has sixteen constructors:
`LoadI`, `LoadS`, `Move`, `Arith2` (ten operators), `Jmp`, `Jz`, `Call`,
`TailCall`, `Apply`, `MkPap`, `Ret`, `Mk`, `TagEq`, `Proj`, `ErrI`, and
`HCall` into the Haskell host.

1. **Pin the platform.** A manifest names the `fpr` version, the VM (JIT off),
   the host ISA and OS, and a measured per-opcode cost table in nanoseconds or
   cycles. Same shape as `tests/manifests/host.fprt`, but the prices are
   measured, not supplied.
2. **Measure each opcode on that pin.** A microbench loop per `Instr` /
   `ArithOp`, plus a separate table for a short allow-list of pure `HCall`
   prims. Anything else, including all IO, is ω.
3. **Bound the bytecode CFG.** Reuse the `Codegen.Bounds` idea: longest path
   between fuel ticks, with `measure`s as loop-count constraints (IPET when
   loops nest). `sol --cost --target=<manifest>` prints the bound, the loop
   facts and the assumptions.
4. **State the transaction rule up front.** A `>` statement is one attempt:
   the bound is that attempt, not an unbounded retry. Conflict retries are
   excluded from the bound, or the script declares a finite retry cap. `>!`
   and any `HCall` to IO are refused in a bounded unit. `print` is allowed;
   `Script.exit` ends the graph.
5. **Validate.** Run the same script under `SOL_JIT=0` on the pinned host and
   fail if a timer or `mcycle`-equivalent exceeds the bound. Keep tightness
   next to the number.

This can land before the hardware IPET work and gives Sol a headline "this
script finishes in at most T on this machine" story. It does not replace the
simple-risc cycle model for compiled FP-RISC.

## Preconditions and guards

### Original intent

The 15 October design-goals audit listed "strong types and safety
guarantees… refinement types included" as goal 6
([2026-10-15-DESIGN-GOALS-AUDIT.md](archive/2026-10-15-DESIGN-GOALS-AUDIT.md)).
Jack's 10 November failure-policy decisions made the intended deal precise:
indexing never traps; it returns `Option` or takes a precondition. A
precondition in the signature is discharged statically where possible
([2026-11-10-FAILURE-MODES.md](2026-11-10-FAILURE-MODES.md)). On 26 November
the v1 semantics replaced the older "refuse everywhere, never a run-time
check" answer with a layered rule:

> A precondition the compiler proves costs nothing at run time. A
> precondition that is decidably false is refused in every layer (`1 / 0`
> does not compile). In Builtin and in bounded units, an unproved
> precondition is refused: no run-time check is inserted, so no precondition
> trap is reachable there and none has to be counted in a bound. In Base and
> above, an unproved precondition compiles to one run-time check that traps
> at the call site with the caller named.
>
> — [2026-11-26-V1-SEMANTICS.md](2026-11-26-V1-SEMANTICS.md) §7

On 19 November, Q11 already decided that `len` and `Vector.len` would be
precondition atoms before the 1.0 freeze
([2026-11-19-V1-CORE-SPEC.md](2026-11-19-V1-CORE-SPEC.md):362).

### Today

The mechanism is real and documented at the top of `compiler/Precond.hs:4-44`.
A signature may say `addAmount : (n : Int | n > 0) -> State -> State`. The
predicate is not a refinement type in the type system. It is a call-boundary
check, omitted when local facts prove it. Facts come from the function's own
preconditions, clause guards, case discrimination and literal binds. The
fragment is comparisons over `+ - *` of variables and literals, with `and` /
`or`. An undischarged obligation becomes
`precondition violated: addAmount requires (n > 0), got n=-3 (in update)`.

- Rule 2 has started to land: `tests/conformance/precond-literal-zero-divisor.fpr`
  is `main = print (1 / 0).` and is expected to be refused. The 29 November
  sweep also notes `fpr check` refuses `T.open 0`.
- Rule 4 is today's default in Base: a check is inserted. Ordinary
  `fpr compile` still does not report those insertions (only `fpr commit`
  prints a count), which is why the feature is easy to miss.
- Rule 3 (Builtin and bounded units refuse unproved checks) is not
  implemented. "Bounded unit" has no syntax yet
  ([2026-11-26-V1-SEMANTICS.md](2026-11-26-V1-SEMANTICS.md):308-311).
- `len` / `Vector.len` atoms are not in the fragment. The 29 November sweep,
  now merged (`1eb53db`), says this blocks index-bounds preconditions and
  string-position measures
  ([2026-11-29-PRECONDITIONS-SWEEP.md](2026-11-29-PRECONDITIONS-SWEEP.md)).
- There is no user-callable `require` or `guard` function. Local clause
  guards (`f x | x > 0 = ...`) exist, including on local functions as of 27
  November ([2026-11-27-LOCAL-GUARDS.md](2026-11-27-LOCAL-GUARDS.md)). Those
  are pattern/clause guards, not placeable assertions.
- std already uses contracts in places (`std/math` `mod`/`rem`, `std/gpio`
  pull, `std/transport` chunk). Many index operations still trap or return
  `Option`; the D3 migration is incomplete.

### Gap

You cannot write a refined type alias, or drop a guard into a body, and have
it become a type-level fact. You cannot state `i < len xs`. Builtin code
cannot yet rely on "no precondition trap in the bound". Until those exist,
contracts feel like a compiler pass for library authors, not a language
feature.

### Proposal: placeable guards

Proposal, building on `Precond` as it stands. No new solver.

```
require : (b : Bool | b) -> Unit.

addAmount n state =
  _ = require (n > 0);
  { state | total = state.total + n }.

Pos = Type (n : Int | n > 0).
scale : Pos -> Int -> Int.
```

1. **`require pred` in a body.** Desugars to the same obligation as a
   signature predicate. If proved, it emits no code and becomes a fact for
   the rest of the block. If decidably false, the unit is refused. Otherwise
   Base inserts one blamed check; Builtin and bounded units refuse. A string
   message is optional sugar.
2. **Refined type aliases.** `Type (n : Int | n > 0)` is the existing
   parameter syntax, reusable in aliases and return positions. Lowering is
   the same runtime check or discharge. This is the refinement-types goal
   without a second type system.
3. **Add the decided `len` / `Vector.len` atoms.** Then
   `get : List a -> (i : Int | i >= 0 and i < len xs) -> a` can be written,
   or the `Option` form can stay for total code. Same for strings once
   `strlen` is an atom.
4. **Show the checks.** Ordinary `fpr check` / `fpr build` should list
   inserted checks and discharges, not only `fpr commit`. A missed check
   should be as visible as a type error you avoided.
5. **Count them in WCET.** A surviving check is ordinary work in the bound.
   A discharged one is free. Rule 3 is what makes Builtin WCET honest: if
   the check cannot be proved, the program does not compile, so the bound
   never has to assume a trap.

## Parallelism and parMap

### Original intent

Hosted Base has always been concurrent as actors on harts (the July 2026
README already describes spawn, send, receive, fuel preemption and SMP).
Data-parallel loops were a later, explicit goal. Jack decided on 14 November
that `List` should use VLists when linearity is proved, and that there should
be explicit `parMap` / `parFold`, with optional compiler-gated use from
ordinary `std` `map` / `fold`.

> Explicit parMap / parFold that run independent element work across harts,
> with results identical to the sequential map / fold. Optionally, and only
> when a later gate and a runtime check both fire, let ordinary std map /
> fold use that path. There is no implicit data-parallelism today, and this
> page does not propose one that is on for every call.
>
> — [2026-11-15-PARALLEL-MAP-FOLD.md](2026-11-15-PARALLEL-MAP-FOLD.md), goal

### Today

A search of the fprisc tree outside `docs/` finds no `parMap` or `parFold`.
`std/list.fpr:103` and `:173` still export sequential `map` and `fold`. The
actor surface, posix hart pool, `spawnOn` and `sendLinear` / `sendArc` are
all there, so the runtime the design wanted already exists. The Sol VM is
called out in that same page as having no harts, so VM scripts would not use
this path ([2026-11-15-PARALLEL-MAP-FOLD.md](2026-11-15-PARALLEL-MAP-FOLD.md):230).
VList as a compiler-chosen representation is also unbuilt (a surface `VList`
leftover is separately slated for cleanup in the v1 spec).

### Gap

There is nothing a program can call. Until Layer 1 of the 15 November plan
ships as a stable API with a cost contract and a bench, parallelism stays an
actor tutorial rather than a headline feature.

### Proposal: use cases worth building for

These are concrete call sites in the sibling repos, not benchmarks invented
for this page. Expected wins assume a hosted posix process with at least two
harts, chunked element work above the (still unmeasured) cutoff in the 15
November plan.

| Where | Work | Why parMap | Need |
|---|---|---|---|
| inventory | Journal replay, tag/place folds, search filters (`inventory.fpr`, about 1239 lines) | Independent per-item maps; fold stays sequential unless a monoid split is added | `List.parMap` first; `parFold` later for rebuild |
| grapher | `Vec.map` of points, paint fold over an 861-cell buffer | Point transforms are pure and independent; paint may race on the buffer | `Vec.parMap`; leave paint sequential or shard rows |
| Terra II | AI plan, legality, scene labels, card-art generation | Per-unit and per-tile work is independent; the 40 ms tick is a natural budget | Prove helpers are pure; bound work for the tick |
| Sol scripts | qos/fprisc builds, packaging, `sweep`, checks over many files | Embarrassingly parallel file jobs; biggest practical win | A hosted-Base `parMap`, or a process pool; not the Sol VM |
| FPRLive / IoT | Fan-out render or log parse per session or device | Independent views already sit behind one register | Keep the model single-writer; parallelise `view` or ingest |

Ship Layer 1 only at first: `List.parMap`, `Vec.parMap`, and `parFold` with
an explicit monoid, documented as identical to `map`/`fold`, refused on the
Sol VM, costed as ω or as a hart-count-dependent bound. Pick inventory search
and a Sol multi-file check as the first two demos. Compiler-gated automatic
use (Layer 2) and VList lowering wait until those demos are faster and equal.

## FPRLive, Server.qa and IoT

### Original intent

FPRLive is in the July 2026 README as the wire shape for hash-addressed
modules, and was implemented on 2 September as "LiveView over a websocket,
for FP-RISC apps" (qos
[2026-09-02-FPRLIVE.md](https://github.com/hyperswine/qos/blob/8d649db/docs/2026-09-02-FPRLIVE.md)).
The POS example is one register, many cashier sessions, deltas on the wire,
an actor per connection. On 20 September the same idea was shown on a plain
posix process via `std/live`
([2026-09-20-LIVE.md](archive/2026-09-20-LIVE.md)). The 15 October goals add
MVU/LiveView dataflow with nothing inelegant left to the user, plus
append-only stores and client-state sync.

The name `Server.qa` does not appear in the current fprisc or qos trees, nor
in their docs. It is treated here as the stated plan: a QOS app, in the same
family as `System.qa`, for simple management and logging of IoT devices on
the LAN, including the ESP32 work pushed on 29 November. That plan is not
written down in a design page this research could cite.

### Today

- `qos/programs/mods/fprlive.fpr` (625 lines) is still in qos, with the
  adversarial POS harness described in the 2 September record.
- `std/live.fpr` (947 lines) is the posix/LiveView library. On 27 November,
  `Live.serveApp` in `sol/lib/live.sol:102` gained commands, subscriptions,
  sessions, a durable `store`, and patches. `sol/examples/live-room.sol` and
  `tests/sol-checks/sol-live.sol` exercise it
  ([2026-11-27-SOL-LIVE-APP.md](2026-11-27-SOL-LIVE-APP.md)).
- Not in `serveApp`: `std/live`'s `Run` (a command in its own actor),
  per-field journals, reload, and protocol 3. A `std/ui` page is recorded at
  about 0.2 s to render in interpreted Sol.
- **Since 24 December** `serveApp` and `live-room.sol` are gone: Sol runs the same
  `Live.driver` app that compiles, with `Run`, per-field journals and protocol 3
  ([One Live app](2026-12-24-ONE-LIVE-APP-SOL-AND-NATIVE.md)). Reload is still
  not in Sol. Where this report says `serveApp`, read that.
- ESP32-C3 Builtin has Sol host scripts for build, board check, endurance,
  power, journal and OTA slot install/select
  (`machine/builtin/esp32c3/ota_slot.sol`, 29 November;
  [2026-11-29-ESP32C3-SOL-SCRIPTS.md](2026-11-29-ESP32C3-SOL-SCRIPTS.md)).
  ESP32-P4 has bare-metal scripts. `std/esp.fpr` and `std/mqtt.fpr` exist.
  `machine/esp-idf/examples/ap-server.fpr` is an access-point example. There
  is no in-tree device registry or LAN dashboard that talks to them.
- QOS device classes (18 November) are a proposal for plugging drivers into
  backends, not a user-facing IoT product.

### Gap to a manage-and-log MVP

| Piece | In tree? | MVP need |
|---|---|---|
| Live dashboard | `Live.serveApp` and fprlive | A device list, last-seen, log pane, flash/OTA action |
| Discovery | No | mDNS/UDP beacon or a USB-serial scan on the LAN |
| Device registry | No | Append-only store of id, class, key, last log |
| OTA / flash | C3 `ota_slot.sol` on a known port | Same operations from the dashboard, with a confirm step |
| Log ingestion | Board journal/power checks | A pull or MQTT path into the registry log |
| Auth | POS login is a session example | At least a shared secret or pairing; no open write on the LAN |

### Proposal

Proposal: do not wait for a new kernel device-class story. Write a Sol or
QOS Portable app, working name Server.qa, that is a `Live.serveApp` over
`std/kvlog`. First milestone: one ESP32-C3 on USB serial, listed on a local
page, with log tail and an OTA action that calls the existing `ota_slot.sol`
operations. Second milestone: MQTT ingest and a second device over Wi-Fi.
Discovery and pairing after that. Keep flash in `>!` (irreversible); keep
registry writes in `>`.

## Sol formalisation and effect wrappers

### Original intent

Sol began as the scripting profile of the same language, with a portable
bytecode deployment boundary
([2026-09-19-WHAT_IS_SOL.md](archive/2026-09-19-WHAT_IS_SOL.md) §8). Transactions
were a whole-script journal in August
([2026-08-25-TRANSACTION.md](archive/2026-08-25-TRANSACTION.md)): abort is total,
retry is whole-script, escapes are named. On 26 November that was replaced
with per-statement transactions: each `>` is one snapshot, journal and
commit; `>!` is immediate; effects outside a statement are refused
([2026-11-26-SOL-PROGRESSIVE-COMMITS.md](2026-11-26-SOL-PROGRESSIVE-COMMITS.md)).
The 1 November roadmap listed mechanized Lean 4 semantics of a Core subset
as a months-scale item. Formalisation in the sense of a written, testable
semantics has been in progress through the v1 drafts; machine-checked proofs
have not.

### Today

- The per-statement model is implemented and tested
  (`tests/sol-checks/statements.sol`). Compile-time reachability of
  `immediateOperations` (`sol-vm/Sol/Main.hs:1233`) refuses realtime work
  inside `>`. A later escape-guard also stops constructor and saved-function
  bypasses (merged in [fprisc #131](https://github.com/hyperswine/fprisc/pull/131)).
- `sol/lib/git.sol` already exposes `Git.init`, `add`, `commit`, `uncommit`,
  `branch`, `switch`, `tag`, `status`, `diff`, `history`, `push` (queued as
  `NativeGit.pushLater`) and `pushNow` / `commitNow`. Queries see live
  pre-commit state; mutations defer.
- Git commits are compensable: `sol-vm/Sol/Txn.hs:158-190` prepares an
  immutable commit, journals the old/new ref, and on abort CAS-restores the
  ref. Push is documented as terminal deferred publication: after a
  successful push there is no rollback.
- Written semantics: [2026-11-26-V1-SEMANTICS.md](2026-11-26-V1-SEMANTICS.md)
  is a first draft from the implementation. `SEMANTICS.md` is the older
  alpha-2 contract and is called out as wrong in places. There is no Lean,
  Coq or Isabelle development in the tree. The bytecode artifact in
  WHAT_IS_SOL §8 (versioned loader, independent runner, QOS host) is still
  not that deployment boundary.

### Gap

A formal Sol would need a small-step or transactional semantics for
statements, values, retries, panics, and the escape set, plus a conformance
suite that both the VM and any later Lean model accept. Wrappers for HTTP,
the filesystem, processes and package managers exist as primitives, but they
are not a single classified API like `Git.commit`. Some of the August
whole-script wording may still linger in the Sol skill doc (noted as "not
done" on 26 November).

### Proposal: classify effects, then wrap them

Proposal. Put every wrapper in one of three classes, and make the class
visible in the type or the module name so a `>` statement can only reach
reversible or compensatable operations.

| Class | On panic / retry | Examples |
|---|---|---|
| Reversible | Journaled; abort unwrites; retry replays against a new snapshot | `write`, `append`, `Fs` transactional twins, `Git.add` / `commit` (CAS undo), env in a sandbox |
| Compensatable | Forward effect plus an undo that may itself fail; undo failure is loud | `Git.commitNow` (already), rename that can be renamed back, a package pin that can be unpinned |
| Irreversible | Only in `>!`; never retried; already-done stays done | `Git.push`, `Http.request` with side effects, `Proc` that is not a read-only query, OTA flash, `Env.set` |

Suggested surface: `Git.commit`, `Git.push` (immediate or clearly named
`pushNow`), `Fs.write`, `Http.get` (query, retryable) vs `Http.post`
(irreversible unless the caller supplies a compensator), `Proc.query` vs
`Proc.afterCommit` vs `Proc.runNow` (already close to this), and a
package-manager module that only pins and unpin-compensates. Formal work can
start as a Markdown semantics for this classification plus the statement
rules, with Lean 4 later on a Core subset; do not block the wrappers on Lean.

## Complex QOS apps

### Original intent

System.qa, from the first README, is a permission-gated launcher of `.qa`
apps off an append-only disk log, with TUI apps and process images. The 15
October goals asked for a concise pure MVU framework, `Persistent a`,
append-only stores, and LiveView-style dataflow. Main-profile shell apps
(Files, Terminal with qsh, Clock, Logs, Editor, Disk) arrived in mid-October
as the everyday desktop. Terra II, pos1, inventory and the logbook were the
examples of "real applications".

### Today

- QOS Portable 0.6.3 is the black-box SDK. `qos new` / `qos build` /
  `qos run` and `kind = "app"` work. The public desktop API is
  `sdk/qos/desktop.fpr`: MVU events (key, tick, resize, pointer, wheel,
  focus) and commands `Fetch` (Clock, Read, Write, Remove) plus `Log`.
- Storage is a per-app key-value space under the installed manifest ID. Keys
  have a 1024-byte budget; values a 4 MiB admission limit. There is no
  directory listing and no multi-key transaction (qos
  [2026-10-29-DESKTOP-APP-STORAGE.md](https://github.com/hyperswine/qos/blob/8d649db/docs/2026-10-29-DESKTOP-APP-STORAGE.md):30-33).
  Plugins are cooperative, not isolated.
- Main still ships Clock, Disk, Editor, Files, Logs and Terminal, plus
  dungeon, liveboard, pos1, voxel and a copy of terra2 in `qos/programs`.
  The standalone terra-ii, inventory and grapher repos are the larger
  extracted apps.
- inventory (1,239 lines) is a live household app with an append-only
  journal, already deployed. grapher is a small CLI plus a desktop plotter.
  pos1 remains the LiveView POS. Terra II is the heaviest QOS app (about
  3,853 lines of game source).

### Limits that block bigger apps

- Widgets are scene2d boxes and labels, not a deep control set. There is one
  window per `qosp-gl` process.
- No general networking or HTTP client in the desktop SDK; storage is
  single-key only; no IPC API beyond cooperative actors and URLs.
- Compiler cost: Terra II already needs `optimize = "checks-only"` and a
  2 GiB compiler heap in `qos.toml`. Bigger MVU apps will hit that wall first.
- Interpreted Sol Live pages are slow enough that a 200 ms ticker with two
  pages could not keep up (27 November live-app record). Native/QOS hosts
  are the path for richer UIs.
- `Persistent a` still does not exist as a single language feature; apps
  write their own logs or use `Live.field` / `store`.

### Candidate flagship apps

Proposal: pick two, not five, and grow the SDK only where those two force it.

1. **Server.qa, the LAN device manager.** Uses Live, the ESP32 tools, and
   kvlog. Forces discovery, auth, logs and an irreversible OTA path. This is
   the new product surface.
2. **Inventory on QOS Portable, not only posix HTTP.** Already a real
   multi-user workflow. Forces listing, search, larger storage, and maybe
   `parMap` on replay.
3. **Terra II as the graphics and tick-budget flagship.** Already the stress
   test for compiler memory, 3D, save, and a 40 ms frame. Next complexity is
   selectable factions and the missing V1 rules, not a new game.
4. **POS / live-room as the multi-session flagship.** FPRLive's original
   demo; still the right test for sessions, patches and durable state.
5. **A transactional workshop (files plus Git).** Editor/Files plus
   `Git.commit` / `Git.push` would show Sol wrappers in a daily QOS app, but
   it should follow the first two.

## Terra II

### Original intent

Two layers of intent sit in terra-ii `docs/`. The design aggregation is a
whole post-collapse universe in three formats: a digital 4X / tactical RTS
as the primary target, a deeply designed 1v1 asymmetric card game, and a
miniatures tabletop. Eight factions sit on an entropy-to-order spectrum
([TERRA-II-DESIGN-AGGREGATION-2026.md](https://github.com/hyperswine/terra-ii/blob/5ed3398/docs/TERRA-II-DESIGN-AGGREGATION-2026.md)).
The 4 September implementation record is narrower: a first-cut V1 positional
card game on QOS Portable GL, to see if the economy works on a screen. Pure
MVU, a 40 ms tick, queued animated actions, CoScad meshes, integer sound.

### Today

The standalone repo is that playable V1 cut, extracted from qos and split
into modules, built with `qos build` / `qos run`. As of `5ed3398` (29
November, 10:12 PM AEDT) the Automaton Network and Silver Angels have cards,
decks and CoScad models, but RULES.md still marks them not selectable. The
README retains the upstream exclusions: no card texts, no Unsupplied rule,
no RECALL, no requisition, no mulligan. `src/cards.fpr` comments and the
README still say "the two factions" while the code defines four
([RULES.md](https://github.com/hyperswine/terra-ii/blob/5ed3398/docs/RULES.md):311).
The 4X / RTS and tabletop formats are design only. A Sol GUI harness
captures screens and checks a scripted game.

### Gap

To finish the original card-game V1: faction selection, the two new factions
actually playable with their own mechanics, the excluded rules that are still
open questions, and card texts. The 4X layer is a later product, not a gap
in the current binary. Compiler memory and `checks-only` builds are the
engineering limit on growing this app.

## Roadmap

Order is chosen to make WCET, preconditions and parMap feel like headline
features first. Quick wins should not wait for a v1 freeze: the core spec
still says the exit criteria of 1.0-rel and the meaning of "freeze" are not
defined ([2026-11-19-V1-CORE-SPEC.md](2026-11-19-V1-CORE-SPEC.md):403). The
pipeline refactor is a companion, not a gate, for the first column.

### Quick wins

- [ ] Add `len` and `Vector.len` as precondition atoms (already decided as
      Q11). Unblocks index contracts and string measures.
- [ ] Ship `require` and refined type aliases on top of `Precond`; print
      discharges on `fpr check`. Makes contracts a language feature.
- [ ] Refuse decidably-false obligations everywhere (finish rule 2) and
      start rule 3 in Builtin.
- [ ] Publish a versioned simple-risc cache-hit timing table with tests that
      fail on a slower instruction. Also the input to a real `fprisc-81`
      manifest.
- [ ] Measure a Sol opcode cost table on a pinned host; add `sol --cost` for
      pure scripts.
- [ ] Implement `List.parMap` and `Vec.parMap` (Layer 1 only) and demo them
      on inventory search and a multi-file Sol check.
- [ ] Write Server.qa v0: Live page + one ESP32-C3 serial log tail and OTA
      action.
- [ ] Document effect classes and align Http/Fs/Proc wrappers with Git's
      commit/push split.

### Big rocks

- [ ] IPET plus a cache must/may model for cached SDRAM; replace
      `ns_per_op 1.3`; qualify with `mcycle` on the Tang Nano. Depends on
      the simple-risc table; this is real WCET.
- [ ] Always-on cycle bounds in the type system, consumed by QOS turn
      admission (7 November Phases 2–3).
- [ ] Compiler-gated map/fold and VList-backed linear lists, after Layer 1
      is measured.
- [ ] LAN IoT MVP: discovery, registry, MQTT ingest, auth, multi-device
      dashboard.
- [ ] QOS desktop depth: listing and multi-key storage, HTTP, richer
      widgets; drop compiler-heap walls.
- [ ] Written Sol transactional semantics, then a Lean 4 Core subset;
      independent bytecode runner.
- [ ] Terra II V1 complete (selectable four factions, excluded rules), 4X
      later.
- [ ] Define 1.0-rel freeze criteria; finish the pipeline refactor without
      blocking the wins above.

Suggested first implementation slice: `len` atoms plus `require`, Layer-1
`parMap`, and the simple-risc cache-hit table, in that order. Server.qa v0
can proceed in parallel on qos or a new repo. The IPET work should start
only once the timing table has tests.

## Sources

Primary documents and the commits this page was read against. Quotes are
from those files. Designs labelled proposal above are not claims about the
tree.

- [2026-11-01-RELIABILITY-CORRECTNESS-WCET-ROADMAP.md](2026-11-01-RELIABILITY-CORRECTNESS-WCET-ROADMAP.md)
- [2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md](2026-11-07-RESOURCE-CONTRACTS-WCET-AND-QOS-ROADMAP.md)
- [2026-11-10-FAILURE-MODES.md](2026-11-10-FAILURE-MODES.md)
- [2026-11-15-PARALLEL-MAP-FOLD.md](2026-11-15-PARALLEL-MAP-FOLD.md)
- [2026-11-19-V1-CORE-SPEC.md](2026-11-19-V1-CORE-SPEC.md)
- [2026-11-26-V1-SEMANTICS.md](2026-11-26-V1-SEMANTICS.md)
- [2026-11-26-SOL-PROGRESSIVE-COMMITS.md](2026-11-26-SOL-PROGRESSIVE-COMMITS.md)
- [2026-11-27-SOL-LIVE-APP.md](2026-11-27-SOL-LIVE-APP.md)
- [2026-11-29-PRECONDITIONS-SWEEP.md](2026-11-29-PRECONDITIONS-SWEEP.md)
- qos [2026-09-02-FPRLIVE.md](https://github.com/hyperswine/qos/blob/8d649db/docs/2026-09-02-FPRLIVE.md)
- terra-ii [TERRA-II-DESIGN-AGGREGATION-2026.md](https://github.com/hyperswine/terra-ii/blob/5ed3398/docs/TERRA-II-DESIGN-AGGREGATION-2026.md)
- terra-ii [RULES.md](https://github.com/hyperswine/terra-ii/blob/5ed3398/docs/RULES.md)
