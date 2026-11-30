# The buddy's payloads hold heap objects on a 32-bit word (8-aligned), measured
# by running runtime/buddy.c on qemu-system-riscv32 (tests/rv32/buddy_align.c).
# CC and QEMU override the tools.
H = use "helpers".
>! root = H.root Unit; work = tempDir "fpr-rv32-buddy"; elf = "{work}/buddy.elf";
  ProcessResult bc bo be = H.call [H.envOr "CC" "riscv64-unknown-elf-gcc","-march=rv32imac_zicsr","-mabi=ilp32","-mcmodel=medany","-O2",
    "-ffreestanding","-fno-builtin","-fno-tree-loop-distribute-patterns","-nostdlib","-nostartfiles","-Wl,--section-start=.boot=0x80000000,-Ttext=0x80001000","-Wl,--no-warn-rwx-segments",
    "-DFPR_BUDDY_MIN=4096","-I{root}/runtime","{root}/tests/rv32/buddy_align.c","-lgcc","-o",elf] [] 60000;
  _ = (if bc == 0 then Unit else error "build: {bo}{be}");
  ProcessResult code _ err = H.call [H.envOr "QEMU" "qemu-system-riscv32","-machine","virt","-m","16M","-nographic","-bios","none","-kernel",elf] [] 20000;
  if code == 0 then print "rv32_buddy: payloads hold heap objects: PASS" else error "rv32 buddy: exit {code} (tests/rv32/buddy_align.c line, if positive) {err}".
