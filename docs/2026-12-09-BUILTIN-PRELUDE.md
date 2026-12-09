# The Builtin prelude

9 December 2026. Kind: implemented. Follows the [std layer gate](2026-12-09-STD-LAYER-GATE.md) of the same day. That audit found the Builtin layer unusable from the profile it is named after: `profile builtin` loaded no prelude, so 22 of the 34 Core and Builtin modules failed to type-check under it. The names they missed were prelude names: `not`, `strIndexOf`, `strIndexFrom`, `parseInt`, `parMapList` and the `W*` wire constructors.

## The prelude in two files

| File | Lines | Loaded for | What it holds |
|---|---:|---|---|
| [`core/builtin.fpr`](../core/builtin.fpr) | 548 | every profile | pure definitions over the primitives every image has: integers, strings, lists, results, the signatures and structures over them, `not`, `strIndexOf`, `parseInt`, the wire types |
| [`core/prelude.fpr`](../core/prelude.fpr) | 600 | every profile but builtin, after `builtin.fpr` | actors, logs, interrupts, the module tables, the vector and map types: what needs the runtime of a hosted image |

The prelude was one 1,117-line file. Nothing in `builtin.fpr` needs an operating system, actors, the module registry (`runtime/mod.c`) or the vector runtime (`runtime/vec.c`), so a `profile builtin.` program on bare metal has all of it.

- **Load order.** The compiler parses the parts in order and merges them; a later part's definition of a name replaces an earlier one (`Normalize.mergePreludeParts`).
- **One name is defined twice.** `parMapList` (behind `std/list`'s `parMap` and `parMapReduce`) maps sequentially in `builtin.fpr`, as the core spec asks of Builtin, and hands chunks to other harts in `prelude.fpr`. The check below holds that set to exactly `parMapList`.
- **`--prelude=`.** A `--prelude=` file named `prelude.fpr` brings the `builtin.fpr` beside it first (`Home.preludeParts`), so `--prelude=…/core/prelude.fpr` still names the whole Base prelude. A file of any other name is whole, and so is a `prelude.fpr` with no `builtin.fpr` beside it (a toolchain from before the split).

## A Builtin image keeps only the prelude it reaches

A Builtin build emits imported modules whole (it does not prune units), and FP-RISC emits one `.text` section, so the linker cannot drop unused definitions. An unpruned prelude made a minimal Builtin program about 48 KB of code. The compiler now emits only the prelude definitions that the program and its imported units reach, following references until nothing new is reached.

| `tests/profiles/builtin_decl.fpr` on bare metal | Code (`.text`) |
|---|---:|
| no prelude (`--prelude=`) | 1,612 bytes |
| the Builtin prelude, pruned | 2,348 bytes |
| the Builtin prelude, unpruned (measured before pruning) | about 48 KB |

Raw builds (`--raw`, and a heap budget) needed the same treatment. There the root owns the whole program, so it used to carry every prelude definition. The raw layout check then refused `Wire`: `typeEmbeds` reads `List (String, Wire)` inside `List Wire` as an unbounded raw layout. That broke the `bare-metal`, `arc-removal` and `heap-evidence` checks. A raw root now owns only the prelude definitions it reaches, and `Wire` is not among them unless the program uses it.

## Seven modules moved up to Base

Importing every Core and Builtin module into one bare-metal image showed which ones the Builtin runtime cannot link. They move to Base in [`std/layers.tsv`](../std/layers.tsv), each with a note saying it was Builtin until 9 December:

- `binary`, `encoding`, `fixedmap`, `keyedlist`, `map` and `vector` need the vector runtime (`runtime/vec.c`), which a Builtin image does not link;
- `cli` reads command-line arguments and uses `Sys.stderr` and `Sys.exit`, which are hosted.

With the new modules of the same day (`std/sha` at Builtin, `std/termapp` at ExtBase; see the gate page), the table holds 3 Core, 25 Builtin, 35 Base and 14 ExtBase modules.

## A program may not redefine a prelude name

That was already the rule for every other profile; Builtin programs now have a prelude too. A definition with a different type is a type error. One with the same type was a link failure with no name in it; the message now names the symbol and where it comes from:

```text
native link: symbol has more than one emitting artifact: not (the program and the prelude); a program may not redefine a prelude or imported definition
```

The 31 `profile builtin` sources in the tree still type-check, and none of them defines a Builtin prelude name.

## The check

[`tests/sol-checks/builtin-prelude.sol`](../tests/sol-checks/builtin-prelude.sol) (push tier) keeps the table and the profile from drifting apart:

- every Core and Builtin module in `std/layers.tsv` type-checks when a `profile builtin` program imports it on the bare-metal system (28 of 28);
- `builtin.fpr` and `prelude.fpr` define no name twice except `parMapList`;
- one image that imports every Core and Builtin module except the board ones (`gpio`, `tangnano20k/*`), 24 in all, links and boots under QEMU. It prints prelude values and `std/sha`'s SHA-256 and SHA-1 of `abc`, and the check compares them. Outside CI it skips this part, with a message, when `riscv64-unknown-elf-gcc` or `qemu-system-riscv64` is missing. In CI a missing tool fails it.

## Where it is

- [`core/builtin.fpr`](../core/builtin.fpr), [`core/prelude.fpr`](../core/prelude.fpr).
- [`compiler/Home.hs`](../compiler/Home.hs) `preludeParts` and [`compiler/Frontend/Normalize.hs`](../compiler/Frontend/Normalize.hs) `mergePreludeParts`: the parts and how they merge. [`compiler/Compile.hs`](../compiler/Compile.hs): which prelude a profile loads.
- [`compiler/Compiler/Compile/Emit.hs`](../compiler/Compiler/Compile/Emit.hs): pruning, for the Builtin prelude unit and for a raw root.
- [`compiler/Compiler/Native/Linked.hs`](../compiler/Compiler/Native/Linked.hs): the duplicate-symbol message.
