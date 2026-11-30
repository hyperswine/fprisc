# The buddy's header is eight bytes on a 32-bit word

A heap pointer is 8-aligned: since 6d94bc23 (2026-11-21, the `010` small
immediates) `ISPTR` and compiled `case` both test the low three bits. The
buddy still put one word before each payload, so on a 32-bit word every
payload was 4 mod 8, and with it every slab object and every actor block.
A compiled `case` then refused each arm's tag test and fell through to the
last one.

Found as QOS Native rv32 kernels stopping at boot with `storage actor
admission: <9005.0>`: `Sys.spawnInbox` returned `Ok actor` at 0x87fb0064,
`case` took the `Err` arm, and its `why` was the actor (9005 is `T_ACTOR`).
The compiler and `a_spawn_inbox` were right; the address was not. A 64-bit
word hid it: one word is eight bytes there.

`FPR_BUDDY_HEADER` (fpr.h) is 8 at both widths and is used wherever
`sizeof(uw)` meant the header: buddy.c, the stack growth sizes, the budget
charge and the cached-bytes count. The generated code for rv64 is unchanged
instruction for instruction. Default and board slab/stack sizes already left
eight bytes for it.

Check: `tests/sol-checks/rv32-buddy.sol` runs buddy.c itself on
qemu-system-riscv32 (`tests/rv32/buddy_align.c`) and fails with the old
one-word header. End to end: `tools/native-image-check.sol rv32` in QOS.

Not changed: an rv32 header word has 24 bits for a budget tag, so a budget
record at or above 16 MiB is not charged (`fpr_charge_sized` returns early).
