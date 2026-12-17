# Unified MVU migration, 17 December 2026

This is a local implementation candidate for the [five milestones](2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md).
The compatibility checkpoint is FP-RISC `c076e914` (branch `mvu-compat-17`),
QOS `514bc59` and Terra II `4f5ea79`. It keeps the old frame import, the
terminal adapter and Live serving helpers. The M4 candidate on
`mvu-drivers-17` pairs with QOS `7530fa9`, GUI shell `aae03c7` and Terra II
`ff5d6fd`. Publish the GUI shell commit before distributing the QOS gitlink.
No release has taken place. Allow a release with the adapters before
promoting the breaking version. The separate Inventory and Logbook repositories
still call `Live.serveProjectedBody` and need the same migration as the examples.

## M0. Application contract

Import `Mvu = use "std/mvu".` at the builtin layer. The staging name was
`std/mvucore`. Use `Mvu.app {init = initialize, update = update, subs = subs, view = view}`.
The driver determines the view, effect and subscription types. A program
can construct `Mvu.Perform` and `Mvu.Listen` values without importing any
actor or operating system API into the core.

- `play` returns the final model and flattened requests. It never executes a job.
- `turn` and `replay` interpret synchronous effects. Nested replies run before
  the next sibling. Each command or reply costs one of 4,096 steps per turn.
  Use `turnWith` or `replayWith` for another bound. Exhaustion gives
  `Err LimitReached`. Quit ends input after the current turn.
- `replayRecords` decodes a journal that already includes replies. It discards
  commands and stops at the first invalid record.
- `diffSubs` compares timers by period and caller-supplied message identity.

Run `./fpr sol tests/sol-checks/mvu-drivers.sol` from FP-RISC. The same counter
runs with play, Term, Game using the text renderer, and Live. After delivers
Begin once. Three periodic Pulse messages are the only path to Quit.
The test checks all five terminal states, a single game statics build and
the Live journal order. The terminal uses an 80 by 24 fallback if the
pseudo-terminal has not reported its size yet.

The layer checks exercise both real driver mismatches and reject builtin
imports of Live and Game. The compiler now checks the resolved dependency
graph before resolving linear type forms. This lets a forbidden import
report the layer violation even when its types need a richer prelude.

## M1. Games

Use `Mvu.run (Run.driver config) (Game.app init update subs view)` on both
hosts. The QOS adapter owns the session, audio and storage actors.
`Game.driver` translates input, effects and pending work. `Game.frameApp`
lets the two-instance graphics test observe a render without side effects
in the game's view. Low-level services import `std/gameframe` for the
render worker, retained frames, ports, reload and event turns. This shared
transport remains necessary for QOS clients that use the actor protocol.

Use the game helpers for chunked jobs. Plain Run work is deferred to a
subsequent frame and can still block that frame. The QOS game adapter uses
one clock period and one message port. Storage occupies that port when enabled.

## M2. Terminals

Use `Mvu.run Term.driver app` with Unit flags, or
`Term.driverWith {flags = flags, alt = True}`. Wrap `Term.OnKey` and
`Term.Resized` with `Mvu.Listen`. Timers use deadlines in the loop.
Latest and Cancel invalidate older deliveries even for reused revision numbers.
See [Todo](../examples/todo.fpr) and [Swarm](../examples/swarm.fpr).

## M3. Live

For a projected app, keep the projection, view cache, codec and fields in
the spec. The server owns the per-session cache.

```fpr
options = Live.projected cfg UI.body (fn port -> Unit) spec;
Mvu.run (Live.driver options) (Live.application spec)
```

Use `Live.routed cfg spec` or `Live.withStatus cfg spec` for routed pages.
Custom readers use `Live.options` with `Live.WithReads`. The typed driver also
accepts direct core applications. Driver replies use `Live.Msg 0 value`.
Live shares the bounded command processor with the core. It journals each
event before update, preserves command timing, and withholds the broadcast
after failed durable writes. Exceeding the bound aborts the Live turn.
Already executed writes cannot be rolled back.

## M4. Verification and remaining release gates

| Local check | Result |
|---|---|
| Builtin bare-metal admission, layer checks and trust list | Passed with the rebuilt compiler |
| Native and Sol conformance | 263 passed, 13 known failures |
| Standard library | 70 golden cases passed. Proof checks passed for 74 of 85 modules, with 11 known failures. Trust disabled across 87 modules gave zero findings |
| Frame deadlines, failure recovery and retention | Passed with one and four harts |
| Terminal | Both Todo variants and Swarm ran in a pseudo-terminal and restored the screen. Both Todo variants saved edits. Headless tests passed |
| Live | POS1, Inventory, Logbook, Media and Signkey opening WebSocket frames matched the baseline byte for byte. The 30-line turn golden including failed writes matched. Media and Routes passed their Chromium tests |
| QOS | All 200 top-level test sources passed QA64 compile checks. The desktop CI type checks, 394 content pins and 17 release modules passed locally. Scripted input and resize gave three frames and one statics build. Dungeon matched the rules after each scripted input, ending at (1, 1, 280) |
| Graphics | Two sessions on Apple M4 OpenGL 4.1 passed focus, key delivery, restart and shutdown. Five 960 by 600 captures were checked. Both sessions changed after input. Restart reproduced the first opening frame |
| Native | Eight QEMU kernel fixtures and three process-image checks each on RV32 and RV64 passed |
| Terra II | 239 checks, 246 output lines identical to baseline on Portable. Native and Portable entry points passed compile checks |

