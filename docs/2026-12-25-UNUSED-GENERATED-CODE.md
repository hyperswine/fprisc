# Generated code that nobody calls

25 December 2026. The compiler writes code of its own beside a program's: a copy
of a function for one callback, a twin that answers in registers, the body of a
closure. When a later pass moves the calls to a better copy, the earlier one
stayed in the program. In 122 sample programs, 31% of the lines in functions
belonged to generated ones that nothing reached (`tests/std/clientstate.fpr`: 39%).
Now it is 3%: functions that the typed program still names, though the code made
from it does not.

They are dropped now (`unusedCodePrograms` in
[Core.Typed.Pipeline](../compiler/Core/Typed/Pipeline.hs)).

## The rule

- Every function that the source or a library defines stays, whether it is called
  or not. Only the compiler's private entries can go: they have no name that a
  program, another module or a debugger could ask for.
- An entry stays when a definition of any module in the linked program reaches it,
  directly or through other private entries, as a call, a jump or a closure.
- An entry that a region plan names stays, because the plan's helpers are made
  from it.

[Compiler.Compile.Link](../compiler/Compiler/Compile/Link.hs) applies it three
times: after callbacks have the copies they get, before the regions are placed,
and at the end, after the twins. The first keeps the passes below from working on
code that is not used.

## What it changes

122 sample programs for ARM64, with the same library before and after:

| | Before | After |
| --- | ---: | ---: |
| Lines of assembly | 1,980,747 | 1,534,602 |
| Seconds to compile them, one after another | 544 | 539 |
| `tests/std/hashmap.fpr`, lines | 180,122 | 84,632 |
| `tests/std/hashmap.fpr`, bytes of the finished program | 1,894,408 | 1,468,456 |
| `examples/notes.fpr`, bytes of the finished program | 5,047,768 | 4,743,832 |

No program became larger. Of the 3,040 functions that are left in them, 3,025 have
the same instructions as before. In the other 15 a generated name has another
number, or a helper that has one caller left is now written in place, which the
compiler does with every such helper.

What is still written out more often than it is needed: a codec at each place that
names it, and `Hm.insertWith` or `Hm.alter` for each function they are given. Those
copies are all used. [What small loops cost](2026-12-25-KERNEL-COSTS.md) has the
numbers.

## How it is held

`tests/TypedInline.hs` (suite `TypedProgram`) checks that a callback whose calls
were all inlined goes, that a closure used only by another module stays, that a
second run finds nothing more, that a name kept for a plan stays, and that the
program answers the same.
