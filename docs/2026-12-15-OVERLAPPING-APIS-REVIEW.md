# Overlapping APIs and duplicated mechanisms across FP-RISC and QOS

Kind: review, no code changed. Written against `fprisc` `86c850b9` and `qos`
`91feb59` (15 Dec 2026).

Cross-references: [Unified MVU with surface drivers](2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md),
[Pre-1.0 API and bug audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md),
[One library for FP-RISC and Sol](2026-11-27-SOL-STD-LIBRARIES.md),
[Only typed actor handles: phase T4](2026-12-13-TYPED-ACTORS-T4.md),
[The std layer gate](2026-12-09-STD-LAYER-GATE.md).

## 0. Scope

This review inventories places across `fprisc` and `qos` where two or more
modules, wire shapes, or workflows solve the same problem, outside the four
`fprisc` MVU frameworks already covered in
[Unified MVU with surface drivers](2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md)
and the items already decided in
[Pre-1.0 API and bug audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md). It also
separates genuine duplication from layered modules that only look similar at a
glance.

## 1. High-leverage overlaps in `fprisc`

### 1.1 `sol/lib/*.sol` duplicating `std/*.fpr`

[2026-11-27-SOL-STD-LIBRARIES.md](2026-11-27-SOL-STD-LIBRARIES.md) established
that Sol can import FP-RISC `std/` modules directly (`std/jsondoc`, `std/test`,
`std/ui`, `std/view` already run on both sides). Despite that, `sol/lib/` still
maintains parallel `.sol` libraries alongside `std/`:

| `sol/lib/` file | `std/` counterpart(s) |
|---|---|
| `sol/lib/cli.sol` | `std/cli.fpr` |
| `sol/lib/config.sol` | `std/config.fpr` |
| `sol/lib/digest.sol` | `std/digest.fpr`, `std/sha.fpr` |
| `sol/lib/http.sol` | `std/http.fpr` |
| `sol/lib/live.sol` | `std/live.fpr` (24 December: one meaning, two servers; what they share is in `std/livewire`, `std/livefields`, `std/kvlines` and `std/mvu`) |
| `sol/lib/proc.sol` | `std/proc.fpr` |
| `sol/lib/ui.sol` + `sol/lib/webstyles.sol` (29.7 KB) | `std/ui.fpr`, `std/view.fpr` |
| `sol/lib/web.sol` | `std/http.fpr`, `std/live.fpr` |

### 1.2 Two full JSON modules (`std/json` vs `std/jsondoc`)

Both `std/json.fpr` and `std/jsondoc.fpr` live in `std/` (`builtin` layer) and
implement full RFC JSON lexers, number parsers, `\uXXXX` + surrogate-pair UTF-8
decoders, and string escapers, but expose incompatible types and conventions:

| aspect | `std/json.fpr` | `std/jsondoc.fpr` |
|---|---|---|
| AST type | `Value` (`Object (SortedMap String Value)`) | `Json` (`JObj (List (String, Json))`) |
| Key ordering | sorted by key (`SortedMap`) | input order preserved; duplicate keys kept |
| Accessors | `Option` (`field`, `asString`, `at`) | `Result` (`get`, `text`, `path`, `at`) |
| Extras | `Wire` codecs (`fromWire`/`toWire`/`encode`/`decode`) | admission `Limits` (`parseWith`), `pretty`, `set`/`without`/`rename` |

Maintaining two separate parsers means bug fixes and edge-case hardening have to
land twice. Consolidating the parser core (or offering one canonical AST with a
`SortedMap` view) would remove the duplication.

### 1.3 Two FD readiness pollers (`std/poller` vs `std/readiness`)

Both `std/poller.fpr` and `std/readiness.fpr` spawn a single actor + `Sys.irqBind`
waker over `OS.watchOpen` with a timer fallback:

- `std/poller.fpr` is the older read-only, no-deadline watcher (`OS.watchArm`).
- `std/readiness.fpr` is the directional (`Readable`/`Writable`/`ReadWrite`),
  deadline-bound, cancellable-ticket replacement (`OS.watchArmEvents`) used by
  `std/transport`.

`std/poller` is strictly a subset of `std/readiness`.

### 1.4 Two actor APIs (`std/actor` vs `std/typedactor`) plus raw builtins

