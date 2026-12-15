# Style and safety audit · 7 December 2026

Kind: catalogue only. No code was changed in the audit, and this pull request adds documentation only. It is the per-repo extract of a survey of the hyperswine fpr/Sol trees (ARI-53), measured against fprisc's own style docs.

Scanned from this repo's origin default branch at `c30420b5c71f` (`c30420b5c71ffba1f2edfb470a5d28694becde10`), 6–7 December 2026, Australia/Sydney (AEDT, UTC+11). The mechanical findings were collected at `95cffe19` (then `v0.18.0-87-g95cffe19`). origin/main at documentation time is `c30420b5c71f`, one later topic (vector-kernel emission). Counts were not re-run against that tip.

## Summary

This is the language, the standard library and the examples. The scan produced **1,023** findings (82 high, 399 med, 542 low): the largest share of any repo, as expected.

The dominant theme is that unsafety is still the default. There are **1,071** explicit `: unsafe` signatures (90 of them in `core/prelude.fpr` alone, which is the scheme layer) and **276** blanket `unsafe …` headers, against **661** measures and **682** preconditions — most of those measures are in tests, where they belong, and in `std/list.fpr`.

Trust is still by path: `compiler/Safety.hs` `approvedLibraries` hard-codes **98** source paths (84 under `std/`, 14 under `sol/lib/`). A comment two dozen lines above still says 88. Checked as the root file with fpr 0.18.0, **21** std modules have **95** unsafe functions with no `: unsafe` signature (including `std/mvu.fpr` 15, `std/poller.fpr` 11, `std/readiness.fpr` 10). They typecheck today only because the allow-list trusts them. The same pass found **17** functions still marked unsafe that the checker already proves safe, and **4** `| trusted pure` annotations in `std/list.fpr` and `std/vector.fpr`.

Effects have barely started: **1** of **689** `.fpr` files is on `profile base, effects.`, with 99 effect or pure annotations in the tree. Hand-rolled recursion is still common outside the prelude (93 list walks, 54 counting loops, 2 receive loops in `machine/esp-idf/examples`).

| severity | findings |
|---|---|
| high | 82 |
| med | 399 |
| low | 542 |
| **total** | **1023** |

| category | high | med | low | total |
|---|---|---|---|---|
| `trusted-reliance` | 9 | 13 | 0 | 22 |
| `unsafe-blanket` | 14 | 52 | 210 | 276 |
| `unsafe-sig` | 0 | 45 | 130 | 175 |
| `stale-unsafe-marker` | 0 | 0 | 17 | 17 |
| `actor-loop` | 0 | 2 | 0 | 2 |
| `hand-recursion` | 0 | 82 | 11 | 93 |
| `hand-loop` | 0 | 0 | 54 | 54 |
| `effects-coverage` | 0 | 1 | 0 | 1 |
| `duplicate-helper` | 59 | 199 | 0 | 258 |
| `long-function` | 0 | 5 | 13 | 18 |
| `hal-names` | 0 | 0 | 64 | 64 |
| `bool-case` | 0 | 0 | 19 | 19 |
| `naming` | 0 | 0 | 23 | 23 |
| `stale-comment` | 0 | 0 | 1 | 1 |

Scanner totals for this repo (line or file counts, not finding rows):

| measure | count |
|---|---|
| `.fpr` files | 689 |
| `.sol` files | 270 |
| Explicit `: unsafe` signatures | 1071 |
| Files on `profile base, effects.` | 1 |
| `| effect` / `| coeffect` / `| pure` annotations | 99 |
| `| effect IO` annotations | 3 |
| `measure` lines | 661 |
| Precondition lines | 682 |
| `|>` pipeline lines | 776 |
| `error` calls | 782 |
| Bare HAL name lines | 1296 |
| Two-arm Bool `case` lines | 327 |
| Headerless `.fpr` files | 333 |

## Style basis

The ideal style is taken from fprisc's own docs and from its best-written modules (`core/prelude.fpr`'s blessed list schemes, `std/list.fpr`'s measured range schemes). These pages live in [hyperswine/fprisc](https://github.com/hyperswine/fprisc):

