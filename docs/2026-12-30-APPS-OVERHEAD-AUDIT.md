# FP-RISC apps: overhead and underuse, 30–31 December 2026

Original read-only audit of 16 app repos against fprisc main `d5f3b93` (0.25.0-dev) and the released fpr 0.24.0 (`138106ad`). The compiler measurements ran into the early hours of 31 Dec 2026 AEDT. Nothing was committed, pushed, or opened as a PR.

## Review scope

See the [implementation and matched reruns](2027-01-01-APPS-AUDIT-FOLLOWUP.md) for the working-tree changes, regression results and limits. The original counts and timings below refer to the December snapshots.

The tables preserve the original builds and timings. Follow-up recommendations account for newer app sources. Use explicit entry points for development compiler checks and keep release pins until compatible releases ship. Use public string padding for Clock.two and propagate KvLog.tryPut failures.

## Short answer

There are worthwhile savings, but most of the larger apps already use the main FP-RISC performance features: linear vectors in the PCB router and HDL simulator, parallel mapping in Terra II training, and single `strJoin` calls for most text output. The best returns are:

1. Migrate the apps to current fprisc, after a release that includes it. Several apps no longer compile on main, and main contains the newer optimisations.
2. Try the full optimisation pipeline for Terra II and New Story, which currently ship `checks-only` builds.
3. Reduce repeated work in the two media servers: the image platform re-verifies its signed catalogue on direct requests, and the video platform re-reads every video's metadata every five seconds.
4. Speed up SHA-256 in the standard library. The video platform's verification workload spends most of its instructions there.
5. Make the HDL simulator read node values more cheaply, and give the PCB tidy pass indexed storage.

**Correction to the checklist.** Since `1f0a11c8` (29 Dec), fprisc main reads the prelude's `List.map` and `List.fold` as `std/list`'s when fusing, provided the program includes `std/list` (`compiler/Core/Typed/ListFusion.hs:361-362`). Mixed pipelines therefore only cost extra on the pinned 0.24.0. Most files that write `List.map` bind `List` to `std/list` anyway (`List = use "std/list"`). hdl and terra-ii are the main exceptions. The prelude's `List.filter` is not in that list of twins.

## Compiler compatibility and pins

No app repo has an `fpr.lock`. The manifest apps mostly pin or require 0.24.0, which is still the latest release (23 Dec 2026). hdl, pos1 and qrepo require exactly `=0.24.0`. Main is 137 commits after 0.24.0 and includes prelude list fusion (`1f0a11c8`) and cheaper constant arithmetic, callback captures and product returns (`5aecbfbf`). hdl's separate firmware compiler pin, `d4ddee8f` (14 Dec, `hdl/fprisc.lock`), is older than 0.24.0.

Built or tested against main:

| App | Result on fprisc main | Result on 0.24.0 |
|---|---|---|
| pcb-planner | Fails. `Ord.by` now takes the comparator first (`std/order.fpr:35`); pcb calls it with the key function first, e.g. `src/tidy.fpr:260`, `src/router.fpr:1729`, `src/router.fpr:2118`. | Builds |
| fpr-video-platform | Fails. `Clock.two` at `src/diag.fpr:75` is now `Clock._two` (`std/clock.fpr:44`). | Builds (first attempt hit OOM; see below) |
| logbook | Fails. `KvLog.put` at `src/logbook.fpr:301` was removed from std on 25 Dec 2026; the compiler suggests `KvLog.tryPut`. | Builds |
| elfqar | Sol tests fail for the same `Ord.by` change; usages include `asm.fpr:82` and `asm.fpr:116`. | Sol tests pass |
| qrepo | Fails. `Locked 1 = Type (Locked String).` at `qr.fpr:1712` must now be written `Locked = Type 1 ...`. | Builds with `posix.c` |
| grapher, printer | Fail. Bare record declarations such as `grapher/cli/features.fpr:13` and `printer/src/printer-dashboard/gateway.fpr:25` must use `Record { ... }`. | Fail, same reason |
| fpr-image-platform | Compiler killed for out-of-memory use, twice. | Same, once |
| hdl (`tests/sim_regression.fpr`), inventory, pos1 | Build | Build |

