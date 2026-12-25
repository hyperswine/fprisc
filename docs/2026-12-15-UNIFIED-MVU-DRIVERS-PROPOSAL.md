# Unified MVU with surface drivers

Kind: phased migration. Written against `9be817eb` (15 Dec 2026).

### Implementation candidate, 17 December 2026

The [migration notes](2026-12-17-MVU-MIGRATION.md) describe the staged
compatibility point and final module names. Use `M = use "std/mvu".` for
the [builtin core](../std/mvu.fpr). The earlier inventory and proposed
interfaces below record the original design.
[Counter and replay tests](../tests/conformance/mvu-core.fpr) run on native
and Sol. The bare-metal fixture also compiles under `profile builtin.`

Two signatures below changed during implementation. Both `turn` and `replay`
wrap their proposed results in `Result ... TurnError`. A synchronous interpreter
can reply forever. Each flattened command and each reply spends one of 4096
steps per turn, including a separate initialization turn in replay.
`turnWith` and `replayWith` take a custom limit first. Exhaustion returns
`Err LimitReached`. A callback itself must terminate. The runner visits
reply commands before sibling commands and keeps deferred commands in order.
Quit finishes the current turn and suppresses later external messages.
`play` records commands without interpreting effects. Timer reconciliation
uses `diffSubs key old fresh` on flattened subscriptions, returning start
and stop lists of unique (period, message key) pairs.

Cross-references: [Pure MVU for FP-RISC games](2026-11-12-GAME-MVU.md),
[MVU alignment: review findings and intent](2026-11-26-MVU-ALIGNMENT-INTENT.md),
[std/live in-turn commands; app updates made pure](2026-11-29-MVU-EFFECTS.md),
[The std layer gate](2026-12-09-STD-LAYER-GATE.md),
[MVU event turns and frame decisions](2026-12-15-MVU-CODATA.md).

## 0. The proposal in one paragraph

Today FP-RISC ships four separate MVU modules (`std/mvu`, `std/game`,
`std/termapp`, `std/live`), each with its own `App` shape, `Cmd`/`Sub` types,
entry point, and test harness. This proposal consolidates them around one small,
pure `std/mvu` core that owns the canonical `App` type (`init`, `update`,
`subs`, `view`), parameterized `Cmd eff msg` and `Sub sub msg` types, a single
deterministic headless runner (`step`, `turn`, `play`, `replay`), and one entry
point: `Mvu.run driver app`. Dependencies invert: `std/mvu` imports no surface,
I/O, or actor module. Each surface module (`std/game`, `std/term`, `std/live`,
or an `--embed` host bridge) imports `std/mvu` and supplies a `Driver` plus its
own view type, effect vocabulary, and subscription vocabulary. Views stay
surface-specific; runtime loops stay tailored to their domain; application code
learns one MVU architecture.

## 1. The problem, from the code

Inspecting `std/` at `9be817eb` shows four distinct MVU implementations, all in
`extbase` (`std/layers.tsv`):

| module | entry point(s) | `Cmd` / `Sub` / `Ev` | `view` shape | runtime loop | headless test runner |
|---|---|---|---|---|---|
| `std/mvu.fpr` | `run`, `game`, `runLive`, `runWatched`, `runRetainedResultWithin`, `gameLive`, `gameWatched` | `MC = MQuit \| MLog s`; `Sub = STick \| SKeys \| SPort \| SEvents`; `Ev = ETick \| EKey \| EKeyUp \| EMsg \| EResize \| EWheel \| EReload \| EReloadRefused` | `(w, h) -> model -> view` (with `skey` statics cache) | frame-paced (`cfg.tick`), persistent `renderWorker` actor, `Sys.loop` turn-region reclamation, internal codata `EventTurn` | none (uses `textRender` actor service) |
| `std/game.fpr` | `Game.app init update subs view` (run via QOS `mods/gamerun.fpr`) | `Cmd = None \| Batch \| Log \| Sound \| Music \| Capture \| Quit \| Attempt Task \| Latest \| Cancel`; `Sub = Tick \| Keys \| KeysUp \| Wheel`; `Input = Key \| KeyUp \| Scroll \| Elapsed` | `model -> Element` (`Layers world overlay`) | pure module; zero OS/actor imports (delegates execution to `mods/gamerun` over `std/mvu`) | `Game.play`, `playWith`, `step`, `apply`, `stepJobs`, `drainJobs` |
| `std/termapp.fpr` | `App.run { init, update, view, subs }` | `Cmd = After \| Run \| Quit`; `Sub = Every`; `Ev = Key \| Resized \| Msg` | `(Int, Int) -> model -> List String` | event-driven raw TTY, alt screen, diffed `Term.paint`, backoff sleep (200 µs–20 ms), signal/panic restore | none |
| `std/live.fpr` | `serve`, `serveCached`, `serveProjected`, `serveProjectedBody`, `serveRouted`, `serveRoutedStatus`, `serveRoutedReads` | `Cmd = After \| Run \| Navigate \| Visit \| Emit \| Quit \| Append \| Put \| WriteFile \| Now \| Took`; `Sub = Every \| SyncClientState`; `Ev = Msg \| Joined \| Left \| Refused` | `sid -> proj -> cache -> ((statics, dynamics), cache)` | multi-session register actor + per-session WebSocket reader/writer actors, in-turn durable writes, `kvlog` durable fields, live reload | `Live.turn`, `Live.replay` |

