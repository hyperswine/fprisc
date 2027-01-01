# Debug information and remote debugging: intent

Intent for FP-RISC, 30 December 2026. Nothing here is built. It records what
we want, what exists today, the order to build it in and the questions that
need an answer first.

## What we want

1. **`fpr build` can emit DWARF.** A debugger should be able to stop on an
   FP-RISC source line, step by line, show a backtrace through FP-RISC frames
   and, later, print FP-RISC values by name.
2. **Debug a board from somewhere else.** A program running on an ESP32
   RISC-V board (the C3 and P4 bare-metal BSPs today), either a plain FP-RISC
   image or QOS with FP-RISC apps on it, should be debuggable from the
   development Mac while the board sits on another desk, plugged into another
   machine or reachable only over the network.

The first is the foundation. The second is why it is worth doing: on a board
there is no `print` loop fast enough to find a fault in an interrupt handler,
a radio driver or a kernel path, and those are the parts being written now.

## What exists today

Checked on `main` at 5aecbfbf, arm64 macOS build of a two-function program.

- **No DWARF.** The linked binary's `.debug_info` is empty. The generated
  assembly has no `.file`, `.loc` or `.cfi_*` directives.
- **Function symbols are there.** Every FP-RISC function is a global symbol
  (`double` is `fpr_fn_double`), so breakpoints by function and symbolised
  addresses already work.
- **Positions stop at typed Core.** `Core.Typed.Syntax.Expr` carries
  `exprOffset :: Maybe SourceOffset` and an `Origin`. The instruction IR
  (`Codegen/IR.hs`) has no source field, so the position is lost at lowering.
- **Board C is built without `-g`.** `machine/builtin/esp32p4/baremetal/build.sol`
  compiles with `-Os -ffreestanding` and no debug flag.
- **The chips can do it.** The ESP32-P4 and C3 have the RISC-V debug module
  and a built-in USB Serial/JTAG adapter. On the Waveshare ESP32-P4-WIFI6 the
  USB-C socket is a USB-serial chip only; the debug USB pins (GPIO24, GPIO25)
  are on the 40-pin header. The count of hardware triggers on the P4 is
  recalled as three and is not confirmed from the datasheet.

Not checked: the RV32 and x86-64 outputs (same generator family, not built for
this page), and whether any path already keeps an address-to-function map
beyond the symbol table.

## Part 1: DWARF from the compiler

Each step is useful alone and is gated by its own check.

### Step 1. Line tables

Carry a source position on each IR instruction, from `exprOffset` through
lowering, selection and the peephole passes, and print `.file` and `.loc`
before the instructions it covers. The assembler builds `.debug_line`.

- Gives: breakpoints on a line, stepping by line, `file:line` in backtraces
  and in a panic's symbolised address.
- Generated code (`Origin = Generated`, constructor stubs, fused kernels,
  specialisations) gets the position of the expression it was made for, or
  line 0 where there is none.
- Inlined and specialised code keeps the callee's position. Describing the
  inline stack itself waits for step 3.

### Step 2. Unwind information

Emit `.cfi_startproc`, `.cfi_def_cfa_offset`, `.cfi_offset` and
`.cfi_endproc` from the frame layout the generator already computes.

- Gives: backtraces that cross FP-RISC frames, on all three targets.
- Needs a decision on segmented actor stacks: a backtrace should stop cleanly
  at the bottom of a segment or continue into the previous one, never walk
  into garbage.

### Step 3. Functions, variables and types

Emit `.debug_info`: a compile unit per module, a subprogram per function with
its source name, then parameters and locals with location lists from the
register allocator, then types.

- FP-RISC values are tagged words and heap objects. A plain DWARF base type
  shows the raw word; showing `Some 3` or a list needs either DWARF
  expressions per constructor or a pretty-printer on the debugger side.
- Location lists are only as good as the allocator's knowledge. At `-O1`
  some values will read as optimised out. `fpr-dev` (`-O0`) should be the
  build where every local is visible.

### Rules that hold for every step

- **Off by default at first**, behind `fpr build -g` (name to be decided),
  until the compile-time and size costs are measured.
- **No change to generated instructions.** A `-g` build and a plain build of
  the same source must have identical `.text`. This is the main test.
- **Nothing extra on the board.** Debug sections stay in the ELF on the host
  and are never written to flash.
