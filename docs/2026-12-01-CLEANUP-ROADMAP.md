# Source Code Cleanup & Consolidation Roadmap

Tracked checklist for reducing monoliths, retiring stale artifacts, and tightening seams across `fprisc` and `qos`.

## 1. `fprisc` — Runtime Monoliths
- [x] Split `runtime/runtime.c` (6,879 lines) into focused `.inc` modules matching `runtime/bigint.inc`:
  - `runtime/runtime.c` (1,112 lines: allocator, slab, process slabs)
  - `runtime/xfer.inc` (1,177 lines: deep-copy transfer, packed/flat message slabs)
  - `runtime/regions.inc` (1,712 lines: `Sys.arena`, transfer slabs, compiler regions, `Sys.loopWith`, ARC, `fpr_rx_t`)
  - `runtime/prims.inc` (1,482 lines: strings, node ops, panic, apply, `sortListWith`, core prims, `render`, ctor names)
  - `runtime/logs.inc` (373 lines: `/logs` staged logging substrate)
  - `runtime/numeric.inc` (1,030 lines: `F64`, transcendentals, `pow`, boxed `I64`, static PAPs)
- [x] Split `runtime/actors.c` (5,598 lines) into focused `.inc` modules:
  - `runtime/actors.c` (1,239 lines: actor/slab/stack/channel blocks, counters, wake rings)
  - `runtime/actors_sched.inc` (1,138 lines: two-tier scheduler, device interrupts, CLINT timer, hart loop)
  - `runtime/actors_chan.inc` (839 lines: channels, off-hart I/O waits, `Sys.sleepUs`, boot hart entry)
  - `runtime/actors_api.inc` (1,456 lines: FPRISC-facing API, syscall mailbox, `receiveUntil`)
  - `runtime/actors_sys.inc` (932 lines: symbol table, introspection, memory actor, block caches, confined processes)

## 2. `fprisc` — Compiler & Sol VM Monoliths
- [x] Split `compiler/Infer.hs` (2,558 -> 1,047 lines) into `Infer.Builtins` (539), `Infer.Pretty` (219), `Infer.Unify` (395), and `Infer.Operators` (437), re-exported from `Infer`.
- [x] Split `compiler/Reuse.hs` (1,584 -> 155 lines) into `Reuse.Analysis` (407) and `Reuse.ListSpine` (1,069), keeping `Reuse`'s public API unchanged (`ReuseCheck` PASS).
- [x] Factor shared lowering/selection structure across `compiler/Codegen/Target/A64.hs` (2,249 -> 1,346) and `X64.hs` (2,213 -> 1,344) into `Codegen.Target.Select` (347), `Codegen.Target.A64.Render` (535), and `Codegen.Target.X64.Render` (526) (-364 net lines; `SelectedIR`, `AllocIR`, `RawInts`, `NativeStack`, `EncodingA64` PASS).
- [x] Split `sol-vm/Sol/VM.hs` (1,522 -> 606 lines) into `Sol.VM.Actors` (334) and `Sol.VM.Vector` (632), and `sol-vm/Sol/Main.hs` (1,485 -> 763 lines) into `Sol.Main.Statements` (243), `Sol.Main.Imports` (129), `Sol.Main.Tx` (193), and `Sol.Main.Repl` (264), re-exported from `Sol.VM` and `Sol.Main` (`SolReplIncremental`, `ProjectWorkflow`, `Diagnostics` PASS).

## 3. `fprisc` — Tree & Repo Hygiene
- [x] Remove stale root leftovers (`qos-store/`, `tree/`, `.fpr.tmp.h5cf7l`, `image.elf`) and prune unused `dist-*` build directories (`dist-opt-O1`, `dist-opt-O2`, `dist-prof`; ~1.25 GB reclaimed).
- [x] Remove local `machine/esp-idf/project/managed_components/` (25 MB; already gitignored, fetched by `idf.py` on demand).
- [x] Archive 320 older dated reports (`docs/2026-{08,09,10}-*`) into `docs/archive/`, leaving 231 Nov/Dec and undated docs at `docs/` top level.

## 4. `qos` — Cleanup & Consolidation
- [ ] Remove stale Python bytecode (`tools/**/__pycache__/*.pyc`, root `__pycache__/`) and old root artifacts (`image.elf`, `qosp.disk`, `NOTES.txt`).
- [ ] Consolidate `apps/` vs. `programs/` and retire superseded demos like `programs/terra2.fpr` (2,087 lines, now standalone `terra-ii`).
- [ ] Split `hal/unix/gfx.c` (1,877 lines) into `gfx_gl.c`, `gfx_overlay.c`, and `gfx_text.c`.
- [ ] Consolidate overlapping pin/lock files (`fpr.lock`, `fprisc.lock.json`, `fprisc.path`, `dependency.mk`) and trim historical `.fpr/store/` snapshots (169 tracked files).

## 5. Cross-Repo Seams (`fprisc` <-> `qos`)
- [ ] Reconcile `std/livereload.fpr` (present in both `fprisc/std/` and `qos/std/`).
- [ ] Keep `fprisc/machine/{unix,virt}` minimal (language host glue) vs. `qos/hal/{unix,virt}` (OS/graphics/block/net drivers).