What this costs today:

- **Duplicated command and subscription vocabularies.** `After`/`Tick`, `Run`/`Attempt`,
  `Quit`, and `Every` are redefined three to four times under incompatible
  constructors. A helper that schedules a delayed message or batches commands
  cannot be shared across a terminal app, a browser app, and a game.
- **Misleading module boundaries.** `std/mvu` owns the generic name, yet it is
  actually a low-level frame-paced actor driver with a hardcoded `Ev` sum and
  `renderWorker` protocol. Meanwhile `std/game` is the cleanest pure MVU
  interface in the tree, but is named for games.
- **Copy-pasted loops.** `std/termapp.fpr` was split out of `std/term` on 9 Dec
  ([layer gate](2026-12-09-STD-LAYER-GATE.md)) and its own header notes that it
  is *"std/live's loop with a terminal where the browser was"*.
- **Three incompatible test harnesses.** `Game.play`, `Live.turn`/`Live.replay`,
  and `std/mvu`'s `textRender` actor test the same state-machine contract in
  three different ways, while `std/termapp` has no headless runner at all.
- **Seven `Live.serve*` entry points** and **seven `MVU.run*`/`game*` entry
  points**, because configuration choices (caching, projection, routing,
  watching, live reload) accreted as top-level runner functions instead of
  driver configuration.

## 2. Goals and non-goals

Goals

- **One MVU core, one entry point.** Every MVU application defines an `App`
  (`init`, `update`, `subs`, `view`) and starts it with `Mvu.run driver app`.
- **Inverted dependencies.** `std/mvu` is pure and imports no surface, I/O, or
  actor module. Surface modules (`std/game`, `std/term`, `std/live`, or a host
  embedder) import `std/mvu` and provide a `Driver` plus their own view,
  effect, and subscription types.
- **One shared `Cmd` and `Sub` core.** Universal primitives (`CmdNone`, `Batch`,
  `After`, `Run`, `Latest`, `Cancel`, `Quit`, `Every`) live once in `std/mvu`;
  surface-specific effects and subscriptions plug in via type parameters
  (`Perform eff`, `Listen sub`).
- **One deterministic headless test runner.** `Mvu.step`, `Mvu.turn`,
  `Mvu.play`, and `Mvu.replay` work on any `App` regardless of its target
  surface.
- **Zero regression on runtime invariants.** Preserve `Sys.loop` turn-region
  reclamation, `skey` statics caching, persistent `renderWorker` framing,
  `std/live`'s in-turn durable write semantics (withholding broadcast on
  failure), and direct-call specialization of `update`/`view` in hot loops.

Non-goals

- **No universal widget or view IR.** Browser apps render `std/ui` / `std/view`
  trees with CSS and keyed patches; terminal apps render `List String` / cell
  grids; games render `Layers world overlay` with scenes and meshes. Forcing
  them through one view type would degrade all three.
- **No single literal event loop.** A 60 fps frame-paced game loop, an
  event-driven raw-TTY loop, and a multi-session WebSocket server with durable
  journals have genuinely different scheduling, concurrency, and failure
  requirements. Drivers own their loops; `std/mvu` owns the pure state-machine
  contract and shared turn logic.
