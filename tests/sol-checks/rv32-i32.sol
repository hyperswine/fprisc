# Signed and unsigned I32 promotion at both tagged limits on RV32.
H = use "helpers".
>! root = H.root Unit; work = tempDir "fpr-rv32-i32"; elf = "{work}/i32.elf";
  ProcessResult bc bo be = H.call [H.envOr "CC" "riscv64-unknown-elf-gcc","-march=rv32imac_zicsr","-mabi=ilp32","-mcmodel=medany","-O2",
    "-ffreestanding","-fno-builtin","-fno-tree-loop-distribute-patterns","-nostdlib","-nostartfiles","-Wl,--section-start=.boot=0x80000000,-Ttext=0x80001000","-Wl,--no-warn-rwx-segments",
    "-ffunction-sections","-fdata-sections","-Wl,--gc-sections","-msmall-data-limit=0","-I{root}/runtime","{root}/tests/rv32/i32_widen.c","-lgcc","-o",elf] [] 60000;
  _ = (if bc == 0 then Unit else error "build: {bo}{be}");
  ProcessResult code _ err = H.call [H.envOr "QEMU" "qemu-system-riscv32","-machine","virt","-m","16M","-nographic","-bios","none","-kernel",elf] [] 20000;
  if code == 0 then print "RV32 I32 widening: PASS" else error "RV32 I32: exit {code} (tests/rv32/i32_widen.c line, if positive) {err}".
