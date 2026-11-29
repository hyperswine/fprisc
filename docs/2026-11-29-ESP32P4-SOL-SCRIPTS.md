# ESP32-P4 bare-metal scripts in Sol (29 November)

Kind: delivery record. Branch `port/esp32p4-baremetal-sol`. Applies the
Sol-only script policy (`tools/sol-only-check.sol`) to
`machine/builtin/esp32p4/baremetal/`, following the ESP32-C3 ports
([top level](2026-11-29-ESP32C3-SOL-SCRIPTS.md) and `baremetal/`, eb62ca44).

## What changed

| Was | Now | Notes |
|---|---|---|
| `build.sh` | `build.sol` | same compiler and linker commands, same outputs |
| `check.py` | `check.sol` | also holds the helpers the others `use`: the esptool command, the repository lookup, the DTR/RTS tool |
| `check_ble.py` | `check_ble.sol` | |
| `check_flash.py` | `check_flash.sol` | |
| `flash_bench.py` | `flash_bench.sol` | MD5 and esptool's image checks are Sol |
| | `serial_lines.c` | new: sets DTR and RTS on a port another process holds open |

Command lines, messages and exit statuses are the Python's. A failure prints
its message, not a traceback. The scripts find the repository from the
current directory, or `FPRISC_ROOT`.

## esptool: the library became the command line

As on the C3, `ESPTOOL` names the command (default `esptool.py`, split on
spaces).
- **check, check_ble.** `--before default_reset --no-stub load_ram`, then the
  check opens the port with `Serial`. `--chip esp32p4` takes over the
  Python's `CHIP_NAME` check.
- **flash_bench.** A chain of runs keeps the P4 in its downloader:
  - the first run, `--no-stub get_security_info`, resets into the ROM loader.
    Its output gives the MAC, secure boot and flash encryption;
  - `flash_id` uploads the stub, and later runs reuse it
    (`--before no_reset --after no_reset_stub`);
  - the P4 stays in the stub at the end, as before.

  `flash_md5sum` comparisons became `verify_flash`, writes `write_flash` and
  reads `read_flash`. The erase is `erase_region`. Several readbacks share one
  `verify_flash` run, and a failure names the first offset in the Python's
  order. The Python compared three MD5s of the flash outside the test ranges
  before and after a change. The CLI prints no digest, so that check uses
  64 KiB pieces, at most 100 files a run:
  1. each piece is verified against the backup;
  2. pieces that differ, such as NVS written since the backup, are read;
  3. after the change every piece must verify against its earlier bytes.

## DTR and RTS: serial_lines.c

Sol's `Serial` has no modem-control operation. The P4 checks need one:
- `--button-dtr` bounces GPIO35 through the CH343's DTR line;
- `check_flash` resets the P4 with an RTS pulse;
- every RAM check, and restore's boot check, ends with esptool's RTS hard
  reset.

The scripts build `serial_lines.c` with the host compiler (`HOST_CC`, default
`cc`) into the run's scratch directory. They run it on the port they hold open,
for example `serial_lines PORT lines=01 ms=100 rts=0`. `P4_SERIAL_LINES`
names a replacement command. After opening a port, a script sets both lines
off in one `TIOCMSET` (`lines=00`). That is the state esptool's reset leaves,
and the state `check_flash.py` asked pyserial for.

## Checks (no hardware)

Nothing here opened a real serial port, flashed, RAM-loaded or erased.

- `fpr check` passes on all five scripts. The policy check passes.
- **build.** build.sh and build.sol built into the same directory gave
  identical files, every object, map, ELF and `selfcheck.bin`. The variants
  were the default, `P4_BLE_SAMPLE=1`, `P4_FLASH_CHECK=1`, both together, and
  `P4_SOURCE` set to the servo example. The cross compiler came from
  `~/.espressif` and esptool 4.9.0 did the elf2image.