- **No change to non-MVU application shapes.** `std/api` (typed HTTP read/write
  endpoints), `std/esp` (bare-metal board loops), raw actor services, and CLI
  tools remain separate because they are not interactive view-driven loops.

## 3. The pure `std/mvu` core

`std/mvu` exports only pure types, combinators, the polymorphic `Driver`
contract, and the headless test runner. It has zero actor, OS, or I/O imports.

### 3.1 `Cmd eff msg` and `Sub sub msg`

```
Cmd eff msg = Type (
    CmdNone
  | Batch (List (Cmd eff msg))
  | After Int msg
  | Run (Unit -> msg)
  | Latest String Int (Unit -> msg)
  | Cancel String
  | Quit
  | Perform eff
).

Sub sub msg = Type (
    SubNone
  | SubBatch (List (Sub sub msg))
  | Every Int msg
  | Listen sub
).
```

The empty command constructor is `CmdNone` (exported via `Mvu.none = CmdNone.`),
mirroring `SubNone`, because constructors share a namespace with `std/option`'s
`None` and declaring `None` on `Cmd` clashes during type-checking. `Cmd` and
`Sub` are ordinary data values (no closures hidden in opaque effect objects
other than the explicit `Run`/`Latest` thunks), so they can be inspected,
logged, mapped (`Cmd.map`, `Sub.map`), and replayed in tests.

- **`Perform eff`** carries surface-specific commands whose type is fixed by the
  driver: `Game.Eff msg` (`Sound`, `Music`, `Capture`, `Log`, `Attempt Task`),
  `Live.Eff msg` (`Navigate`, `Visit`, `Emit`, `Append`, `Put`, `WriteFile`,
  `Now`, `Took`), or `Void` for apps that only use core commands.
- **`Listen sub`** carries surface-specific event sources: `Game.Sub msg`
  (`Keys`, `KeysUp`, `Wheel`, `Port`, `Reload`), `Term.Sub msg` (`Key`,
  `Resized`), or `Live.Sub msg` (`SyncClientState`, `Joined`, `Left`,
  `Refused`).
- **`Latest` and `Cancel`** (currently only in `std/game`) move into core
  `Cmd` so debounced/cancellable background jobs work uniformly in terminal and
  browser apps as well as games.

### 3.2 `App` and `Driver`

FP-RISC's `Record` declarations are monomorphic, so polymorphic `App` and
`Driver` are nominal `Type`s, with `Mvu.app` accepting a named-field record
literal so application code stays readable:

```
App flags model msg view eff sub = Type (
    App (flags -> (model, Cmd eff msg))
        (msg -> model -> (model, Cmd eff msg))
        (model -> Sub sub msg)
        (model -> view)
).

Driver flags model msg view eff sub out = Type (
    Driver (App flags model msg view eff sub -> out)
).

app spec = App spec.init spec.update spec.subs spec.view.
driver f = Driver f.
```

The single user-facing entry point is:

```
Mvu.run : Driver flags model msg view eff sub out
       -> App flags model msg view eff sub
       -> out
Mvu.run (Driver f) a = f a.
```

Making `Driver` own `run` (rather than forcing every surface through one
hardcoded loop in `std/mvu`) is what lets `std/game`, `std/term`, and
`std/live` keep their native execution models while exposing the exact same
application signature.

To avoid duplicating pure command/subscription plumbing across drivers,
`std/mvu` also exports pure driver helpers:

- `Mvu.flattenCmd : Cmd eff msg -> List (Cmd eff msg)` (expands `CmdNone`/`Batch`
  in left-to-right order).
- `Mvu.flattenSub : Sub sub msg -> List (Sub sub msg)` (expands `SubNone`/`SubBatch`).
- `Mvu.step : App flags model msg view eff sub -> msg -> model -> (model, List (Cmd eff msg))`
  (runs one `update` and flattens emitted commands).
- `Mvu.diffSubs : List (Sub sub msg) -> List (Sub sub msg) -> ...` (shared
  subscription reconciliation helpers for `Every` timers).

For simple apps with no custom effects or subscriptions, `Mvu.app` / `Mvu.simple`
constructors fill in defaults (`subs = fn _ -> SubNone`).

### 3.3 Deterministic headless testing

