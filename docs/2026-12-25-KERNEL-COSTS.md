# What small loops cost

25 December 2026. The cost half of stage A2 of the
[assurance proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md). The
[generated suite](2026-12-24-SEMANTIC-PROPERTIES.md) holds the answers.

[kernel-costs](../tests/sol-checks/kernel-costs.sol) counts what the 19 loops of
[kernel_costs.fpr](../tests/cases/kernel_costs.fpr) execute and allocate. It
times nothing. The RV64 and RV32 images run under QEMU's instruction clock,
so a number is the same in every run and on every machine with the same C
compiler. For ARM64 and x86-64 it counts the length of each loop's code. The
check takes about 15 seconds.

## What is held

1. **Saying it nicely is free.** `plain` adds up its numbers by hand. Eight
   loops do the same sum through another function, a pair, an `Option`, a
   closure, a record, a refined parameter, an effect handler or a constant
   worked out from others. Each may take one instruction a step more than
   `plain` and nothing from the heap. On a 32-bit word the pair and the
   record are still built, so only RV64 holds those two.
2. **Nothing gets dearer.** Each loop is held to its row in
   [kernel_costs.tsv](../tests/kernel_costs.tsv): 5% more executed
   instructions, four more in its code, or any more bytes fail.
3. **One more use adds no more code.** `Hm.insertWith` and a type's codec
   are written out again for each use. The table has what one more adds.

After a change that is meant to move a number, or that makes one smaller,
write the table again and commit it with the change:

```sh
FPR_KERNEL_RECORD=1 sol tests/sol-checks/kernel-costs.sol
```

The [assembly probes](ASM-PROBES.md) ask another question: whether two random
functions that mean the same become equally good code. Their findings are
advice. These are limits.

## What the first table shows

| Loop | RV64 instructions a step | Bytes a step | Why |
| --- | ---: | ---: | --- |
| `plain`, and the eight that say it nicely | 25 | 0 | |
| `matched`, a sum type made and taken apart | 31 | 0 | |
| `piped`, `L.range \|> List.map \|> L.sum` | 188 | 64 | `std/list`'s `range` does not fuse, so both lists are built |
| `word32` | 54 | 0 | hosted `I32` arithmetic is a call into the runtime |
| `word64` | 74 | 32 | the same, and each `I64` result is a cell |
| `indexed`, `Vector.get (i % 64) v` | 141 | 0 | the remainder and the checked read are calls |

The fixed widths are plain machine instructions in raw Builtin code; it is
the hosted profiles where `Int` is the cheaper number.

`folded` had one addition too many when this began: the constant folder ran
once, so in `n + (3 * 4 - 12)` it never saw the 0 that it had made itself. It
now runs until nothing changes.

A second `Hm.insertWith` with another function adds about 8,400 ARM64
instructions, and naming a codec a second time about 1,100. Naming the codec
once, in a constant, avoids the second. (Both were larger before the compiler
dropped [generated code that nobody calls](2026-12-25-UNUSED-GENERATED-CODE.md):
18,111 and 1,333.)
