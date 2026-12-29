# QOS Native RV32 allocation budget trial

2026-12-27 · opt-in tooling for compiler 74b62fa0

## Intent

Choose inline allocation sites across an entire RV32 application with a fixed text growth allowance. Cold sites go directly to the compiler's existing register-preserving refill sequence. The tool works after register allocation so both paths retain identical clobbers and object layout. It does not change public calling conventions. The usual compiler path is unchanged.

Compile the same sources once with `FPR_QOS_NATIVE_OPT=1`, explicit `--system=qos-native --target=rv32` and bump allocation enabled. Keep the original `main.s` and `main.s.units` together. Run the following from the FP-RISC root, with new output directories.

```sh
./fpr sol tools/rv32-alloc.sol build/main.s training
# Assemble and link training/main.s and the units named by training/main.s.units.
# Keep local symbols in the ELF. Use the HDL issue trace.c plugin on one hart.
./fpr sol tools/rv32-alloc.sol build/main.s chosen --budget 16384 \
  --elf training.elf --trace training.trace
# Reuse matching counts to try another limit.
./fpr sol tools/rv32-alloc.sol build/main.s smaller --budget 8192 \
  --profile chosen/profile.json
```

The trace must contain little-endian PC, instruction and data address triples from the training ELF at its linked addresses. Rebase relocated process PCs first. Each marker counts an executed allocation attempt. Rank attempts per reserved byte, skip zero-count sites, break ties by source order and reassemble affected units to check actual extra text against the refill-only version. A hash of the assembly inputs guards against stale counts. A partial trace only describes the observed interval. The greedy policy does not guarantee optimal selection.

Use the emitted root and unit list together. Recompute any instruction-cost or WCET reports from the final binary. Source comments still describe pre-selection code. Check the final packed file against its loader limit separately. Linker relaxation, relocation records, data, padding and packaging are outside the assembly budget.

## Results

Main from GUI shell 0f9b5fb4 and QOS a5fe9d4d used the original source syntax with FP-RISC d6419f04 plus the native P1 codegen backport. The 42 units had 1,829 candidate sites. The test assigned site i a synthetic count of `(1777 * i) % 1000`, starting at zero.

| Configuration | Object text bytes | Inline sites |
|---|---:|---:|
| Original compiler, calls only | 611,588 | 0 |
| P1 all inline | 766,848 | 1,829 |
| P1 refill only | 600,308 | 0 |
| P1 with 16 KiB budget | 613,412 | 148 |

The selected build reserved 16,364 bytes, added 13,104 bytes and passed a relocatable link. These counts exercise the budget. They do not predict desktop speed or prove a packed image fits.

`./fpr sol tools/test-alloc.sol full/main.s plugin.so` runs a separate RV32 QEMU path-selection regression. Supply Main's P1 assembly and the compiled HDL issue trace plugin. The test extracts a 12-byte allocation, uses a minimal hart window and a counting refill stub, and executes two copies 20 times and once respectively. A 120-byte budget retained the hot copy only. Growth was 90 bytes and the slow path count fell from 21 to one. Both runs checked the region counter. Real slab exhaustion, ownership, packing and a full desktop profile remain separate validation steps.

The same regression passed on the current compiler using the repository probe. Run from the FP-RISC checkout with HDL pointing to the sibling HDL repository on macOS.

```sh
out=$(mktemp -d)
FPR_HOME="$PWD" FPR_PATH="$PWD" FPR_QOS_NATIVE_OPT=1 ./fpr compile \
  --system=qos-native --target=rv32 --prelude="$PWD/core/prelude.fpr" \
  tests/rv32/qos_native.fpr "$out/main.s"
cc -O3 -dynamiclib -undefined dynamic_lookup -I"$(brew --prefix)/include" \
  $(pkg-config --cflags glib-2.0) "$HDL/tools/spectre-mpu/issue/trace.c" \
  -o "$out/plugin.so" $(pkg-config --libs glib-2.0)
./fpr sol tools/test-alloc.sol "$out/main.s" "$out/plugin.so"
```

## Sol port verification

On the M1 mini, the Sol and Python tools produced byte-identical assembly, ABI sidecars and JSON profiles for the 196-site compiler probe. Unit manifests named the same files under their respective output directories. Budgets of 0, 119 and 8,192 bytes produced 0, 88 and 6,512 bytes of measured growth. Both QEMU harnesses counted 20 hot attempts and one cold attempt. Keeping the hot path added 90 text bytes. Replaying the saved profile reproduced the selected assembly.