Every `App` can be tested without starting a TTY, WebSocket server, or render
worker:

```
Mvu.init   : App flags model msg view eff sub -> flags -> (model, List (Cmd eff msg))
Mvu.turn   : App flags model msg view eff sub
          -> (eff -> List msg)
          -> msg
          -> model
          -> (model, List (Cmd eff msg))
Mvu.play   : App flags model msg view eff sub
          -> flags
          -> List msg
          -> (model, List (Cmd eff msg))
Mvu.replay : App flags model msg view eff sub
          -> flags
          -> (eff -> List msg)
          -> List msg
          -> model
```

`Mvu.turn` mirrors `Live.turn` ([MVU effects](2026-11-29-MVU-EFFECTS.md)): it
applies a message, hands emitted `Perform eff` commands to a caller-supplied
pure effect interpreter, feeds any synchronous reply messages back through
`update` in order, and returns the settled `(model, remainingCmds)`.
`Mvu.play` and `Mvu.replay` supersede `Game.play`/`Game.playWith` and
`Live.replay` with one shared runner that works across all three surfaces.

## 4. Surface drivers

Each surface module imports `std/mvu` and provides:

1. Its surface `Eff` and `Sub` types (if any),
2. Its `view` vocabulary (or re-exports from `std/ui`, `std/view`, scenes/meshes),
3. One or more `Driver` constructors configured by a record (`cfg`).

### 4.1 `std/game`: frame-paced apps and games

`std/game` absorbs the frame-paced actor engine currently living in
`std/mvu.fpr` (`cfg.tick`, persistent `renderWorker`, `Sys.loop` turn-region
reclamation, `skey` statics cache, `EventTurn` internal codata from
[MVU codata](2026-12-15-MVU-CODATA.md), and live-reload hooks):

- **Driver:** `Game.driver : Game.Config -> Driver flags model msg Game.Element (Game.Eff msg) (Game.Sub msg) Int`
  (with `Game.defaultConfig` and record update `{ Game.defaultConfig | tick = 16, watched = True }`
  replacing the seven `MVU.run*` / `MVU.game*` functions).
- **Effects (`Game.Eff msg`):** `Log String`, `Sound String F64`,
  `Music String F64`, `Capture`, `Attempt Game.Task (Result String String -> msg)`.
- **Subscriptions (`Game.Sub msg`):** `Keys (Int -> Option msg)`,
  `KeysUp (Int -> Option msg)`, `Wheel (Int -> Int -> Option msg)`,
  `Resized (Int -> Int -> msg)`, `Port (Actor (PortQ (String, String))) (String -> String -> Option msg)`,
  `Reload (Reload -> msg)` / `ReloadRefused (Reload -> String -> msg)`.
- **View:** `Game.Element` (`Layers world overlay`), composing with scene,
  mesh, camera, and audio helper modules imported alongside `std/game`.
- **QOS runner:** `qos/programs/mods/gamerun.fpr` becomes a QOS-backed
  `Driver` constructor (`GameRun.driver cfg`) implementing the same
  `Game.Element` / `Game.Eff` / `Game.Sub` contract, so a game's `App` value is
  unchanged between headless tests, POSIX `textRender`, and QOS desktop/Pi.

### 4.2 `std/term`: terminal apps (retiring `std/termapp`)

The raw-TTY event loop currently in `std/termapp.fpr` becomes `Term.driver`:

- **Driver:** `Term.driver : Driver flags model msg Term.View (Term.Eff msg) (Term.Sub msg) Int`
  (plus `Term.driverWith : Term.Config -> ...` for alt-screen / mouse / title
  options). Owns raw mode, alt screen, diffed `Term.paint`, 200 µs–20 ms
  backoff sleep, and terminal restore on exit, panic, or signal.
- **Effects (`Term.Eff msg`):** `Bell`, `SetTitle String` (or `Void` when
  unused).
- **Subscriptions (`Term.Sub msg`):** `Key (Term.Key -> Option msg)`,
  `Resized (Int -> Int -> msg)`.
- **View:** `List String` (lines painted via `Term.paint`). Rather than
  requiring a separate `(Int, Int) -> model -> List String` view signature,
  terminal size arrives via the `Resized` subscription (and initial `flags` or
  first `Resized` event), keeping `view : model -> List String` uniform with
  `App`. (See §8.4 for the alternative.)