- **Runtime C gets `-g` in the same builds**, so C and FP-RISC frames read
  alike in one backtrace.

## Part 2: remote debugging on ESP32 RISC-V boards

### The shape

```text
development Mac                     debug host (by the board)        board
---------------                     -------------------------        -----
gdb + the ELF with DWARF  --TCP-->  OpenOCD (GDB remote server)  --USB JTAG-->  ESP32-C3 / P4
```

- The board is plugged into a machine near it, for example the Mac mini. That
  machine runs OpenOCD, which speaks the GDB remote protocol on a TCP port.
- GDB runs on the development Mac with the ELF and its DWARF, and connects
  over the private network. The board needs no debug code of its own.
- The debug port is never opened to the public internet and is bound to the
  private interface only.

A second transport, for a board with no host beside it:

- **An on-board GDB stub** in the runtime, serving the same protocol over
  UART first and, once the bare-metal Wi-Fi driver exists, over TCP through
  the C6. It can only debug what the stub survives: it cannot halt the other
  core cleanly or debug the code it runs on. It is the later, optional piece.

### What QOS adds

A debugger pointed at a bare image sees one program. Under QOS it must also
make sense of:

- **Apps loaded at run time.** A `.qa` app has its own ELF. The debugger
  needs each loaded app's name and load address so it can add that app's
  symbols. QOS should publish this as a small table at a known symbol.
- **Actors and harts.** GDB sees hardware threads, one per core. Listing
  actors, and switching the view to a parked actor's saved frame, needs a
  debugger-side script or OpenOCD RTOS-style support that reads the
  scheduler's tables.
- **Runtime registers.** Fuel lives in `s11` and other registers are
  reserved; the debugger should label them.
- **Faults.** A trap in the kernel or an app should leave the saved trap
  frame where the debugger can unwind from it, so "where did it fault" is
  one command.

### Order

1. Step 1 of Part 1 for RV32, and `-g` on the BSP's C. Then JTAG debugging on
   the desk: OpenOCD and GDB on the same machine as the board.
2. Move OpenOCD to the debug host and connect from the development Mac.
   Record the commands in the BSP README.
3. Step 2 of Part 1, so backtraces work through FP-RISC frames on the board.
4. QOS: the loaded-app table, then the actor listing.
5. The on-board stub, only if a board without a debug host turns out to be a
   real case.

## Open questions

1. **Position-free module hashes.** Since 0.24 a module's hash ignores source
   positions, so moving a function does not rebuild its dependants. Line
   tables depend on positions. Either `-g` builds key the cache on positions
   too, or line data lives in a side file rebuilt on its own. Which?
2. **Debugger-side scripts.** GDB's pretty-printers and thread helpers are
   written in Python, and the tree allows only Sol. Options: DWARF
   expressions only (no scripts), scripts kept outside the tree, or a Sol
   front end that drives GDB through its machine interface.
3. **Which debugger is the target.** GDB with Espressif's OpenOCD for boards;
   LLDB is what macOS ships for native programs. Supporting both costs little
   for line tables and more for value printing.
4. **Tools on the machines.** Espressif's OpenOCD build and a RISC-V GDB are
   new downloads on the development Mac and the debug host. ESP-IDF was
   removed on 20 December and is not coming back for this.
5. **Stack segments and unwinding** (see step 2).
6. **Sol.** Whether the Sol VM gets source-level stepping is a separate
   question and out of scope here.
7. **Default.** After measurement, should line tables be on by default in
   `fpr-dev` builds?

## How we will know it works

- `.text` of a `-g` build equals `.text` of a plain build, for the benchmark
  set, on a64, x64, rv64 and rv32.
- A conformance-style check runs a debugger in batch mode on a small program:
  break on a named line, step three lines, print the backtrace, compare with
  an expected transcript.
- Compile time and ELF size with and without `-g` are recorded for hello,
  std-live and the QOS System image.
- On the P4 board: a breakpoint on a source line of a bare-metal sample is
  hit from GDB on the development Mac through the debug host, and a
  backtrace from inside an interrupt handler names FP-RISC frames by file and
  line.

## Out of scope

- Instruction trace and time-travel debugging.
- Debugging Xtensa ESP32 parts.
- Source-level debugging of Sol scripts.
- A debugger user interface of our own; the editor's existing debug adapter
  support for GDB is the front end.
