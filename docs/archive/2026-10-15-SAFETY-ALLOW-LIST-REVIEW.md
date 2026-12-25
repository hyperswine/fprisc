# The safety allow-list, reviewed: 36 std modules admitted, four apps compiled safe

Date: 2026-10-15. Kind: review and implementation record. Item 1 of
[2026-10-15-DESIGN-GOALS-AUDIT.md](2026-10-15-DESIGN-GOALS-AUDIT.md), the
first step of [2026-10-15-DESIGN-GOALS-REVIEW.md](2026-10-15-DESIGN-GOALS-REVIEW.md).

## What the list is

The safe/unsafe line ([2026-08-25-SAFETY.md](2026-08-25-SAFETY.md)) stops
its taint at the library boundary: a module on `approvedLibraries`
(`compiler/Safety.hs`) is the vetted set, whose recursive internals are
marked `unsafe` honestly but whose public functions may be called from safe
code. A module OFF the list is checked as if it were part of the program,
so every public function of it that sits over a marked helper is refused
in a safe program. 36 of 88 std modules were off the list; the three
applications carried `unsafe base.` at the top, which switches the whole
check off, and so nobody saw it.

## The review

Every `unsafe`-marked function in the 36 modules was read (the dump is
reproducible: the `: unsafe` signatures and their clauses). They fall into
three kinds, all of which the modules already on the list contain:

| Kind | Modules | What the helpers are |
| --- | --- | --- |
| Structural recursion over data | browsercalc, browsermedia, clientcalc, javascript, mqtt (`utfGo`, `continuation`, `filterLevels`, `decodeFrames`), printertelemetry (`scan`), reloadcatalog, sessionauth, watch (`forward`, `findCandidate`), httpclient (`controls`, `tokenGo`, `fieldValue`, `digits`, `firstDelimiter`, `hexGo`) | an index advancing to `strlen`, a list consumed, an AST walked; a measure would prove each, and none has one yet |
| I/O loops bounded by a budget and a limit | httpclient (`line`, `headers` with count <= 100, `untilEnd`, `chunked` with chunks < 65536, `response` with interim < 8), mjpeg (`headerGo`), transport (`someGo`, `exactGo`, `writeGo`: zero progress is a `DriverViolation`), connect (`attempts` over the address list, `establishing`), crypto (`await`), resolver (`resolving`), tls (`drive`) | each step either makes progress toward a stated limit or waits under `R.gate budget`, which refuses when the deadline passes; this is `std/stream`'s `readGo` shape, already on the list |
| Linear forwarding facades (2026-10-17) | ownedtransport, ownedmqtt | no new recursion or unsafe-marked helpers; consume/rebuild one owner around existing vetted transport/TLS/MQTT mechanisms; terminal close and failed creation release the native lease |
| Pure bounded arithmetic (2026-10-17) | pagination | no recursion or unsafe helpers; positive-size/nonnegative-count contracts and checked scalar work/allocation declarations |
| Pure MVU runners (2026-12-17) | mvucore | No unsafe helpers. Batch traversal descends through strict subterms. Synchronous commands and replies decrease the per-turn budget. |
| Measured list reversal (2026-12-15) | listcore | `revOnto` handles both list constructors and recurses only on the tail with `measure xs`. No unsafe helpers. `stdcheck` confirms structural descent but leaves the cost opaque. |
| Measured test reporting (2026-10-31) | test | no unsafe helpers; `report` consumes its input list with `measure checks`; comparisons, checked counters, string interpolation and the existing `print` primitive implement the assertions and output |
| Unified browser & client UI facade (2026-11-01) | browser | no unsafe helpers; re-exports measured `browsercalc`, `clientcalc`, `browsermedia`, `javascript`, `browserconsole`, `browserstorage`, `browserformfill`, `browserfeedback`, `browserautocomplete`, `livemetrics`, `livenotice`, and `money` |
| Compiler-generated table (2026-11-18) | keyedlist | no unsafe helpers; the table a keyed-list fold is rewritten onto (`compiler/Frontend/KeyedListFold.hs`): tuple plumbing over std/mutmap's operations and primitives, and one recursion, `emit`, with `measure ord`; `fpr --stdcheck` passes |
| Actor loops that run until stopped | readiness (`begin`, `waker`, `waking`, `loop`), watch (`watch`, a poll every 300 ms) | servers by design, as `std/poller` and `std/tcp` are |