### 4.3 `std/live`: multi-session browser apps

`std/live` keeps its entire server-rendered, WebSocket-patched, multi-session
architecture, exposed as a `Driver`:

- **Driver:** `Live.driver : Live.Config flags model msg proj cache -> Driver flags model msg view (Live.Eff msg) (Live.Sub msg) Int`.
  The seven `serve*` variants (`serve`, `serveCached`, `serveProjected`,
  `serveProjectedBody`, `serveRouted`, `serveRoutedStatus`, `serveRoutedReads`)
  collapse into fields on `Live.Config` (with `Live.config` defaults and small
  helpers `Live.withProjection`, `Live.withRoutes`, `Live.withDurable`).
- **Effects (`Live.Eff msg`):**
  - Async / session effects: `Navigate Int String`, `Visit Int String`,
    `Emit Int String String`.
  - In-turn synchronous effects ([MVU effects](2026-11-29-MVU-EFFECTS.md)):
    `Append JN.Journal (List String) (Result Int String -> msg)`,
    `Put KV.KvLog String J.Value (Result Unit String -> msg)`,
    `WriteFile String String (Result Unit String -> msg)`,
    `Now (Int -> msg)`, `Took (Int -> msg)`.
  - `Live.driver` preserves the exact in-turn contract: durable writes execute
    in order after `update` and before any WebSocket broadcast, feeding their
    `Result` back through `update` in the same turn and withholding broadcast
    when a durable write fails.
- **Subscriptions (`Live.Sub msg`):** `Joined (Int -> msg)`,
  `Left (Int -> msg)`, `Refused (Int -> String -> msg)`,
  `SyncClientState Int msg`.
- **View & projection:** Single-session or shared-view Live apps use
  `view : model -> View.Node msg` directly. Multi-session apps that need
  per-session projection (`project : Int -> model -> proj`) and per-session
  statics/dynamics caching configure them on `Live.driver` (see §8.4).

### 4.4 `--embed` host drivers

Programs compiled with `--embed` ([POSIX-EMBED.md](POSIX-EMBED.md)) for SwiftUI,
C/C++, or mobile shells can wrap an `App` in an `Embed.driver` that exports
`init`, `dispatch`, and `render` over the C boundary. Because `std/mvu` is pure
and independent of POSIX actors or sockets, the same `App` runs embedded in a
native host UI, in headless `Mvu.play` tests, or under `Live.driver` /
`Game.driver`.

## 5. Layer placement, safety, and specialization

### 5.1 `std/layers.tsv`

Today `std/mvu`, `std/game`, `std/termapp`, and `std/live` all sit in `extbase`,
while `std/term` sits in `base`.

Because the proposed `std/mvu` core has zero OS, actor, or I/O imports, it
qualifies for **`builtin`** (or **`base`**) under the layer gate
([std layer gate](2026-12-09-STD-LAYER-GATE.md)):

- Putting `std/mvu` in **`builtin`** lets pure MVU state machines and headless
  `Mvu.play` / `Mvu.turn` tests compile under `profile builtin.` and
  `profile base.` without pulling in `extbase`.
- Surface drivers remain in **`extbase`** (`std/game`, `std/live`, and either
  `std/termapp` as a thin driver module or `Term.driver` in `std/term` if
  `std/term` stays in `base` — see §8.2).

### 5.2 Safety, regions, and typed actors

- `std/mvu` itself requires **no `unsafe`** and passes `| pure` checks on every
  combinator (`Cmd.map`, `Sub.map`, `step`, `turn`, `play`, `replay`).
- Surface drivers retain their existing actor-loop approvals in
  `Safety.approvedLibraries`, their `Sys.loop` turn-region reclamation
  (constant memory across frames/turns), and typed actor mailboxes
  (`Actor q`, `Self q`, `Reply r` from [typed actors T4](2026-12-13-TYPED-ACTORS-T4.md)).
- As noted in [record update ownership](2026-11-10-RECORD-UPDATE-OWNERSHIP.md),
  MVU `model` remains unrestricted because `view` and `subs` read the retained
  model between turns.

### 5.3 Callback specialization in hot loops

