# Build the RV32 task-service vectors and run them under QEMU's virt machine.
#
#   fpr sol machine/builtin/esp32c3/baremetal/radio/tests/check-tasks.sol
#
# CC (default riscv32-esp-elf-gcc) and QEMU (default qemu-system-riscv32) override the
# tools. With C3_RADIO_SYS set to the pinned esp-wifi-sys checkout, the locked Wi-Fi
# header is generated and the Wi-Fi callbacks are exercised too. Run inside the
# repository or set FPRISC_ROOT. The exit status is QEMU's.
A = use "../audit".
G = use "../generate_wifi".

entry : unsafe Unit -> Unit .
entry u =
  root = A.radioDir (A.findRoot Unit);
  here = "{root}/tests";
  build = tempDir "fpr-c3-tasks-";
  package = A.setting "C3_RADIO_SYS" "";
  extra = (if package == "" then [] else
    _ = A.verifyPackage root package >>
        writeNow "{build}/wifi_config.h" (G.header (G.bindingsOf package) + "\n");
    ["-DC3_TEST_WIFI", "-DC3_RADIO_QUEUE_BYTES=2048", "-I{build}", "{root}/wifi_services.c", "{root}/wifi_irq.c",
     "{root}/coex.c", "{root}/radio_phy.c", "{root}/os_timer.c", "{root}/alloc.c"]);
  compile = List.concat [
    [A.setting "CC" "riscv32-esp-elf-gcc", "-march=rv32imc_zicsr", "-mabi=ilp32", "-Os",
     "-ffreestanding", "-nostdlib", "-ffunction-sections", "-fdata-sections", "-Wl,--gc-sections", "-Wall", "-Wextra", "-Werror",
     "-msmall-data-limit=0", "-mno-relax",
     "-DC3_INTERRUPT_MATRIX=0x80200000u", "-I{root}", "-T", "{here}/vectors.ld", "{here}/vectors_start.S", "{here}/task_vectors.c",
     "{root}/task.c", "{root}/task_switch.S", "{root}/os_queue.c", "{root}/event_group.c", "{root}/btdm_services.c", "{root}/btdm_irq.c", "{root}/../interrupt.c"],
    extra,
    ["-lgcc", "-o", "{build}/vectors.elf"]];
  built = unwrap (Proc.inheritNow (ProcessSpec compile "" [] "" 0));
  if built != 0 then Script.exit built else
  ran = unwrap (Proc.inheritNow (ProcessSpec [A.setting "QEMU" "qemu-system-riscv32", "-machine", "virt", "-bios", "none",
                                             "-kernel", "{build}/vectors.elf", "-nographic"] "" [] "" 0));
  Script.exit ran.

>! entry Unit.