- **flash_bench, pure parts.** The Python (IDF 5.3, esptool 4.9.0) and the
  Sol port ran `plan` on the same files. Output and errors were the same,
  except the wording for a missing file:
  - 18 backups: valid, missing files, length, SHA-256, occupied test space, table digest,
    no digest row, encrypted or bad entries, other layouts with quoted and
    escaped labels in the repr, trailing bytes;
  - 26 images: the real bench image, the RAM image, truncations, magic,
    `append_digest` 0 and 2, checksum, digest, chip id (warning) with and
    without a re-signed digest, entry point, extra bytes, 17 segments, a
    broken descriptor and segment address, too big;
  - nine usage errors.

  The bench table sector and the OTA selector were byte-identical. The Sol
  MD5 matched hashlib on 14 lengths around the block boundaries.
- **The board scripts against a simulated P4.** A Python simulator on a
  pseudo-terminal speaks the RAM-check, BLE and journal protocols. It reads a
  log of DTR/RTS changes: GPIO35 follows DTR while RTS is off, and an RTS
  pulse with DTR off is a reset. The Python originals (with esptool's
  `detect_chip`/`load_ram` and pyserial replaced) and the Sol ports (with
  fake `ESPTOOL` and `P4_SERIAL_LINES`) ran against it. They gave the same
  output, errors, exit statuses and line events:
  - `check`: every mode, and the 15 s timeout. The failures were a missing
    line, too few bounce IRQs and a missing debounce line;
  - `check_ble`: restarts, a 3 s endurance, a heap change, a failed program,
    the observer's three refusals, the 12 s missing-line timeout, and usage;
  - `check_flash`:
    - begin, recover and endurance;
    - power-cycle with a USB detach, and a detach that was too brief;
    - a FAIL line, the wrong records, a count mismatch;
    - a console that answers late or never, a mount timeout, and usage.
- **flash_bench against a fake esptool on a 32 MiB flash file.** The Python
  ran against an equivalent fake stub, from the same starting flash. The flash
  bytes after each run were identical, and so were the messages:
  - install on a flash that has drifted from the backup in NVS and in free
    space, so two pieces are read; then replace and restore, ending with the
    boot marker over the simulator;
  - restore of an untouched flash;
  - refusals: live table, factory app, occupied slot, unexpected table at
    restore, MAC, secure boot, 16 MiB flash, a write MD5 mismatch, a change
    outside the test ranges at install and at restore, the wrong
    `--previous`, and a missing boot marker.
- `serial_lines.c` built with the host compiler. Run on a pseudo-terminal, it
  refused with `TIOCMGET: Inappropriate ioctl for device`, and the check
  failed cleanly.

Not exercised: real esptool against a real P4, the CH343's line behaviour,
the BLE observer, and power removal.

## Behaviour differences

- The Python never closed the port between esptool and the check. Now
  esptool exits and the check reopens the port. Closing drops DTR and RTS
  together, and macOS raises them together on open. On the CH343's
  two-transistor circuit both states are idle, but output in that gap is
  lost, and a staggered transition could reset the P4. This is untested on
  the board.
- The esptool output is the CLI's, and `flash_bench` prints it, except for the
  piecewise verifies.
- `write_flash` keeps esptool's chip-revision check on the app image. The
  Python's raw stub writes had none.
- A missing `P4_SOURCE` directory stops `build.sol` at once. build.sh went on
  and failed in cmake.
- `build.sol` takes its source files from `FPRISC_ROOT`. build.sh took them
  from its own directory.

## Sol gaps met

- No DTR/RTS control (the C helper above), and no MD5 (written in Sol).
- `exists` in a polling loop sees the change, but the statement then fails at
  commit: `conflict on [...]; guarded retry refused after immediate external
  effects`. The USB wait uses `test -e` in a child process.
- `collect` is a prelude name (`fpr check`: "collect is defined by the Sol
  prelude ...").
- A linear `Serial` cannot be passed through `_ = (if bad then fail s ...
  else Unit)`: "case branches disagree on use of linear variable(s)". Each
  check threads the port: `s2 = (if bad then fail s1 ... else s1)`.