The `Ord.by` and `Clock.two` changes come from `17a11512` (30 Dec, "breaking renames"), which left no aliases. `fpr build` on a project manifest also refused main because main is 0.25.0-dev and the manifest asks for 0.24.0; the builds above therefore named the entry file directly.

**Compiler out-of-memory.** The box has 7951 MB of RAM and no swap. dmesg recorded the kernel killing `fpr`:

- 00:04:45 AEDT, first pcb-planner build with 0.24.0: anon-rss 4,518,528 kB. A retry succeeded.
- 00:10:50 AEDT, first fpr-video-platform build with 0.24.0: anon-rss 4,282,880 kB. A retry succeeded.
- 00:17:04 and 00:18:51 AEDT, two fpr-image-platform builds with main: anon-rss 4,663,168 kB and 4,454,912 kB.
- 00:20:50 AEDT, fpr-image-platform build with 0.24.0: anon-rss 4,173,056 kB.

The recorded build of fpr-video-platform on **main** stopped earlier, at 00:08:25, with the `Clock.two` type error. I did not retry any of these builds after resuming.

## Ranked findings

| # | App | File:line | Issue | Type | Evidence | Suggested fix | Effort |
|---|---|---|---|---|---|---|---|
| 1 | several | `pcb-planner/src/tidy.fpr:260`; `fpr-video-platform/src/diag.fpr:75`; `logbook/src/logbook.fpr:301`; `qrepo/qr.fpr:1712` | Apps are pinned to 0.24.0 and miss later compiler optimisations; several break on main. | Underuse | Measured: HDL simulator test ran about 5.5% less time on main with identical output. Compatibility confirmed by building. | Change `Ord.by` argument order, replace removed names, and move to the next release. Main is pre-release, so this can wait for one. | Low–medium |
| 2 | terra-ii, newstorygame | `terra-ii/qos.toml:14-15`; `newstorygame/qos.toml:15-16` | Both ship `optimize = "checks-only"`, which turns off SPEC, INLINE, REUSE, VEC_PEEK, VEC_FUSE and RECEIVE_TURNS. New Story's stated reason is only that other games ship this way. | Underuse | Reading; historical fprisc `docs/perf/2026-11-18-APPS.md`: The 1,000-match Terra II logic benchmark on 18 Nov used 4.050 G instructions and about 4 GB with checks-only, versus 3.338 G and 47 MiB with the full pipeline. These memory figures cover the logic workload alone. Compiler memory and the full game need separate measurements. | Try a full build of New Story on a larger machine first, then the whole Terra II game. Keep checks-only for Terra II's largest build if compiler memory is still too high. | Low to try |
| 3 | fpr-image-platform | `src/http_handlers.fpr:312`; `src/http_handlers.fpr:152`; `src/log.fpr:564-567` | Every direct image or thumbnail request, and every `/catalogue.json` request, reloads the whole signed log and replays and verifies it. Even an ETag 304 happens after that work. The Live gallery already caches a verified catalogue (`src/app.fpr:394-402`). | Overhead | Reading | Cache only verified snapshots keyed by root, operators, log bytes and listing policy. Direct requests must still fail closed on read or verification failure and respect removals. Derive catalogue ETags from visible content, since policy changes need not change record count. | Medium |
| 4 | fpr-video-platform (std shared by image platform) | `src/store.fpr:153`; fprisc `std/digest.fpr:40` | Object verification re-hashes every object in pure FP-RISC. | Overhead | Measured: 100 objects of 64 KiB took 286 ms and 4,018,809,442 Ir; `sha256sum` on the same files took 10 ms and 189,047,514 Ir. The four largest profile entries, in `rounds`, `extend` and `word`, account for 70.7% of instructions. | Accelerate hosted SHA-256 with a portable fallback. File reads are effectful and cannot be a pure Vector.parMap callback. Benchmark bounded I/O workers separately. | Medium |
| 5 | hdl | `src/sim.fpr:52-70`; `src/sim.fpr:204-210`; `src/sim.fpr:42-50` | Each node read separately checks bounds and reads width and value, returning tuples and a Result. Each cycle also rebuilds name maps and allocates, zeroes and frees the value vector. | Overhead and underuse | Measured: `readVal` is the largest single entry in the 0.24.0 profile (2,486,144,093 Ir, 12.02%); the helper `inRange` is another 4.14%. The per-cycle rebuilding is from reading. | Compile name slots once, preserve first binding and missing-value errors, invalidate node slots each cycle. Map construction was not measured separately. | Medium |
| 6 | fpr-video-platform | `src/app.fpr:146`, `499`, `774`; `src/catalogue.fpr:125-137`; `src/catalogue.fpr:97` | Every 5 seconds the app lists all videos and re-reads and parses each pointer, manifest and caption file, sending the raw text as a message. | Overhead | Reading | Cache each video's metadata by pointer content, or rescan only after uploads and edits plus a less frequent fallback. Manifests and captions are content-addressed and immutable. | Medium |
| 7 | pcb-planner | `src/tidy.fpr:509-523`, `538-545`, `557-558` | For every track, and again after each change, the tidy pass indexes the whole track list and scans all tracks, parts and keepouts. `L.get` and `L.setAt` walk the list. | Overhead | Reading; the measured small RLC board finished in 515 ms, so this matters for larger boards. | Index tracks and spatially filter obstacles, preserving traversal order after edits. Profile tidy separately on a large board. RLC identifies router heap costs, not the cost of tidy. | Medium |
| 8 | fpr-image-platform | `src/app.fpr:395`; `src/ocr.fpr:85-96` | Every navigation or reload re-reads and re-parses the entire OCR index, even when the catalogue is unchanged. | Overhead | Reading | Keep the raw index text in the model and rebuild the map only when it changes, as is already done for the catalogue. | Low |
| 9 | hdl | `src/ir.fpr:162`, `175`; `boards/tangnano20k/spectre-mpu/gpu/stream.fpr:57-60` | Accumulating with `acc + [x]` copies the accumulated list. `distinctText` also searches the whole accumulator for each item. | Overhead | Reading | Cons onto the front and reverse once, or use `L.concat`; deduplicate larger collections with a map. | Low |
| 10 | pcb-planner, terra-ii | `pcb-planner/src/router.fpr:262`; `terra-ii/src/logistics.fpr:18-20`; `terra-ii/src/hive.fpr:31` | Power-of-two division and remainder in shared game and routing code. pcb's router decodes search keys this way. | Overhead | Reading; fprisc's 29 Dec measurements found remainder much more expensive than a mask before the 30 Dec compiler change. | Rebuild with current main, which optimises visible literal moduli, or write masks with `band` where values are known non-negative. | Low |
| 11 | terra-ii | `project.sol:70` | The native game is built with `--harts 1`. Training already uses parallel mapping (`training/trainer.fpr:32`), and AI hints run as a separate game job (`src/game.fpr:84`). | Underuse | Reading | Superseded since the audited revision. Native project.sol now uses two harts for Level 3 chooseShared in src/turnplans.fpr. Measure AI latency and frame times before adding lanes. | Medium |
| 12 | pcb-planner | `src/main.fpr:190`; `src/tidy.fpr:564-566`; `src/router.fpr:1501` | Placement, routing and tidying are single-threaded. Routing order affects the result, so connections are not fully independent. | Underuse | Reading | Use bounded jobs for independent boards, with deterministic selection. Both list and vector parMap use one lane below 256 items (runtime/actors_api.inc, par_claim). | Medium–high |
| 13 | printer | `src/printer-dashboard/cameraservice.fpr:207`; `src/printer-dashboard/gateway.fpr:208-209` | Idle listener loops wake every 1–2 ms. `qrepo/qr.fpr:944` documents the blocking poller approach used there. | Overhead | Reading | Use the blocking poller from `std/poller`, as qrepo does. | Medium |
| 14 | hdl, terra-ii | `hdl/src/interface.fpr:32`; `hdl/src/optimise.fpr:74`; `terra-ii/src/terminal.fpr:46` | Mixed prelude and `std/list` pipelines. | Overhead | Reading; only costs on 0.24.0, see correction above. | Use one `std/list` alias, or upgrade the compiler. Low priority. | Low |
| 15 | terra-ii | `native/mods/scene2d.fpr:554`, `562-565`, `718`; `native/mods/coreutil.fpr:128`, `157` | Per-frame dynamic text looks up each slot by walking a list. Save decoding builds lines one character at a time. These are copies of QOS modules. | Overhead | Reading | Fix upstream in qos: use a vector for values and `String.sub`/`S.split` for lines, then sync. Low impact for short lists. | Low |
| 16 | fpr-video-platform | `src/app.fpr:697`; `src/catalogue.fpr:148` | Each search result does a linear scan of all videos. Other search code also scans every video (`src/search.fpr:3-4`, documented as intentional). | Overhead | Reading | Keep an ID-to-video map alongside the catalogue. | Low |
| 17 | pos1 | `src/pos1.fpr:468`, `503` | Pairing each live product with its cart quantity scans the cart linearly. | Overhead | Reading | Leave it unless carts grow; otherwise build a map once. | Low |
| 18 | hdl, pcb-planner, terra-ii and other Sol scripts | `hdl/tools/build.sol:18`; `terra-ii/project.sol:70` | Most app Sol scripts call processes directly. Only qrepo's tests use effects and handlers. | Underuse | Reading | Use `sol/lib/ops.sol` handlers for dry runs and tests. This doesn't improve runtime performance. | Low |

