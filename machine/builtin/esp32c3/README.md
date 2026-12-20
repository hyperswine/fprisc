# ESP32-C3 Builtin

FP-RISC Builtin programs run on the ESP32-C3 through our own bare-metal BSP
in [baremetal/](baremetal/README.md), with no ESP-IDF. The radio (Wi-Fi and
BLE) support is in [baremetal/radio/](baremetal/radio/README.md). The
ESP-IDF application that used to live here was removed on 20 December 2026
(docs/2026-12-20-ESP-IDF-REMOVED.md); its measured qualification record is
docs/archive/2026-11-28-ESP32C3-IDF-QUALIFICATION.md.

What stays in this directory is shared by the bare-metal builds and checks:

- `examples/` and `boards/supermini.fpr`: the FP-RISC programs that
  `baremetal/build.sol` compiles (selfcheck, button, journal, endurance, ble).
- `lib/`: the board modules those programs import (IO, GPIO, clock, journal,
  BLE, File). Import them with a path relative to the program, for example
  `IO = use "machine/builtin/esp32c3/lib/io".`
- `main/`: C shared with the bare-metal link: the journal format (`log.c`,
  `flash_log.c`, built with `-DFPR_C3_BAREMETAL`), the Builtin memory hooks
  (`memory.c`) and `compile.cmake`, which runs `fpr compile
  --system=bare-metal --profile=builtin --target riscv32imc` and assembles
  the program and its imported units.
- Board checks run by `fpr sol`: `check_board.sol` (the esptool and serial
  helpers the others `use`), `check_journal.sol`, `check_endurance.sol` and
  `check_power.sol`. `ESPTOOL` names the esptool command, default
  `esptool.py` (esptool 4.x). Set `FPR_C3_BOARD` to this directory if a
  script cannot find it from its command line.
- `ota_slot.sol` with `partitions-ota.csv` and `partitions-journal.csv`:
  stages and selects images in the two OTA slots; `baremetal/radio/radio_ota.sol`
  uses it. It still reads the partition tables with ESP-IDF's
  `gen_esp32part.py` through `IDF_PATH`, so it needs an ESP-IDF checkout
  until that parser is ported to Sol.
- `tests/raw_power.c`: the host fault test for the raw journal format:

      cc -std=c11 -O2 -Imain main/log.c tests/raw_power.c -lz -o /tmp/c3-raw-power
      /tmp/c3-raw-power

  It interrupts signature programming and the body and commit writes at
  every simulated bit boundary, remounts, and checks the prior records.
