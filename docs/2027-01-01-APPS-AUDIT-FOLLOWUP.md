# Application audit follow-up, 1 January 2027

Companion to the [overhead audit](2026-12-30-APPS-OVERHEAD-AUDIT.md) and [feature usage audit](2026-12-31-APPS-OVERUSED-FEATURES.md). These are local working-tree results on Apple Silicon, macOS ARM64. The December numbers were collected on Linux x86-64. Compare rows within this run only.

## Results

| Workload | Before | After | Interpretation |
|---|---:|---:|---|
| Verify 100 video objects | 162.77 ms | 24.08 ms | 6.76× faster for the full command |
| HDL simulator regression | 826.78 ms | 573.31 ms | 30.7% less elapsed time |
| Ten signed catalogue reads | 239.78 ms | 0.310 ms | Warm cache hits on a small local fixture |
| RLC full CLI | 234.42 ms | 235.43 ms | No measurable gain within run-to-run variation |
| RLC isolated tidy, 9 tracks | 1.757 ms | 1.798 ms | Small tree overhead |
| FPGALoRa isolated tidy, 565 tracks | 136.11 ms | 89.97 ms | Single sample per version, identical 1,599 points in track order |
| QRepo clean status | 6.10 ms | 6.18 ms | Pinned versus development compiler, essentially unchanged |

GNU `gsha256sum` took 7.74 ms for the same 100 files and verified their filenames. It omits the video store's traversal and checks. Fresh-store Inventory took 5.61 ms. The Elfqar Sol suite took 86.85 ms including startup. These controls were measured on this host only.

An isolated loopback HTTP check exercised the server with an empty catalogue. GET returned 200, a matching validator returned 304 and HEAD returned 200. A missing thumbnail returned 404. A malformed log then caused catalogue, thumbnail and full-image requests to return 500, even with a previously matching validator. Restoring the unchanged snapshot restored 304. The signed fixture separately checked visibility changes and removal.

## Compatibility

FP-RISC development sources started at `3464f79e` (0.25.0-dev). The app revisions below identify the checked-out bases. Local edits were included. Builds used the entry files directly with FPR_HOME pointing to the matching tree. Release and firmware pins remain in place. No release, deployment or hardware change was made.

| Checkout | Change and evidence |
|---|---|
| PCB planner `c0d1c9c` | Key-first projections call comparators directly across the Ord.by argument swap. The complete CLI built with bounded compiler settings. All 38 tidy checks passed, including inclusive edge contact, stable result order and relocation beyond a previous parent boundary. |
| Elfqar `f6e79da` | Same comparator migration. `fpr sol tests/test.sol` passed. |
| Video platform `8f96166` | Diagnostics use public string padding. Built the server and exercised batch verification. |
| Logbook `12e632e` | Built the service with explicit handling for legacy cleanup write and compaction failures. No live user data migrated. |
| QRepo `462af91` | Scoped the POSIX lock around a callback with a linear root token, avoiding conflicting linear declaration syntax. Explicit field comparators retain start, end and side order. Built with 0.24.0 and development main. The development binary passed all seven text sync scenarios. |
| Grapher `6964297` | Record syntax, typed mailboxes, fixed-width conversion and owned vector calls. CLI built and passed 25 runtime checks. GUI callers migrated but GUI builds and interaction were outside the CLI check. |
| Printer `c40adde` | Updated linear declarations and selected the profile required by Live. Linked the host with the project's TLS and crypto sources. No printer commands sent. |
| HDL `0025ebe` | Passed 43 core checks, 13 clock-domain checks, duplicate and missing-input regressions, four reference traces and the 512-register readback. |
| Image platform `f488f63` | Built the server. All 38 signed-log checks passed including warm-cache errors, a listing policy change at equal record count, and a tombstone. |
| Inventory `2164e4a` | Built and tested fresh-store member creation as a control. |

## Changes and invariants

- **Hosted SHA-256.** The POSIX runtime and Sol share the existing C compression routine in `runtime/sha256.h`. The digest API passes immutable chaining words in network byte order. Portable FP-RISC still handles the remainder, length and final padding. The Builtin `std/sha` path remains independent. `fpr stdcheck std/digest.fpr` passed with opaque costs for operations outside its checkable fragment. No new WCET bound or on-board result is claimed. `fpr sol tests/sol-checks/digest.sol` matched the binary reference fixtures on one and four harts. The standalone `tests/hosted_sha256.fpr` also checked a different split across 64 KiB.
- **HDL.** Validated runs precompute register slot indices per node and reuse scratch storage, clearing only width markers in place. Current-cycle inputs are rebuilt to preserve first-binding and missing-input behavior. The state list remains public. A register snapshot vector is still built per cycle. The one-step API still accepts arbitrary state order.
- **Catalogue.** One actor owns a verified snapshot per server root and operator list. Reads still check both files. Changed bytes trigger verification and JSON regeneration. The ETag hashes the public JSON. HTTP handlers receive errors on failure. The gallery can retain its prior display. Signing and write paths still perform independent checks.
- **PCB planner.** An ordered bounding-volume tree provides stable track IDs and logarithmic updates. It prunes disjoint subtrees for tracks, fixed copper, parts, lands and keepouts. Each replacement updates ancestor bounds before testing the next edit. Overlapping boxes can still produce linear queries.

## Rerun method

Use `fpr build ENTRY -o OUTPUT` with the matching compiler and prelude. Commands below use the resulting executables. Times include process startup except the in-process catalogue and tidy measurements. Five-run medians discard one warm-up, alternating the before and after order for paired executable runs. The larger board is a single observation per version under changing machine load. Cache comparisons always replay first, then use the warm actor.

- Video used `verify --root=DIR` with 100 distinct 65,536-byte binary objects under their SHA-256 paths. Both versions reported zero damaged objects. The baseline includes the same diagnostics correction.
- HDL used `tests/sim_regression.fpr` with the same accelerated digest on each side. Both printed identical trace and readback results for 621,950 trace characters.
- Image measurements use `tests/log.fpr --bench-cache` to compare ten direct catalogue replays with ten warm actor calls on the same signed fixture. This excludes image transfer, network latency and cold verification.
- PCB full runs use `src/main.fpr rlc DIR`. The original unrestricted compiler run reached about 16 GB and was stopped. Both CLI builds used `FPR_NO_INLINE=1 FPR_NO_SPEC=1 GHCRTS="-M6200m -A8m"`. Both generated 19 byte-identical files. Existing DFM and assembly warnings remain. No external KiCad run or manufacturing approval is implied.
- The separate `tests/tidy_bench.fpr` driver runs the pipeline with automatic tidy off, then passes the routed traces to `Tidy.tracks` with empty extra keepouts, stubs and vias. It times this isolated pass through point counting, then prints all geometry. These are workload comparisons, not fabrication outputs. An optional ECP5DSP trial was stopped due to memory pressure.
- QRepo used `--root DIR status` after committing 100 files. Inventory used a fresh directory per invocation. The QRepo comparison changes compilers. Neither control establishes a performance gain from the changes.