Eighteen modules have no `unsafe` function at all (appearance,
browserautocomplete, browserconsole, browserfeedback, browserformfill,
browserstorage, gitrevision, livemetrics, livenotice, livereload, money,
mqttclient, mqttsession, native, osconnection, reload, sockettransport,
watchedtransport); they were refused only through the modules they call.
`checkdemo` is a demonstration of the cost checker with an intentionally
unsafe `main`.
`std/ui` (added the same day, [2026-10-15-STD-UI.md](2026-10-15-STD-UI.md)) has no
`unsafe` function: it is records, cases and List functions over std/view.
`std/journal` (the same day): one `unsafe` function, `serve`, the owner's actor
loop, of the third kind.

Nothing found asks for more than the list already trusts, so all 36 are
admitted. The list now holds every std module, and `tests/check_trust.py`
(run from `check_base.py`) refuses a std module that is not on it or an
entry whose file is gone. A new module is admitted by adding it to the
list AND a line to the table above saying what its unsafe helpers are.

## What was not done, on purpose

Admission is trust, not proof. The structural recursions of the first kind
could carry measures and leave `unsafe` altogether (`controls text at` is
`measure (strlen text - at)`); that is the right next move for the
modules the apps lean on (httpclient, mqtt, javascript, clientcalc), and it
is library work with its own tests, not part of admitting them.

## The applications, compiled safe

With the list complete, the apps' own refusals were the ones the audit
counted: todo 1, logbook 1, inventory 7, pos1 20. All are gone and the four
files open with `profile base.`:

- **Index loops over a string** (`numGo`, `sbGo`, `wdGo`, `seGo`, `cWhole`,
  `cFrac`) carry `(i : Int | measure (n - i)) -> (n : Int)`. The checker
  wants the floor visible: `cFrac`'s `| i >= n or mul == 0` had to become
  two clauses, since a disjunctive guard does not show that the measure is
  at least 0 on the recursive clause.