| Source | Rule |
|---|---|
| [`docs/archive/2026-09-02-DESIGN_PATTERNS.md`](https://github.com/hyperswine/fprisc/blob/main/docs/archive/2026-09-02-DESIGN_PATTERNS.md) §5 | Recursion schemes and `\|>` wherever possible. Explicit recursion is the exception and should be justifiable on the spot. Prefer builtin composition; do not spam helpers. |
| DESIGN_PATTERNS §2–§4, §6 | Data-last argument order so values pipe; one config record with `Module.defaults`; MVU, with effects as data returned from `update`; `Str.*` over bare HAL names (D1, proposed); one spelling per operation (D2). |
| [`docs/2026-11-29-STYLE-SWEEP.md`](https://github.com/hyperswine/fprisc/blob/main/docs/2026-11-29-STYLE-SWEEP.md) | Receive loops belong on `Sys.loop`; two-arm Bool `case` becomes `if`; drop blanket `unsafe module.` headers; replace prelude aliases with std. |
| [`docs/2026-09-19-PROFILES.md`](https://github.com/hyperswine/fprisc/blob/main/docs/2026-09-19-PROFILES.md) | `unsafe base.` is the blanket marker; `profile base, effects.` turns on effects and coeffects; a file with no header is Base. |
| [`docs/2026-11-29-PRECONDITIONS-SWEEP.md`](https://github.com/hyperswine/fprisc/blob/main/docs/2026-11-29-PRECONDITIONS-SWEEP.md) | Turn argument-validation `Err` into preconditions; replace `unsafe` structural walks with `measure`. |
| [`docs/2026-12-02-SURFACE-ERGONOMICS-IMPACT-ANALYSIS.md`](https://github.com/hyperswine/fprisc/blob/main/docs/2026-12-02-SURFACE-ERGONOMICS-IMPACT-ANALYSIS.md) | Prefer measured `List.foldRange` / `mapRange` / `buildRange` (and the planned `Int.foldRange` / `Int.times`) over hand loops. |
| [`docs/2026-11-25-STDLIB-DEPRECATIONS.md`](https://github.com/hyperswine/fprisc/blob/main/docs/2026-11-25-STDLIB-DEPRECATIONS.md), `compiler/Infer/Builtins.hs:86` | Deprecated std module aliases were removed in v0.17.0. `intMax` / `intMin` are refused in new commits (Int is arbitrary-precision in v1.0). |

## Findings

Findings are grouped by category, then by severity. A category with 40 or fewer rows is shown in full; larger ones give the count and the highest-severity examples. Every count below was taken from the audit tables; nothing was invented.

### `trusted-reliance` (22: 9 high, 13 med)

The file or list is trusted by path, not by proof. A root check under fpr 0.18 reports unsafety that the trust list currently hides.

Default suggested fix: Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `compiler/Safety.hs:119` | high | approvedLibraries hard-codes 98 trusted source paths (84 std/, 14 sol/lib/); trust is by path, not proof | Shrink as std modules get measures; make the list empty by v1 or replace with checked certificates | L |
| `std/actor.fpr:48` | high | fpr 0.18 check of this module as root: 7 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (sendRetry, replyStale, callWithin, callSureWithin, replyUntil, session …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/mvu.fpr:132` | high | fpr 0.18 check of this module as root: 15 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (svcCall, portSync, eventsPort, drainOne, evsIn, liveEvent …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | L |
| `std/poller.fpr:44` | high | fpr 0.18 check of this module as root: 11 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (start, unbind, tell, notify, cancel, loop …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | L |
| `std/readiness.fpr:21` | high | fpr 0.18 check of this module as root: 10 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (start, startPolling, unbind, closeWatcher, dispatch, drain …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | L |
| `std/store.fpr:78` | high | fpr 0.18 check of this module as root: 8 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (openGo, spawnShard, serveFront, readThen, flush, appendTo …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | L |
| `std/task.fpr:15` | high | fpr 0.18 check of this module as root: 5 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (mapBounded, mapBoundedWithin, joinStep, collect, stop); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/term.fpr:66` | high | fpr 0.18 check of this module as root: 8 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (decode, keyAt, escapeAt, run, keys, flushPending …); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | L |
| `std/transport.fpr:96` | high | fpr 0.18 check of this module as root: 5 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (readSome, readExactly, writeAll, resolve, connectWith); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/clock.fpr:80` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (receiveWithin); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/crypto.fpr:20` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (finish); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/digest.fpr:125` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (sha256File); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/file.fpr:113` | med | fpr 0.18 check of this module as root: 2 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (walk, removeAll); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/job.fpr:30` | med | fpr 0.18 check of this module as root: 2 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (run, parseAll); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/json.fpr:111` | med | fpr 0.18 check of this module as root: 4 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (equal, render, parse, toWire); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/mqtt.fpr:219` | med | fpr 0.18 check of this module as root: 4 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (nextIdentifier, flush, received, next); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/printeralerts.fpr:15` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (hex); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/printertelemetry.fpr:104` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (bounded); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/program.fpr:45` | med | fpr 0.18 check of this module as root: 1 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (readLines); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/supervisor.fpr:43` | med | fpr 0.18 check of this module as root: 3 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (monitor, start, rest); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/tls.fpr:46` | med | fpr 0.18 check of this module as root: 2 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (upgradeWith, shutdown); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |
| `std/watch.fpr:36` | med | fpr 0.18 check of this module as root: 3 function(s) are unsafe (recursive or call unsafe) with no explicit `: unsafe` signature (deliverPair, findImage, watchFrom); it passes only because approvedLibraries trusts it | Add measures/preconditions so they are proved, or explicit `: unsafe` signatures; then drop the module from approvedLibraries | M |

### `unsafe-blanket` (276: 14 high, 52 med, 210 low)

A file-level `unsafe program/module/base/extbase` header marks every binding unsafe and hides real unsafety (STYLE-SWEEP, PROFILES).

Default suggested fix: Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures

This category is too large for a full table here. Showing 29 examples (all 14 high, 10 of 52 med, 5 of 210 low). 247 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `machine/builtin/esp32c3/build_app.sol:13` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32c3/check_board.sol:14` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32c3/check_endurance.sol:9` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32c3/check_journal.sol:10` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32c3/check_power.sol:13` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32c3/ota_slot.sol:24` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32p4/baremetal/build.sol:17` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32p4/baremetal/check.sol:18` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32p4/baremetal/check_ble.sol:11` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32p4/baremetal/check_flash.sol:13` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/builtin/esp32p4/baremetal/flash_bench.sol:25` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/esp-idf/examples.sol:14` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/esp-idf/run.sol:36` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `machine/tangnano20k/examples.sol:23` | high | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/livereload/app.fpr:5` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/livereload/interactive.fpr:3` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-camera.fpr:2` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-dashboard/authservice.fpr:3` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-dashboard/care.fpr:4` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-dashboard/filamentledger.fpr:9` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-host.fpr:4` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printer-telemetry.fpr:3` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/printers.fpr:5` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `examples/service.fpr:17` | med | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `tests/base/admission.fpr:1` | low | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `tests/base/deadlines.fpr:2` | low | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `tests/base/deadmail.fpr:5` | low | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `tests/base/inbox.fpr:2` | low | Blanket `unsafe program.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |
| `tests/base/intovf.fpr:1` | low | Blanket `unsafe base.` marks every binding unsafe and hides real unsafety | Move to `profile base, effects.` and give only the genuinely unsafe functions explicit signatures | M |

### `unsafe-sig` (175: 45 med, 130 low)

Functions that carry an explicit `: unsafe` signature. Prefer a `measure` or precondition so the checker can prove the function, or a measured std scheme.

Default suggested fix: Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme

This category is too large for a full table here. Showing 15 examples (, 10 of 45 med, 5 of 130 low). 160 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `core/prelude.fpr:85` | med | 90 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/build.sol:89` | med | 4 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/check.sol:35` | med | 11 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/audit.sol:51` | med | 3 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/check_ble.sol:34` | med | 6 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/check_coex.sol:38` | med | 14 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/check_station.sol:86` | med | 7 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/check_wifi_layout.sol:18` | med | 2 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/generate_bt.sol:90` | med | 1 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `machine/builtin/esp32c3/baremetal/radio/generate_wifi.sol:126` | med | 3 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `examples/antivirus.fpr:106` | low | 104 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `examples/lib/mjpeg.fpr:17` | low | 1 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `examples/mconf.fpr:81` | low | 67 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `examples/printer-dashboard/gateway.fpr:123` | low | 1 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |
| `examples/printer-dashboard/printertelemetry.fpr:102` | low | 1 function(s) carry explicit `: unsafe` signatures (first at this line) | Give each a `measure`/precondition so the checker proves it, or move it behind a measured std scheme | M |

### `stale-unsafe-marker` (17: 17 low)

Declared `unsafe`, but fpr 0.18 already finds the function safe.

Default suggested fix: Drop the `unsafe` marker

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `std/actor.fpr:143` | low | `reply` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/actor.fpr:154` | low | `awaitFrom` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/actor.fpr:240` | low | `awaitFromUntil` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/actor.fpr:282` | low | `boundary` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/job.fpr:19` | low | `wait` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:130` | low | `svcCallRes` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:178` | low | `port` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:195` | low | `portSyncRes` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:204` | low | `portAskRes` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:253` | low | `eventAskRes` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:381` | low | `renderWorker` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:419` | low | `loopM` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/mvu.fpr:490` | low | `frame` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/store.fpr:92` | low | `frontStart` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/task.fpr:22` | low | `start` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/vector.fpr:27` | low | `parMap` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |
| `std/vector.fpr:31` | low | `parMapReduce` is declared unsafe but fpr 0.18 finds it safe | Drop the `unsafe` marker | S |

### `actor-loop` (2: 2 med)

A hand-recursive `receive` loop. STYLE-SWEEP puts the turn function on `Sys.loop`.

Default suggested fix: Put the turn function on `Sys.loop` (STYLE-SWEEP)

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `machine/esp-idf/examples/cores.fpr:45` | med | `echo` is a hand-recursive receive loop | Put the turn function on `Sys.loop` (STYLE-SWEEP) | S |
| `machine/esp-idf/examples/posix-io.fpr:54` | med | `drain` is a hand-recursive receive loop | Put the turn function on `Sys.loop` (STYLE-SWEEP) | S |

### `hand-recursion` (93: 82 med, 11 low)

A list walked by explicit recursion (`Nil` / `::`) where a fold, map, filter or measured scheme fits (DESIGN_PATTERNS §5).

Default suggested fix: Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified

This category is too large for a full table here. Showing 15 examples (, 10 of 82 med, 5 of 11 low). 78 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `examples/antivirus.fpr:570` | med | `countUp` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `examples/antivirus.fpr:604` | med | `endsFrom` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `examples/ideal/measure.fpr:7` | med | `lsum` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `examples/ideal/measure.fpr:12` | med | `copy` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `examples/pos1.fpr:163` | med | `seGo` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `machine/esp-idf/examples/gpio.fpr:21` | med | `nth` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `std/clientcalc.fpr:82` | med | `intsGo` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `std/clientcalc.fpr:112` | med | `textsGo` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `std/clientcalc.fpr:165` | med | `astIntList` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `std/clientcalc.fpr:187` | med | `astTextList` walks a list by explicit recursion (Nil / ::) | Express as `List.fold`/`List.map`/`filter` (or a measured scheme); keep explicit recursion only when justified | S |
| `core/prelude.fpr:125` | low | `wireMap` walks a list by explicit recursion (Nil / ::) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:155` | low | `wireRev` walks a list by explicit recursion (Nil / ::) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:709` | low | `listAppend` walks a list by explicit recursion (Nil / ::) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:711` | low | `listLen` walks a list by explicit recursion (Nil / ::) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:769` | low | `fromTo` walks a list by explicit recursion (Nil / ::) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |

### `hand-loop` (54: 54 low)

A hand-rolled counting loop (`i + 1` against a bound). Prefer measured `List.foldRange`/`mapRange` or the planned `Int.foldRange`.

Default suggested fix: Use `List.foldRange`/`mapRange` (measured) or the planned `Int.foldRange`

This category is too large for a full table here. Showing 5 examples (, 5 of 54 low). 49 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `core/prelude.fpr:73` | low | `intFoldRangeGo` is a hand-rolled counting loop (i + 1 against a bound) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:175` | low | `strTakeGo` is a hand-rolled counting loop (i + 1 against a bound) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `core/prelude.fpr:210` | low | `strIndexGo` is a hand-rolled counting loop (i + 1 against a bound) (prelude primitive; it is the scheme layer itself) | Keep only where it implements the blessed scheme; otherwise route through listFold/listMap | S |
| `examples/antivirus.fpr:110` | low | `identRest` is a hand-rolled counting loop (i + 1 against a bound) | Use `List.foldRange`/`mapRange` (measured) or the planned `Int.foldRange` | S |
| `examples/antivirus.fpr:180` | low | `identEnd` is a hand-rolled counting loop (i + 1 against a bound) | Use `List.foldRange`/`mapRange` (measured) or the planned `Int.foldRange` | S |

### `effects-coverage` (1: 1 med)

How many files opt into `profile base, effects.` and how many effect, coeffect or pure annotations exist.

Default suggested fix: Move libraries to the effects profile and annotate effects/coeffects, narrowest first

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| (repo) | med | 1 of 689 .fpr files are on `profile base, effects.`; 99 effect/coeffect/pure annotations in total | Move libraries to the effects profile and annotate effects/coeffects, narrowest first | L |

### `duplicate-helper` (258: 59 high, 199 med)

The same top-level name is defined in three or more non-test files. Some hits are sibling modules that share an API name (`open`, `stop`); treat the raw count as an upper bound.

Default suggested fix: Keep one definition in a shared module (or use the std/prelude one) and import it

This category is too large for a full table here. Showing 30 examples (20 of 59 high, 10 of 199 med). 228 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `machine/builtin/esp32/pwm.fpr` | high | `open` is defined in 11 files: machine/builtin/esp32/pwm.fpr, machine/builtin/esp32c3/lib/file.fpr, std/file.fpr, std/journal.fpr, std/kvlog.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32/pwm.fpr` | high | `stop` is defined in 9 files: machine/builtin/esp32/pwm.fpr, machine/builtin/esp32c3/lib/ble.fpr, machine/builtin/esp32p4/lib/ble.fpr, std/mqtt.fpr, std/poller.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/build.sol` | high | `build` is defined in 9 files: machine/builtin/esp32c3/baremetal/build.sol, machine/builtin/esp32p4/baremetal/build.sol, machine/esp-idf/run.sol, machine/tangnano20k/board-host.sol, machine/virt/build-clint.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/build.sol` | high | `entry` is defined in 18 files: machine/builtin/esp32c3/baremetal/build.sol, machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/baremetal/radio/check_ble.sol, machine/builtin/esp32c3/baremetal/radio/check_coex.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/button.fpr` | high | `emit` is defined in 10 files: machine/builtin/esp32c3/baremetal/button.fpr, sol/scripts/system-report.sol, sol/scripts/text/csv-to-jsonlines.sol, sol/scripts/text/filter-stream.sol, sol/scripts/text/jsonlines-select.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | high | `bytesOf` is defined in 6 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol, machine/builtin/esp32c3/check_board.sol, machine/builtin/esp32p4/baremetal/check.sol, machine/esp-idf/run.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | high | `die` is defined in 9 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol, machine/builtin/esp32c3/check_board.sol, machine/builtin/esp32p4/baremetal/check.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | high | `hexDigit` is defined in 9 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/generate_bt.sol, machine/builtin/esp32p4/baremetal/check.sol, machine/tangnano20k/examples.sol, std/color.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | high | `specs` is defined in 12 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/baremetal/radio/check_ble.sol, machine/builtin/esp32c3/baremetal/radio/check_coex.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | high | `usageError` is defined in 14 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/baremetal/radio/check_ble.sol, machine/builtin/esp32c3/baremetal/radio/check_coex.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/audit.sol` | high | `absolute` is defined in 6 files: machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/build_app.sol, machine/builtin/esp32p4/baremetal/check.sol, tools/archive-smoke.sol, tools/sol-install.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/audit.sol` | high | `hexGo` is defined in 6 files: machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32c3/baremetal/radio/generate_bt.sol, std/http.fpr, std/json.fpr, std/jsondoc.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/check_ble.sol` | high | `observe` is defined in 7 files: machine/builtin/esp32c3/baremetal/radio/check_ble.sol, machine/builtin/esp32p4/baremetal/check_ble.sol, scripts/generate-printer-alert-codes.sol, sol/lib/project.sol, tools/pi-fixtures/active-region-e320c6.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/generate_bt.sol` | high | `field` is defined in 16 files: machine/builtin/esp32c3/baremetal/radio/generate_bt.sol, machine/builtin/esp32p4/baremetal/flash_bench.sol, machine/tangnano20k/examples.sol, machine/tangnano20k/isa.sol, sol/lib/csv.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/generate_wifi.sol` | high | `fields` is defined in 7 files: machine/builtin/esp32c3/baremetal/radio/generate_wifi.sol, machine/builtin/heap.fpr, sol/scripts/text/awk.sol, std/decode.fpr, std/jsondoc.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/generate_wifi.sol` | high | `header` is defined in 7 files: machine/builtin/esp32c3/baremetal/radio/generate_wifi.sol, machine/builtin/esp32c3/check_power.sol, sol/lib/http.sol, std/http.fpr, std/toml.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/radio_ota.sol` | high | `hex` is defined in 8 files: machine/builtin/esp32c3/baremetal/radio/radio_ota.sol, machine/tangnano20k/examples.sol, std/encoding.fpr, std/gitrevision.fpr, std/parse.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/radio_ota.sol` | high | `identity` is defined in 7 files: machine/builtin/esp32c3/baremetal/radio/radio_ota.sol, sol/lib/git.sol, std/reloadcatalog.fpr, std/watch.fpr, tools/publish-release-index-core.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/radio_ota.sol` | high | `program` is defined in 6 files: machine/builtin/esp32c3/baremetal/radio/radio_ota.sol, machine/builtin/esp32c3/ota_slot.sol, machine/builtin/esp32p4/baremetal/flash_bench.sol, sol/web/client.fpr, std/browser.fpr … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/check_board.sol` | high | `fail` is defined in 10 files: machine/builtin/esp32c3/check_board.sol, machine/builtin/esp32p4/baremetal/check_ble.sol, machine/builtin/esp32p4/baremetal/check_flash.sol, machine/builtin/esp32p4/baremetal/flash_bench.sol, machine/tangnano20k/board-host.sol … | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `core/prelude.fpr` | med | `ask` is defined in 4 files: core/prelude.fpr, std/kvlog.fpr, std/live.fpr, std/store.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `core/prelude.fpr` | med | `log` is defined in 3 files: core/prelude.fpr, std/game.fpr, std/math.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/compile.sol` | med | `compile` is defined in 4 files: machine/builtin/compile.sol, machine/builtin/esp32p4/baremetal/build.sol, machine/esp-idf/build.sol, tools/qualification-compile.sol | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `closeFail` is defined in 3 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol, machine/builtin/esp32p4/baremetal/check.sol | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `level` is defined in 4 files: machine/builtin/esp32c3/baremetal/check.sol, std/gpio.fpr, std/printertelemetry.fpr, std/tangnano20k/pin76.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `nowUs` is defined in 5 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/check_station.sol, machine/builtin/esp32p4/baremetal/check.sol, machine/esp-idf/run.sol, machine/tangnano20k/board-host.sol | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `receiveGo` is defined in 3 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/check_board.sol, std/ws.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `receive` is defined in 4 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/check_board.sol, std/tangnano20k/sd.fpr, std/ws.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/check.sol` | med | `setting` is defined in 5 files: machine/builtin/esp32c3/baremetal/check.sol, machine/builtin/esp32c3/baremetal/radio/audit.sol, machine/builtin/esp32p4/baremetal/check.sol, machine/tangnano20k/preset.sol, sol/lib/build.sol | Keep one definition in a shared module (or use the std/prelude one) and import it | M |
| `machine/builtin/esp32c3/baremetal/radio/audit.sol` | med | `common` is defined in 3 files: machine/builtin/esp32c3/baremetal/radio/audit.sol, std/gitrevision.fpr, std/live.fpr | Keep one definition in a shared module (or use the std/prelude one) and import it | M |

### `long-function` (18: 5 med, 13 low)

A function whose definition spans 60 lines or more.

Default suggested fix: Split into named steps / a `|>` pipeline of smaller functions

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `machine/tangnano20k/examples.sol:274` | med | `main` spans 85 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `std/file.fpr:61` | med | `remove` spans 97 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `std/view.fpr:583` | med | `declCss` spans 117 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `std/view.fpr:854` | med | `cssRule` spans 80 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tools/build-static-arena.sol:123` | med | `build` spans 100 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/connection.fpr:16` | low | `main` spans 69 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/eq-cheap.fpr:22` | low | `main` spans 73 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/eq.fpr:39` | low | `main` spans 67 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/readiness.fpr:44` | low | `main` spans 103 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/sockettransport.fpr:55` | low | `main` spans 95 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/sol-checks/cost.sol:42` | low | `main` spans 62 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/sol-checks/statements.sol:14` | low | `main` spans 83 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/std/fixedmap.fpr:110` | low | `main` spans 70 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/std/mqtt.fpr:25` | low | `main` spans 67 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/std/mutmap.fpr:84` | low | `main` spans 88 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/std/printertelemetry.fpr:10` | low | `main` spans 73 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/std/timedrecv.fpr:36` | low | `main` spans 82 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |
| `tests/tangnano20k_i32_core.fpr:11` | low | `run` spans 71 lines | Split into named steps / a `\|>` pipeline of smaller functions | M |

### `hal-names` (64: 64 low)

Bare HAL string names (`strlen`, `charAt`, `substr`, `chr`, `strcat`) instead of `Str.*` (DESIGN_PATTERNS §6 D1, proposed).

**Superseded 15 Dec 2026 (Jack):** the namespace is `String.*` and `Str` is removed ([pre-1.0 audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md) N1). Read every `Str.*` in the rows below as `String.*`.

Default suggested fix: Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed)

This category is too large for a full table here. Showing 5 examples (, 5 of 64 low). 59 further sites are counted in the summary table.

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `core/prelude.fpr` | low | 30 lines use bare HAL string names (strlen/charAt/substr/chr/strcat) | Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed) | S |
| `examples/antivirus.fpr` | low | 55 lines use bare HAL string names (strlen/charAt/substr/chr/strcat) | Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed) | S |
| `examples/ideal/todo.fpr` | low | 5 lines use bare HAL string names (strlen/charAt/substr/chr/strcat) | Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed) | S |
| `examples/inventory.fpr` | low | 36 lines use bare HAL string names (strlen/charAt/substr/chr/strcat) | Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed) | S |
| `examples/lib/mjpeg.fpr` | low | 7 lines use bare HAL string names (strlen/charAt/substr/chr/strcat) | Use `Str.*` (DESIGN_PATTERNS §6 D1, proposed) | S |

### `bool-case` (19: 19 low)

A two-arm `case … of True/False` that STYLE-SWEEP writes as `if`.

Default suggested fix: Write `if … then … else` (STYLE-SWEEP)

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `core/prelude.fpr` | low | 43 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `examples/inventory.fpr` | low | 44 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `examples/pos1.fpr` | low | 27 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `machine/builtin/heap.fpr` | low | 20 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `sol/examples/dtree.sol` | low | 9 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `sol/examples/terra.sol` | low | 29 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `sol/examples/todo.sol` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `sol/scripts/text/rx.sol` | low | 12 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `sol/scripts/version-compare.sol` | low | 4 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/dtree.fpr` | low | 11 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/float.fpr` | low | 8 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_dtree.fpr` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/matrix.fpr` | low | 6 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/sieve.fpr` | low | 9 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/sort.fpr` | low | 7 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/tree.fpr` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/tree_large.fpr` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/tree_limit.fpr` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |
| `tests/tangnano20k_stress/tree_near.fpr` | low | 3 two-arm `case … of True/False` matches | Write `if … then … else` (STYLE-SWEEP) | S |

### `naming` (23: 23 low)

A snake_case function name; the corpus uses camelCase.

Default suggested fix: Rename to camelCase

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `examples/checkdemo.fpr:29` | low | `post_fact_acc` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:30` | low | `fact_acc` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:37` | low | `mul_step` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:41` | low | `post_fact_fold` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:42` | low | `fact_fold` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:49` | low | `use_fact` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:55` | low | `use_fact_guarded` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:65` | low | `read_twice` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:75` | low | `try_step` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:78` | low | `bounded_retry` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `examples/checkdemo.fpr:84` | low | `core_read` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `sol/examples/example.sol:36` | low | `safe_div` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:33` | low | `post_fact_acc` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:34` | low | `fact_acc` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:41` | low | `mul_step` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:45` | low | `post_fact_fold` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:46` | low | `fact_fold` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:53` | low | `use_fact` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:59` | low | `use_fact_guarded` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:69` | low | `read_twice` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:79` | low | `try_step` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:82` | low | `bounded_retry` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |
| `std/checkdemo.fpr:88` | low | `core_read` is snake_case; the corpus names functions in camelCase | Rename to camelCase | S |

### `stale-comment` (1: 1 low)

A comment that no longer matches the code.

Default suggested fix: Fix the count or drop it from the comment

| file:line | severity | what's wrong | suggested fix | effort |
|---|---|---|---|---|
| `compiler/Safety.hs:90` | low | Comment says "all 88 approvedLibraries" but the list has 98 entries | Fix the count or drop it from the comment | S |

## Cross-repo items that affect this repo

- **approvedLibraries is the trust root for every std consumer.** Printer and logbook still import aliases this repo removed in v0.17.0; once those trees move to 0.18 they depend on the replacements named in `docs/2026-11-25-STDLIB-DEPRECATIONS.md`.
- **qos** pins this compiler in `fprisc.lock.json` at 0.18.0 (`84102710…`) but its Linux SDK workflow still downloads the 0.17.0 release.
- **qrepo** already pins 0.18.0 in `fpr.toml` and in `.github/workflows/editor.yml`.
- **printer, inventory and logbook** were extracted from this tree at `8a25e670` and still claim a Homebrew 0.12.0 test; they have no lock file.
- Haskell sources (the compiler itself) were out of scope for this catalogue.

## Suggested pre-v1 fix order

This is a suggested order only. Nothing in this pull request implements it.

1. **Drop stale markers and `| trusted pure` (S).** 17 functions fpr 0.18 already proves safe; 4 `| trusted pure` in `std/list.fpr` and `std/vector.fpr`; fix the "88 approvedLibraries" comment.
2. **Pay down std trust debt (L).** Give the 95 unsignatured unsafe std functions measures or explicit `: unsafe` signatures, starting with `std/mvu`, `poller`, `readiness`, `store`, `term` and `actor`. Then shrink `approvedLibraries` (98 paths) toward empty, or replace it with checked certificates, before v1.
3. **Replace blanket headers outside tests (M).** Machine and example `unsafe program.` / `unsafe base.` headers first; tests last.
4. **Recursion schemes and `Sys.loop` (S, many).** 93 list walks and 54 counting loops outside the prelude; 2 receive loops in `machine/esp-idf/examples`. Keep prelude primitives that implement the blessed schemes.
5. **Start effects coverage (L).** Move std libraries to `profile base, effects.` and annotate effects and coeffects, narrowest first. Today that is 1 of 689 `.fpr` files.
6. **Cosmetic sweep (S).** Bool `case` → `if` (327 sites, 43 in the prelude), bare HAL → `Str.*` once D1 lands (1,296 lines), snake_case names (23, mostly `examples/checkdemo.fpr`), split long functions (18).

## What was not checked

This catalogue is a mechanical scan plus a sampled fpr 0.18.0 (`84102710`) `--editor-json` pass, and a read of the sites that scan highlighted. It is not a proof, and it is not a runtime test.

**Out of scope for every repo in the survey**

- Mac-only code paths and macOS launchers.
- Native, QEMU and hardware runtime behaviour.
- The Playground archive (652 files, counted only, not catalogued).
- Haskell sources (the fprisc compiler, neomusic, NeoProlog, simple-risc) and other non-fpr/Sol languages.
- Docs snapshots and generated store blobs under `.fpr/`.

**Limits of the scan itself**

- `duplicate-helper` counts any name defined in three or more non-test files, so sibling modules that share an API name (`open`, `stop`, `build`) inflate the total. Treat it as an upper bound.
- List-walk and counting-loop checks match code patterns (a self-recursive definition with `Nil`/`::`, or `+ 1` against a bound). They do not understand when a function is the scheme layer itself (prelude primitives are marked as such where they appeared).
- Dead-code sampling looked only at qos `programs/mods` + `std/` and terra-ii `src/`. A name used from another repo would show up as unreferenced here.
- Compiler type errors from the audit harness were discarded as unreliable (`fpr --stdcheck` still passes those std modules). Only SafetyError results from a root check of fprisc `std/` are reported, and only 53 of 86 std modules returned results in that pass.

- The Haskell compiler and its tests were not styled. Main moved from the scanned commit `95cffe19` to `c30420b5` after the scan (vector-kernel emission); findings were not re-counted against the later tip.
- Prelude list helpers that implement the blessed schemes are listed at low severity and flagged as the scheme layer itself.

---

Effort key used in the tables: **S** = minutes to an hour, **M** = a focused session, **L** = a multi-PR change. Severity is scaled by file role (library and app code higher; tests, benches and examples lower).