The 26 November review ([MVU alignment](2026-11-26-MVU-ALIGNMENT-INTENT.md))
flagged that passing `init`/`update`/`subs`/`view` through a generic runner
(`AS.run`) produced `<dynamic>` calls against QOS's own performance rule.
`Mvu.run driver app` must not reintroduce `<dynamic>` dispatch in `Game.driver`'s
per-frame loop.

Probed against `9be817eb` with `fpr build --remarks` on a multi-driver
prototype (`Mvu.run (Game.driver ...) gameApp` over `Sys.loop`):

- `Mvu.run` inlines, `Mvu.app { init, update, subs, view }` unpacks, and
  `Core.Typed.Callback` specializes `init`, `update`, `subs`, and `view` inside
  `Game.driver`'s `Sys.loop` to direct calls with **zero** `<dynamic>` remarks
  on the hot loop (only `decodeKey` invoking the user's `GKeys` closure stays
  dynamic, matching `std/game` today).
- **Driver rule:** recursive driver helpers that take a packed `App` parameter
  and unpack it inside the recursion *do* emit `<dynamic>` remarks, because
  `Core.Typed.Callback` does not specialize through constructor fields across
  recursive calls. Real drivers must unpack `(App ini upd sbs vw) = app` once
  at driver entry before entering any recursive loop.
- Acceptance for M1 still requires verifying `--remarks` on the full QOS
  `mods/gamerun` frame loop.

## 6. Migration

Migration is phased so existing apps (`pos1`, `inventory`, `logbook`,
`printer-host`, `media`, `Dungeon`, `Terra II`, `termapp` examples, QOS apps)
keep building at every step.

| phase | what | done when |
|---|---|---|
| M0 | Add the pure MVU core (`Cmd`, `Sub`, `App`, `Driver`, `run`, `step`, `turn`, `play`, `replay`) under a staging module or additive exports; add unit and headless-runner tests | pure core compiles under `profile builtin.` with zero `unsafe`; `Mvu.play`/`Mvu.turn` green |
| M1 | Move `std/game` onto core `Cmd`/`Sub`/`App`; move the current `std/mvu` frame-loop / `renderWorker` / `EventTurn` driver into `std/game` as `Game.driver`; adapt QOS `mods/gamerun` and migrate Dungeon and Terra II | Dungeon and Terra II headless traces and QOS frame benchmarks match; zero `<dynamic>` calls in `Game.driver` hot loop |
| M2 | Rebase `std/termapp` onto `Mvu.run Term.driver` (retiring its duplicate `Cmd`/`Sub`/loop types); add headless `Mvu.play` tests for terminal examples | terminal examples pass both live TTY checks and new headless tests |
| M3 | Rebase `std/live` onto `Mvu.run (Live.driver cfg)`; keep `Live.serve*` as thin shims over `Live.driver` for one release; unify `Live.turn`/`Live.replay` with `Mvu.turn`/`Mvu.replay` | `pos1`, `inventory`, `logbook`, `media`, `signkey`, and `liveturn` golden tests pass with identical wire frames and in-turn failure semantics |
| M4 | Remove legacy `std/mvu` actor-driver exports, standalone `std/termapp` types, and deprecated `Live.serve*` shims; update `std/layers.tsv` and `docs/2026-09-20-STD.md` | one `std/mvu` in `std/`, all `check_base` / `check_std` / QOS checks green |

**Positive tests:**
- One shared counter/timer `App` (using `After`, `Every`, `Quit`) compiled and
  run identically under `Mvu.play`, `Term.driver`, `Game.driver` (with
  `textRender`), and `Live.driver`.
- Golden parity for `liveturn` (in-turn `Append`/`Put` failure withholds
  broadcast), `pos1` / `media` WebSocket wire captures, and Dungeon / Terra II
  headless replay traces.

**Negative tests:**
- Passing a `Game.Eff` app to `Live.driver` or a `Term.Sub` app to
  `Game.driver` is a compile-time type error.
- Importing `std/mvu` from a `profile builtin.` module succeeds, while
  importing `std/live` or `std/game` from `profile builtin.` is refused by the
  layer gate.
- `Game.driver` hot-loop check fails if `update` or `view` degrades to a
  `<dynamic>` call.

## 7. Alternatives considered