After [phase T4](2026-12-13-TYPED-ACTORS-T4.md) removed `Int` actor handles,
the runtime builtins (`spawn`, `send`, `receive`, `ask`), `std/actor`, and
`std/typedactor` all operate on the same `Actor q` / `Self q` / `Me` types,
leaving overlapping names and two request/reply protocols:

- **Duplicated verbs:** `spawnWith` / `startWith`, `sendSure` / `tellSure`,
  `sendOrDie` / `tellOrDie`, `tidy` / `tidy`.
  (`sendOrDie` and `tellOrDie` were removed on 25 December 2026 with the other
  twins that stopped instead of answering a `Result`:
  [the std error policy](2026-12-25-STD-ERROR-POLICY.md). The other pairs stand.)
- **Two request/reply envelopes:** `std/actor`'s `call`/`callSure`/`callWithin`/`callUntil`
  use `(Actor (Int, r), Int, q)` tuples (one reply type per service), whereas
  `std/typedactor`'s `call`/`callSure`/`callWithin`/`callUntil` carry linear
  `Reply r` inside the request constructor (per-request reply types).
- **Deprecated legacy waits:** `std/actor` still retains uncorrelated
  `sendAwait`, `awaitFrom`, `sendAwaitUntil`, and `awaitFromUntil` (marked
  deprecated on 13 Dec 2026) for QOS timer and UART wires.

### 1.5 Two transport surfaces (`std/transport` vs `std/ownedtransport`)

`std/ownedtransport.fpr` is a thin linear (`Connection 1 s`) facade re-exporting
`open`, `connectWith`, `adopt`, `readSome`, `readExactly`, `attemptRead`,
`writeAll`, `pause`, and `close` over `std/transport.fpr`'s unchecked
state-threaded `Connection s`. If the linear `Connection` is the intended
application surface, the unchecked layer can be kept internal or collapsed into
one module.

## 2. High-leverage overlaps in `qos`

### 2.1 Two additional MVU app contracts in QOS

Beyond `fprisc`'s four MVU modules, QOS defines two more independent MVU app
contracts (plus a pure child MVU in `programs/mods/panemvu.fpr` for Main's
built-in Files/Logs panes):

- **`sdk/qos/desktop.fpr`** — Main desktop plugins: module exports `init`,
  `update`, `view` (no `main`), wrapped by `tools/desktop-adapter.fpr.in`, using
  `D.Fetch token job` / `D.Arrived token result` and `programs/mods/scene2d`.
- **`qos/std/hosted.fpr`** — Editor's confined Run host (`programs/mods/runprog.fpr`):
  `{ init, update, view, subs }` record modelled on `std/term`, with its own
  `Key`, `Ev`, `Cmd`, `Sub`, linear `hostedtimers`, and `ToHost`/`ToProgram`
  wire protocol.

Both are natural candidates to become surface drivers under the unified
`std/mvu` proposal.

### 2.2 Three ways to structure and build QOS apps

- **SDK projects (`qos.toml` v1 or v2):** built with `qos build`, supporting
  `kind = "desktop"` (plugin `.qa` installed onto a disk) and `kind = "app"`
  (standalone process image run via `qos run`).
- **Contributor desktop apps (`desktop/<Name>/`):** use `app.toml` and export
  `appMain`, built with `tools/desktop-apps.sol` rather than `qos build`.
- **Native / process apps (`apps/`):** use hand-written manifests
  (`HelloProc.toml`, `TUIAppLauncher.toml`) and `tools/qbuild.sol pack`.

### 2.3 Four hot-reload modules in `qos/std/`

Alongside `fprisc`'s `std/reload.fpr`, `std/livereload.fpr`, and
`std/reloadcatalog.fpr`, `qos/std/` contains four reload modules:

| module | role |
|---|---|
| `qos/std/livereload.fpr` | low-level hot swap reading `apps/<id>.qa` from a direct `qlog` disk handle; header notes `std/loader` is the intended surface |
| `qos/std/loader.fpr` | Files-service loader that persists `sys/live` for boot replay |
| `qos/std/mvureload.fpr` | QOS adapter for `MVU.runLive` over `std/fs` + `fprisc/std/reload`; does not write `sys/live` |
| `qos/std/devreload.fpr` | development bridge from `std/compile` -> `std/qpublication` -> `std/mvu` event port |

