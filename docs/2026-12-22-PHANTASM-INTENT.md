# Phantasm, typed RISC-V assembly: intent (22 December 2026)

Kind: intent. This records a design direction, not a language specification or an implementation. The spellings below are sketches. This change adds documentation only.

## Goal

Build Phantasm as a small, standalone Haskell tool for writing assembly with explicit types, memory accesses and calling conventions. It should work with no FP-RISC compiler, runtime or QOS checkout. A selected ABI profile can make it interoperate with FP-RISC; it must not guess that ABI just because the source sits in this repository.

Keep the useful properties of assembly. A reader should be able to see what gets loaded, which registers are live, where the stack changes, and which instructions run. Checks should reject or explain a mistake, not silently repair it. No hidden spilling, prologues, width changes, fences, or runtime checks.

Firmware startup and trap entry are good eventual uses. They are not the first milestone and are not a reason to couple Phantasm to a particular board. FP-RISC can still implement a handler body called from a small, explicit assembly boundary.

## Declarations, data and labels

Use the same `name : type` and `name = definition` forms for routines and stored data. A routine signature describes logical inputs and outputs; entry and exit bindings name the physical registers or incoming stack slots. In a checked ABI profile, validate those bindings against the profile. An incoming stack slot is relative to the entry stack pointer, not to wherever the routine has since moved it.

- Name the section explicitly: read-only bytes in `rodata`, mutable initialized bytes in `data`, reserved zero-initialized storage in `bss`, and instructions in `text`. The linker script still decides placement and permissions. A compile-time constant need not have a storage address.
- A byte literal has a defined encoding and no implicit terminator or padding. The example uses ASCII bytes and an explicit zero; check the literal against the declared element count. Give wider scalars a target byte order and make alignment and any structure padding inspectable in a layout listing. Do not infer an MMIO access width from the host Haskell type.
- Routine-local labels such as `.loop` are scoped to a routine and do not export symbols. A label marks an instruction address, not a nested routine or a new stack frame. Prefer named labels over numeric forward/backward references in checked examples. Keep symbol visibility and external signatures explicit.

## Example: walk a packed byte array

Illustrative RV64 code under the standard integer calling convention. `print_byte` takes an unsigned byte in `a0` and returns no value. The proposed external declaration records the argument type; the selected profile checks the physical location.

~~~text
section rodata

mystr : array 14 u8
mystr = b"hello, world!\0"

section text

extern print_byte : u8 -> none

myroutine : none -> none
myroutine =
  addi sp <- sp, -16
  sd 8[sp] <- ra
  sd 0[sp] <- s0
  pseudo lla s0 <- &mystr

  .loop:
    lbu a0 <- 0[s0]
    beq a0, zero, .done
    pseudo call print_byte
    addi s0 <- s0, 1
    jal zero, .loop

  .done:
    ld s0 <- 0[sp]
    ld ra <- 8[sp]
    addi sp <- sp, 16
    pseudo ret
~~~

The loop reads the first byte before advancing, stops without printing the terminator, and keeps the cursor in a callee-saved register across the call. It saves the original `s0` and the incoming return address explicitly. The example uses RV64 stack saves; an RV32 version would use different save instructions and slots. The chosen literal contains a terminator, but its pointer type alone does not prove that every load stays within the array. A later checked form could track the remaining length or make the NUL-terminated traversal contract explicit.

## Address, memory and instruction identity

- `&mystr` denotes a symbol's address. `pseudo lla s0 <- &mystr` materializes a local address; it is not a dereference. `lbu a0 <- 0[s0]` reads memory. Brackets make a memory access visible, while `addi` computes a value without reading memory. A base-plus-offset load such as `lw t1 <- 4[sp]` is one base instruction when the signed 12-bit byte offset fits; no separate address temporary is needed.
- A pointer type says what may be addressed; a mnemonic says what bits the instruction produces. On RV64, `lw` sign-extends and `lwu` zero-extends. Do not silently choose between them from `*u32`: the standard RV64 integer calling convention uses the sign-extended register representation for a 32-bit unsigned argument even when arithmetic widening to 64 bits requires zero extension.
- One real source instruction should map to one target instruction on emission, before linker relaxation. Make pseudos such as `lla`, `call`, and `ret` explicit and show their expansion and relocations in a pre-link listing. Make enabled ISA extensions and compression policy explicit. Refuse an operand that does not fit, rather than synthesizing a sequence without saying so. The final linked image is a separate view: a linker may relax an address or call sequence. A post-link disassembly is evidence for the image that actually runs, not a property of the pre-link listing.