For the frame benchmark run `tests/bench/mvu/turns.fpr` on QOS Portable.
Five alternating runs per version all gave 100,000 turns, 99,999 frames
and 1,000 statics builds. The baseline median was 21,353,940 guest ticks
(range 14,341,410 to 28,736,560). The candidate median was 16,090,810
(range 14,668,100 to 29,635,190). The ranges overlap substantially.
This measures frame transport, not GPU rendering or full game latency.

The first QOS sweep found ten failing fixtures, also failing in the original
checkout. The follow-up commit fixes stale type, ownership and safety
declarations and shares the graphics owner startup between both boot paths.
The local TUI module is v7 because this compiler cannot check the v6 blob
after the linear vector kernels moved to Experimental. The v6 blob is intact.

### M1 dispatch audit

Compile QOS `programs/dungeon.fpr` in a fresh output directory with
`--target=qa64 --remarks`. From QOS, run
`sol tests/mvu-dispatch.sol LOG OUTPUT.s.units OUTPUT.s` with the combined compiler
log and the emitted manifest. Keep the assembly files beside the manifest.

The named driver boundaries had zero `<dynamic>` remarks. The guard
rejected injected dynamic update and view calls. Thirteen driver helper
remarks remain, including key decoding, deferred work, job delivery, event
continuations and port handling. Dungeon adds two in goalRows and indent.

**The direct dispatch gate remains open.** On QA64 the emitted game and
frame units contained 21 static `bl fpr_applyN` fallback sites across
19 inspected functions. Each site includes fast indirect branches.
The count includes startup and cold paths. It does not count executions.

| Function | Static fallback sites |
|---|---:|
| loopEvents, upd, stepInput, liveStep, launch | 0 each |
| loopM, renderWorker, sbs, applyMsg, vw, updateOne, liveBatch, gVl, gUpd | 1 each |
| dispatch, planFrame, drawFrame, ini | 2 each |
| frameApp | 4 |

### Constructor-bound callbacks in code generation revision 315

The earlier build had two further indirect sites in Dungeon main. The
first built a partial application of launch and the second applied the
driver. The compiler now simplifies known constructor arguments between
inlining rounds. A matching function parameter can bind the fields
directly. Strict prefix lets and entry ticks stay before the next argument.
The optimizer still declines unknown constructors, mismatches, guards
and nested field patterns.

Run `./fpr sol tests/sol-checks/mvu-dispatch.sol` in FP-RISC. The first
fixture emits direct calls to init, update and view. The second unpacks
the callbacks into a separate worker. Main branches to a specialized
worker with no indirect calls. Both return 42. A third checks the exact
order of configuration, capture, field and argument evaluation.

Dungeon main now branches directly to the QOS launcher. The three-file
audit rejects the previous build and reports zero root fallback sites on
the new one. The 21 sites in the table above remain. A separate experiment
passing update and subs into driverStep and capturing the view outside
renderStep's changing state did not improve the previous build. Unpacking
needs to happen before the large session setup in mods/gamerun. Trace the
specialized caller through the game and render workers to establish which
generic routines still execute.

The revision change requires rebuilding QOS Portable as well as its apps.
The 25.314 host refused a 25.315 app as expected. With a matching host,
the scripted three-frame output was byte-identical to the baseline.
The broader graphics, QEMU and Terra II results above predate revision 315.

On `ab14a432`, all 70 standard library goldens passed with local listeners
enabled. Conformance passed 263 cases with 13 known failures. OptRegression,
TypedCallbacks, CorePipeline, TypedTraps, TypedMapLookups and TypedUnits
passed. Five more alternating pairs on the matching hosts gave median
23,327,810 ticks for the baseline (18,491,970 to 31,848,290) and 17,622,840
for revision 315 (15,777,150 to 27,475,350). These runs measure the whole
host and app combination. They cannot attribute a change to launch dispatch.

The dispatch guard requires compiler output for the frame loop, worker
and Game callbacks. A cache hit can omit these backend records, so the
guard rejects a partial log. The checks above ran locally. Compilation
of 200 sources does not establish runtime coverage of every QOS fixture.
There has been no remote CI run, release or external application upgrade.