### 2.4 Storage wire versions and startup paths (`qos/std/storage.fpr`, `qos/std/fs.fpr`)

- `qos/std/storage.fpr` defines both legacy uncorrelated `Rpc` (V1) and
  correlated deadline-carrying `TimedRpc` (V2) on the same `Rpc` sum type.
- `qos/std/fs.fpr` exposes four ways to start or reach the Files service:
  `serve` (standalone raw device), `serveBlock` (unmanaged block service),
  `startBlock` / `startBlockOn` (recoverable 3-generation owner gateway), and
  `connect` (namespace proxy forwarding to `/services/files/...`).

### 2.5 Root build and pin metadata

The `qos` repository root currently carries four pin/lock files (`fpr.lock`,
`fpr-pkg.lock`, `fprisc.lock.json`, `fprisc.path`) and three Makefiles
(`Makefile`, `dependency.mk`, `qos-app.mk`) alongside `release.toml` and the
`tools/*.sol` build scripts.

## 3. Already decided in the Pre-1.0 audit

Tracked in [2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md)
and not repeated here:

- **Three string APIs** (`strlen`/`charAt`/`substr` builtins, prelude `Str.*`,
  `String.*`) -> converging on `String.*`, `Str` dropped (B2 + N1).
- **Legacy CLI spellings** (`--profile=bare-metal`/`qos-native`/`qos-portable`,
  `--system=esp-idf`, `--target=riscv32imc`, `fprc`) -> removed (N3).
- **`Vector.Lin` duplicate pairs** (`at`/`put` vs `get`/`set`) -> keep
  `get`/`set`, drop `at`/`put` (N5).

## 4. Looks duplicated, but is justified

These modules share vocabulary or domain but serve distinct contracts and should
not be merged:

- **`std/journal` vs `std/kvlog` vs `std/store` vs `std/txn`** — Four distinct
  data models: an append-only text event log (`journal`), a single-file
  append-only JSON/Wire KV store with history (`kvlog`), a sharded multi-actor
  `Int`-keyed paginated collection (`store`), and pure in-memory transactional
  retry/rollback (`txn`; since 24 December [`txn/durable`](2026-12-24-DURABLE-TRANSACTIONS.md)
  keeps one in a `kvlog`). The only real internal duplication is the
  `Format` (`Lines`/`Fast`/`Compact`/`Small`) + `LF.ready` + group-commit
  `drain` boilerplate shared by `kvlog` and `store`.
- **`std/task` vs `std/job`** — `std/task` is parallel actor fan-out/join
  (`mapBoundedWithin`); `std/job` is the internal off-hart C broker seam for
  blocking Wi-Fi/BLE calls.
- **`std/map` vs `std/sortedmap` vs `std/fixedmap`** — Hash trie vs ordered tree
  vs fixed-capacity linear map; distinct ordering, allocation, and profile
  contracts.
- **`std/hostfs` vs `std/file`** — `std/hostfs` intentionally exposes only the
  two builtins FP-RISC and Sol share (`fileReadIfPresent`, `Sys.env`) so
  `std/config` runs on both sides; `std/file` wraps the full POSIX `Os.*`
  surface.

## 5. Suggested consolidation order

1. **Retire `std/poller` onto `std/readiness`** — smallest blast radius;
   `std/poller` is already a strict subset.
2. **Unify `std/json` and `std/jsondoc`** — removes a full duplicated parser in
   `builtin`.
3. **Retire `sol/lib/*` duplicates** (`ui.sol`, `webstyles.sol`, `cli.sol`,
   `config.sol`, `digest.sol`, etc.) onto shared `std/` modules as each passes
   `std-shared`.
4. **Collapse `std/actor` and `std/typedactor` overlap** once QOS timer/UART
   migrate off `sendAwait`/`awaitFrom`, and fold `std/transport` /
   `std/ownedtransport` into one linear-first surface.
5. **QOS-side cleanups** — fold `sdk/qos/desktop` and `qos/std/hosted` into the
   unified `std/mvu` driver model, retire `qos/std/livereload.fpr` and storage
   V1 `Rpc`, and converge `desktop/<Name>/` onto `qos.toml` / `qos build`.