Not recommended as changes: pcb-planner's persistent `Vector.get` calls (`src/occ.fpr:186`, `215`, `347`) read frozen, shared occupancy snapshots, so keeping them immutable is reasonable. HDL already uses linear vectors and many apps already annotate measures, so I found no strong case for adding bounds preconditions across the board. Host interfaces and unbounded receive loops can require `unsafe`. The follow-up found finite scans such as printer’s `slugGo` that could instead declare a decreasing measure.

## Per-app verdicts at the audited revisions

- **terra-ii** (`1f10627`): The biggest build-setting opportunity: shipped with checks-only in QOS and used one native hart at this revision. Native now uses two for Level 3 search. Training already parallelises; few other source-level hot spots stood out.
- **pcb-planner** (`74c101c`): Router is already tuned around linear vectors and heaps; the new tidy pass is the main remaining quadratic candidate. Doesn't build on main until `Ord.by` calls are swapped.
- **hdl** (`4126178`): Simulator already uses linear vectors, but reading node values and rebuilding state every cycle are still costs; some append-in-loop helpers remain.
- **fpr-video-platform** (`57cd266`): Mostly reasonable; video encoding is already delegated to ffmpeg. Hash verification and the five-second full catalogue rescan are the main costs.
- **fpr-image-platform** (`f24f09d`): Gallery caching is good, but direct object and catalogue requests bypass it. Couldn't build on this box because the compiler ran out of memory.
- **printer** (`ceefc46`): Mostly intentional polling; camera and gateway listeners poll very frequently. Doesn't build on either compiler because of old record syntax.
- **newstorygame** (`eaf2948`): Small and mostly clean; ships `checks-only` without a memory reason, so it's the easiest candidate for enabling full optimisation.
- **grapher** (`baaf7e3`): Small and clean; the ASCII renderer already uses a linear occupancy grid (`lib/points.fpr:65-90`). Doesn't build with either compiler because of old record syntax.
- **qrepo** (`8d28107`): Clean and tuned; uses linear vectors for diffs and blocking polling. A process per remote request (`qr.fpr:1017`) isolates workers. Doesn't build on main because of old linear-type syntax.
- **qos-guishell** (`d9e719a`): Clean; already splits work across actors. Idle loops sleep 16–25 ms. Uses SDK 0.9.0, while dungeon, terra-ii and newstorygame use 0.9.8.
- **elfqar** (`6f574cd`): Small library, clean; builds text by collecting pieces and joining. Its tests fail on main because of `Ord.by`.
- **dungeon** (`f4803ff`): Turn-based and small; already folds game state. Minor recursive list appends only.
- **pos1** (`cee62db`): Clean; already uses `std/list`. Only a small cart lookup is nested.
- **inventory** (`a4c1516`): Clean; parses each journal line once. Member updates scan a linear list, which is fine for small lists.
- **logbook** (`1c00973`): Tiny and clean; newest entries are added by cons and storage writes changed records only. Doesn't build on main because of `KvLog.put`.
- **mcmod** (`1672d73`): Tiny prototype under `docs/`; only small recursive loops. Nothing worth changing.

