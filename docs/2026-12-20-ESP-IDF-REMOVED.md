# ESP-IDF host and ESP32-C3 ESP-IDF app removed (20 December 2026)

## Why

ESP-IDF (`~/.espressif`) is no longer installed on the development Mac. The
ESP targets we keep are the bare-metal ones with our own BSPs, which need
only Espressif's `riscv32-esp-elf` GCC and esptool 4.x
(`uv tool install "esptool<5"`). A survey found no repository other than
fprisc itself using `--host=esp-idf` (only `machine/esp-idf/examples`), and
CI never built it. Keeping a host nobody builds would let it rot silently.

## What was removed

- The posix system's ESP-IDF host: `machine/esp-idf/` (build, run and board
  suite scripts, HAL, examples) and `platform/esp-idf/` (Wi-Fi, BLE, GPIO and
  radio C for that host).
- Compiler: `--host=esp-idf` and its 1.x alias `--system=esp-idf`, the
  `espHost` plumbing (`eiEspHost`), its refusals and the `rv32-idftls1`
  interface, and the `HartTlsEsp` hart lowering in `Codegen/Target/RV.hs`.
  `--host=` stays: `--host=unix` is accepted (the only host, the default) and
  any other name is refused by name, so scripts that pass `--host=unix` keep
  working.
- `fpr build`/`fpr run` (`sol-vm/Build.hs`): the `--host=esp-idf`,
  `--system=esp-idf` and `--port` options and the `espIdf` launcher.
- Runtime and posix HAL: every `FPR_ESP_IDF` and `FPR_ESP_IO_SMOKE` section
  in `runtime/` and `machine/posix/` (TLS hart cell `fpr_esp_hart`, FreeRTOS
  pthread configuration, lwIP start, eventfd wake, the unavailable ConnHost
  and DnsHost stubs). They were removed with `unifdef -UFPR_ESP_IDF`, so the
  unix (macOS, Linux) build compiles exactly the code it compiled before.
- std: `std/esp.fpr` (Wi-Fi and BLE) and `std/gpio.fpr`, whose only
  implementation was `platform/esp-idf/gpio.c`, with their Safety entries and
  the `std/ble`/`std/wifi` deprecation redirects to `std/esp`.
- The ESP32-C3 application on ESP-IDF in `machine/builtin/esp32c3/`:
  `build_app.sol`, `CMakeLists.txt`, `main/CMakeLists.txt`, `main/main.c`,
  `main/file.c` (SPIFFS), `main/io.c`, `main/gpio_clock.c`, the `sdkconfig.*`
  files, `tests/check_spiffs_power.sol` and `spiffs_power.c`,
  `tests/media-reset` (an IDF project) and `tests/journal-damage.fpr` (it
  needed the SPIFFS File API). Its qualification record moved unchanged to
  `archive/2026-11-28-ESP32C3-IDF-QUALIFICATION.md`.

## What stays

- `machine/builtin/esp32c3/baremetal/` (with `radio/`),
  `machine/builtin/esp32p4/baremetal/` and `machine/builtin/esp32/`.
- From the C3 directory, what bare metal uses: `examples/`, `lib/`, `boards/`,
  `main/log.c`, `main/flash_log.c`, `main/memory.c` and their headers,
  `main/compile.cmake`, the board checks (`check_board`, `check_journal`,
  `check_endurance`, `check_power`), `tests/raw_power.c`, and `ota_slot.sol`
  with the two partition CSVs, which `baremetal/radio/radio_ota.sol` uses.
- `ota_slot.sol` still reads partition tables with ESP-IDF's
  `gen_esp32part.py` through `IDF_PATH`. Until that parser is ported to Sol,
  OTA staging needs an ESP-IDF checkout; RAM and flash builds do not.
- Dated records that mention the host (`archive/2026-09-23-ESP-IDF.md`,
  `archive/2026-10-03-ESP-LIMITS.md`, the 4 December board runner record and
  others) are history and were left as written.