- **One literal event loop inside `std/mvu`.** Rejected. A 60 fps game loop
  with a persistent render worker, a single-user raw-TTY loop with signal
  restore, and a multi-session WebSocket server with in-turn durable writes
  have fundamentally different scheduling and failure models. Forcing them into
  one loop would either leak WebSocket/journal concepts into games or cripple
  `std/live`'s durability guarantees.
- **A universal view / widget IR across all surfaces.** Rejected. Browser CSS
  and DOM patching (`std/ui`/`std/view`), terminal line diffing (`Term.paint`),
  and 2D/3D game layers/meshes have little in common; a lowest-common-denominator
  IR would make every surface worse.
- **Keep four separate frameworks and align only naming conventions.** Rejected.
  It leaves `After`/`Run`/`Quit`/`Every` duplicated across four incompatible
  ADTs, keeps three separate headless test runners, and still requires every
  user to learn four entry-point families.
- **Model MVU commands using experimental named `Effect`/`Coeffect` handlers**
  ([effects proposal](2026-12-02-EFFECTS-PROPOSAL.md)). Rejected for 1.0.
  Under the [8 December goal amendment](2026-12-08-V1-GOAL-AMENDMENT.md), named
  effects are opt-in/experimental (`profile base, effects.`), whereas MVU must
  work out of the box in `profile base.`. Representing commands as ordinary
  data (`Cmd eff msg`) also makes inspection, batching, and deterministic
  `Mvu.play` replay trivial without effect-handler machinery.

## 8. Open points

1. **Naming transition during M0–M4.** `std/mvu` already exists and is imported
   by QOS and existing tests. Should M0 land the pure core in a temporary
   module (e.g. `std/mvucore`) and swap it into `std/mvu` at M4, or add the
   new types directly to `std/mvu` and deprecate the old `MVU.run*`/`MC`/`Ev`
   exports in place?
2. **Layer placement of `std/mvu` and `Term.driver`.** Placing pure `std/mvu`
   in `builtin` lets `profile builtin.` and `profile base.` code write and
   headlessly test MVU state machines. If `std/mvu` is in `builtin` (or `base`),
   `Term.driver` could move back into `std/term` (`base`), letting `std/termapp`
   be retired completely — or stay in `extbase` if we want all drivers in one
   layer.
3. **In-turn synchronous effects in `std/live`.** `Live.Append`, `Put`,
   `WriteFile`, `Now`, and `Took` run synchronously before broadcast, whereas
   `Live.Run` and `After` are asynchronous. Keeping both inside `Live.Eff` and
   letting `Live.driver` dispatch in-turn variants before broadcast is simplest
   for app code; the alternative is a distinct `Sync` constructor on core
   `Cmd` so any driver can distinguish pre-render synchronous effects from
   async ones.
4. **View context (`model -> view` vs `ctx -> model -> view`).** Today
   `std/termapp` passes `(Int, Int)` into `view`, `std/mvu` passes `(w, h)`,
   and `std/live` passes `(sid, proj, cache)`. Keeping `App.view : model -> view`
   is cleanest for single-surface apps (with terminal size delivered via
   `Resized` and multi-session projection configured on `Live.driver`). An
   alternative is adding a `ctx` parameter (`view : ctx -> model -> view`, with
   `ctx = Unit` for games) so `Term` and `Live` views stay pure functions of
   `(ctx, model)` without storing viewport dimensions in `model`.
5. **Typed-Core callback specialization on full `mods/gamerun`.** The
   `9be817eb` prototype confirmed zero `<dynamic>` calls on `Game.driver`'s
   `Sys.loop` when `App` is unpacked before any recursive helper (§5.3); M1
   still needs to verify the same holds once the full `renderWorker` and
   `EventTurn` machinery moves into `std/game`.
6. **Sol alignment.** `sol/lib/live.sol` currently mirrors `std/live`'s old
   `serveApp` API ([Sol live app](2026-11-27-SOL-LIVE-APP.md)). Once `std/mvu`
   is pure and loadable in Sol (like `std/ui` and `std/view`), `sol/lib/live.sol`
   can expose the same `Live.driver` over `Mvu.run`, letting the same `App`
   definition run in Sol during development and compile natively for deployment.
   **Done, 24 December:** [One Live app, run by Sol or
   compiled](2026-12-24-ONE-LIVE-APP-SOL-AND-NATIVE.md).