## Measurements

Compiler paths: `/tmp/fprapps/fprisc-main/fpr` (main) and `/workspace/release/fprisc-perfreg/v024/fpr` (0.24.0), each run with `FPR_HOME` set to its own directory. Linux x86-64, 4 CPUs. Existing binaries are in `/tmp/fprapps/work/bin` and `/tmp/fprapps/work/pcb`.

| Workload | Command | 0.24.0 | main |
|---|---|---|---|
| hdl simulator regression | `cd /tmp/fprapps/work && ./bin/hdl-sim-{pin,main}` | 1966, 1999, 1897 ms; **20,689,770,316 Ir** | 1797, 1870, 1857 ms |
| pcb-planner, full RLC board | `cd /tmp/fprapps/pcb-planner && /tmp/fprapps/work/pcb/pcb-024 rlc /tmp/fprapps/work/pcb/out` | 515 ms; **3,999,375,812 Ir** | Not built |
| inventory, add a member to an empty store | `/tmp/fprapps/work/bin/inventory-{pin,main} --store=<fresh dir>/inventory.log --member=audit --password=audit-password` | 8, 5, 5 ms; **29,773,550 Ir** | 12, 5, 6 ms; **28,927,340 Ir** |
| fpr-video-platform, verify 100 × 64 KiB objects | `/tmp/fprapps/work/bin/fpr-video-platform-pin verify --root=/tmp/fprapps/work/video-data` | 296, 286, 285 ms; **4,018,809,442 Ir** | Not built |
| Reference hash of the same files | `cd /tmp/fprapps/work && sha256sum video-src/*` | 12, 10, 9 ms; **189,047,514 Ir** | — |
| qrepo, status of a clean 100-file workspace | `/tmp/fprapps/work/bin/qrepo-pin --root /tmp/fprapps/work/qr-root status` | 5, 5, 5 ms; **19,465,371 Ir** | Not built |
| elfqar Sol tests, one run each, includes Sol startup | `cd /tmp/fprapps/elfqar && $FPR_HOME/fpr sol tests/test.sol` | 1322 ms, all passed | 801 ms, failed on type errors |