- **`stretch n`** (the password hash's 200 rounds) carries `measure n`,
  with a `| n <= 0` guard in place of a literal `0` pattern, which the
  checker does not read as the floor.
- **List searches and filters** (`sGet`, `sDel`, `findP`, `mapP`, `live`,
  `dropStaff`, `findSale`, `pinOk`, `qtyOf`, `covered`, `takeN`,
  `noteKind`) became `List.find`, `List.filter`, `List.map`, `List.take`,
  `List.any` and `List.append`: shorter, and recursion through the library
  is the sanctioned kind.
- **`run`/`runW`** (pos1's console) were mutually recursive only for the
  `help` word, which now answers directly.
- **logbook's `load`** recursed to clamp a page past the end; it now
  fetches at most twice and does not recurse.
- **todo's `dropGo`** counts bytes remaining with `measure k` instead of an
  index that goes to -1.

## Evidence

`fpr build` of todo, logbook, inventory and pos1 as `profile base.`
programs; `tests/check_trust.py`; the suites and the apps' own checks
(`check_std`, `check_pos_reload`) as recorded in the commit.

## Added 17 November 2026

- `std/game.fpr`: no unsafe helpers. Every recursion carries a measure, the test runner's task chain included (a fuel count that fails loudly when it runs out); `fpr --stdcheck` passes.
- `std/keys.fpr`: integer literals and four one-line adders; no recursion, no unsafe helpers (26 November).

## Added 18 November 2026

- `std/keyedlist.fpr`: no unsafe helpers. The compiler puts it into programs it rewrites (keyed-list folds, [2026-11-18-KEYED-LIST-FOLDS.md](../2026-11-18-KEYED-LIST-FOLDS.md)), so it must never be the reason a safe program is refused. Its one recursion, `emit`, carries `measure ord`, and `fpr --stdcheck` passes. It calls std/mutmap, which is now also admitted below.

## Added 21 November 2026

- `std/bytes.fpr`: no unsafe helpers; non-recursive byte buffer wrapper over `Vec.set` and `Vec.pack`.
- `std/fixedmap.fpr`: no unsafe helpers; non-recursive linear wrapper over `fixedmap*` primitives.
- `std/hashmap.fpr`: no unsafe helpers; every recursive helper (`insertAllGo`, `getGo`, `bucketGet`, `bucketPut`, `bucketDrop`, `pair`, `insGo`, `altGo`, `foldGo`, `foldBucket`, `rev`, `mapGo`, `mapBucket`) carries a verified termination `measure`. Privileged `nodeGet`/`nodeWith`/`nodeSet` access remains gated separately in `compiler/Compile.hs`.
- `std/mutmap.fpr`: no unsafe helpers; linear wrapper over `mutmap*` primitives, and its one recursion (`insertAll`) carries `measure kvs`.
- `std/vector.fpr`: no unsafe helpers; non-recursive linear wrapper over `Vec.*` primitives.


## Added 25 November 2026

Deprecated compatibility copies, restored to std until v0.17.0 so
pre-0.15.0 imports of modules that moved to `examples/` keep compiling.
Each file is a verbatim copy of its canonical examples source plus a
`deprecated "…" .` pragma. Unsafe helpers are whatever the examples
file already had (they were on this list when they lived in std). New
code should not add a dependency on these paths.

- `std/appearance.fpr` (canonical: `examples/lib/appearance.fpr`)
- `std/pagination.fpr` (canonical: `examples/lib/pagination.fpr`)
- `std/gitrevision.fpr` (canonical: `examples/lib/gitrevision.fpr`)
- `std/mjpeg.fpr` (canonical: `examples/lib/mjpeg.fpr`)
- `std/money.fpr` (canonical: `examples/lib/money.fpr`)
- `std/printeralertcodes.fpr` (canonical: `examples/printer-dashboard/printeralertcodes.fpr`)
- `std/printeralerts.fpr` (canonical: `examples/printer-dashboard/printeralerts.fpr`)
- `std/printertelemetry.fpr` (canonical: `examples/printer-dashboard/printertelemetry.fpr`)
- `std/sessionauth.fpr` (canonical: `examples/printer-dashboard/sessionauth.fpr`)
- `std/checkdemo.fpr` (canonical: `examples/checkdemo.fpr`)

## Added 27 November 2026

- `std/jsondoc.fpr` (replaces the `sol/lib/json.sol` entry; [2026-11-27-SOL-STD-LIBRARIES.md](../2026-11-27-SOL-STD-LIBRARIES.md)): structural recursion over the text, of the first kind above. The parser's cursor helpers (`ws`, `value`, `array`, `object`, `digits`, `stringGo`, `escape`, `unicode`, `hexGo`) advance an index to `strlen` or stop with an error, and container recursion is bounded by the depth limit `parseWith` checks; the renderers (`render`, `prettyAt`, `quoteGo`) walk the value or advance through the string. No measures yet. `sol/lib/test.sol` left the list with its file: `std/test.fpr` serves both sides.

## Added 10 December 2026

- `std/media.fpr` and `std/mediajs.fpr` ([2026-12-10-STD-MEDIA.md](../2026-12-10-STD-MEDIA.md)): no
  recursion and no unsafe helpers. std/media builds std/view nodes, the engine's configuration as
  std/javascript and std/clientcalc expressions with maps and folds over a table's moves, a video's tracks
  and a ladder's rungs; std/mediajs is a list of std/javascript statements.

## Added 11 December 2026

- `std/ed25519.fpr` and `std/signkey.fpr` ([2026-12-11-STD-SIGNKEY.md](../2026-12-11-STD-SIGNKEY.md)):
  no unsafe helpers. std/ed25519's recursion all has measures (the bits of a scalar, the bytes of a
  string, a fuel for square and multiply); std/signkey builds std/view nodes and a list of
  std/javascript statements, and verifies with std/ed25519.
- `std/typedactor.fpr` ([2026-12-13-TYPED-ACTORS-T0.md](../2026-12-13-TYPED-ACTORS-T0.md)):
  no recursion of its own. `unsafeFromInt` takes the caller's word for a mailbox's
  message type, and that mark passes through this list to every caller. The other
  casts are on handles the module made itself.

## Open

- Measures for the first-kind helpers in the library (above).
- A reason, per module, written where the module is: the table here is the
  register, but a header comment in each module naming its unsafe kind
  would make the review local.

## 15 December 2026

- `std/api.fpr` decodes typed requests and builds read routes. Its adapter
  uses HTTP and stream interfaces. There are no local unsafe declarations.
- `std/txn.fpr` runs a pure transaction body and passes retry delays to the
  explicit IO timer. Attempts decrease and the driver retains the owner
  throughout the decision. No local unsafe declarations.
- `std/persistent.fpr` ([2026-12-19-REACTIVE-SERVICES-PROPOSAL.md](../2026-12-19-REACTIVE-SERVICES-PROPOSAL.md))
  is record updates and comparisons on a field's revision counters. It has no
  recursion, no IO and no local unsafe declarations.

## 24 December 2026

None of these declares anything unsafe.

- `std/livewire.fpr`, `std/livefields.fpr` and `std/kvlines.fpr`
  ([2026-12-24-ONE-LIVE-APP-SOL-AND-NATIVE.md](../2026-12-24-ONE-LIVE-APP-SOL-AND-NATIVE.md))
  came out of `std/live` and `std/kvlog`, for Sol's server to share. They read and
  write text; their recursion is over a list or a string, with a measure.
- `std/apischeme.fpr`, `std/apiclient.fpr` and `std/apihttp.fpr`
  ([2026-12-24-TYPED-WRITE-APIS.md](../2026-12-24-TYPED-WRITE-APIS.md)): the first is
  recursion over a described type, with measures; the others have none of their own.
  `std/apihttp` sends with `std/http` and reads a key's file and the clock.