## What the checker should know

1. **Instruction and pointer types.** Reject a dereference through a register known to hold an integer. Give deliberate raw-address or MMIO use a visible assertion or unsafe boundary, rather than treating every integer as a pointer. Do not claim bounds, alignment, lifetime or aliasing safety unless that particular fact is checked.
2. **Calls and control flow.** Check register width and argument placement against a declared entry contract. At a call, discard facts about caller-clobbered registers and add the declared result facts. At a label, retain facts valid on all incoming edges and require consistent stack state before using a stack slot. A loop back edge must justify its entry facts, too. Diagnose use of a clobbered register, incorrect stack alignment, and missing restoration on a return path. No automatic saves.
3. **Explicit stronger contracts later.** A profile could distinguish ordinary calls from trap entry and return, and encode obligations such as restoring saved interrupt state on every exit. An interrupt-mask token would only track the local hart's prior state, not claim inter-hart exclusion. Only track a required operation order when it is declared and the analyzer can validate it on all relevant paths. External code, indirect transfers, and hardware assumptions remain explicit trust boundaries.

A base ISA mode need not choose a calling convention. Start with one standard RISC-V ABI profile for calls, then try a versioned FP-RISC profile as a separate interop fixture. No default tagged-value layout, ownership protocol, actor setup, or trap frame should leak into standalone code. See [FP-RISC ABI notes](2026-12-18-ABI-AND-CACHE.md) for why the FP-RISC contract needs a version.

## First prototype and acceptance

Start with a parser, instruction/operand checks, section layout, local labels, and a small call/stack checker for the example. Emitting conventional assembly for an external assembler is enough for the first prototype; a native object writer is not required. Keep macros, general alias analysis, instruction scheduling and optimizer work out of scope.

- **Bytes and result:** the symbol contains exactly 14 bytes ending in `00`; a known test stub observes exactly the 13 visible bytes in order and may clobber caller-saved temporaries.
- **Rejections:** wrong byte-array length, dereference through a known integer, stale temporary after a call, incompatible join state, unbalanced stack at return, and out-of-range direct load offset. Include good controls so the checker does not pass by rejecting everything.
- **Placement and linkage:** inspect object relocations and final disassembly with pinned tools. In the local PC-relative address pair, the low relocation names the AUIPC anchor, not the data symbol. Place the symbol at `+0x7ff` and `+0x800` from that anchor in separate no-relax RV64I fixtures to test the signed-low carry. If relaxation is enabled, show the final instruction sequence separately.
- **Independence:** assemble and link a standalone example without FP-RISC. Only after that, link a fixture against a pinned FP-RISC ABI profile and verify arguments, results and preserved registers in both directions.

Still open: exact physical-binding syntax, byte-literal encoding and escape rules beyond the example, how much layout inference to allow, and the first pointer/region annotations. No implementation, assembly run, ABI validation, or firmware migration has been done in this intent PR.

## References

- [RISC-V ISA: RV32I loads and stores](https://docs.riscv.org/reference/isa/unpriv/rv32.html)
- [RISC-V ISA: RV64I loads and stores](https://docs.riscv.org/reference/isa/unpriv/rv64.html)
- [RISC-V Assembly Programmer's Manual](https://github.com/riscv-non-isa/riscv-asm-manual)
- [RISC-V psABI: integer calling convention](https://riscv-non-isa.github.io/riscv-elf-psabi-doc/#integer-calling-convention), [PC-relative symbol addresses](https://riscv-non-isa.github.io/riscv-elf-psabi-doc/#pc-relative-symbol-addresses), and [function-call relaxation](https://riscv-non-isa.github.io/riscv-elf-psabi-doc/#function-call-relaxation)