Instruction counts came from `valgrind --tool=callgrind --callgrind-out-file=<file> <command>`. HDL output was identical between compilers. PCB's largest profile entries were heap maintenance (`$loop.in.siftDown`, 12.70%) and routing search functions. The video and system hash are a comparison of complete commands, not identical implementations, but both read and hash the same bytes.

Builds used `$FPR_HOME/fpr build <entry> -o <output>`. qrepo added `--system=posix --with posix.c --harts 2 --link -lcrypto`.

## Caveats

- The original audit predates implementation. See the follow-up for measurements of the changes.
- Callgrind was slow for the HDL test (about 20.7 billion instructions). The main-compiler Callgrind run was interrupted and not repeated. HDL's 5.5% wall-time reduction is three runs per compiler.
- terra-ii `tests/live_replay.fpr` was stopped after 100 seconds of compiling with 0.24.0, at a sampled 2761 MB. terra-ii, dungeon, newstorygame and qos-guishell target QOS Portable and weren't run as games.
- The server apps were measured only through batch commands. I didn't load-test Live pages or HTTP routes. pos1 and logbook were built but not run as servers.
- The first plain builds of grapher and printer failed on the removed record syntax, and the current printer manifest lists 0.24.0. qrepo's first link failure was because I omitted `posix.c`; the documented 0.24.0 build succeeded. `hdl/hdl.fpr` and `elfqar/elfqar.fpr` are libraries, so hdl was measured through its simulator test and elfqar through its Sol tests.
- mcmod wasn't built.
