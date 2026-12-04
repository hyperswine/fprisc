# The ESP32-P4 runner and board suite, in Sol

4 December 2026. The Sol-only cutover (commit 1b4aca16) removed `run.sh`,
`console.py` and `tests/check_esp_board.py`, and `fpr run --host=esp-idf`
stopped with a message. They are back as two Sol scripts.

- `machine/esp-idf/run.sol` builds (through `build.sol`), flashes with
  esptool and is the program's console over Sol's `Serial`: boot chatter
  dropped, program output on stdout, `[fpr]` lines and ESP-IDF errors on
  stderr, the program's exit status as its own. A reset under the program is
  status 2 and names the stack guard when that is what fired; `--timeout` is
  status 124. It finds ESP-IDF under `~/.espressif` when `IDF_PATH` is unset.
- `fpr run PROG --host=esp-idf [--port P] [-o DIR] [-v]` runs it
  (`sol-vm/Build.hs`, `espIdf`).
- `machine/esp-idf/examples.sol` is the board suite: eight cases, and three
  radio cases that `--quick` leaves out.

What differs from the Python:

- Console input is `--input LINE`, typed once the runtime's first line has
  arrived. Standard input is not forwarded: Sol has no read that waits on the
  serial port and stdin together.
- Sol's `Serial` has no modem-line control, so the reset is esptool's after
  the flash. `--console-only` runs esptool's reset by itself, because opening
  the port resets the board only some of the time.

Found on the way: `build.sol` failed every second build into the same
directory. Its first stage listed the generated directory and then removed
the stale units, and the listing it had read no longer matched when the stage
committed. The stage is now one command with no listing.

Run on the board (ESP32-P4 rev 1.3, ESP-IDF 5.3.2, macOS): the eight quick
cases and the three radio cases pass; `fpr run` of `cores.fpr` exits 0; a
program that does not compile exits 1 with the compiler's message; several
serial devices and no `--port` is refused with the list.
