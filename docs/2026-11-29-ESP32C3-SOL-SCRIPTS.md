# ESP32-C3 host scripts in Sol (29 November)

Kind: delivery record. Branch `port/esp32c3-top-sol`. Applies the Sol-only
script policy (`tools/sol-only-check.sol`) to the top level of
`machine/builtin/esp32c3/`. `baremetal/` is a separate port.

## What changed

The six Python scripts and the one shell script became Sol scripts with the
same base names. Each keeps its command line, messages and exit statuses.

| Was | Now | Notes |
|---|---|---|
| `build_app.py` | `build_app.sol` | runs `$IDF_PATH/tools/idf.py` directly. The Python ran it under its own interpreter. |
| `check_board.py` | `check_board.sol` | also holds the shared helpers: the esptool command, `until`/`receive` over `Serial`, Python-style byte reprs, and finding the script's directory |
| `check_endurance.py` | `check_endurance.sol` | |
| `check_journal.py` | `check_journal.sol` | |
| `check_power.py` | `check_power.sol` | the run id comes from `od -N8 /dev/urandom`. The Python used `secrets.token_bytes`. |
| `ota_slot.py` | `ota_slot.sol` | esptool's image checks are in Sol. CRC-32 continued from `0xFFFFFFFF` is a bitwise loop, because `Bytes.crc32` takes no start value. |
| `tests/check_spiffs_power.sh` | `tests/check_spiffs_power.sol` | |

A script that `use`s another keeps the Python's imports: `check_endurance`,
`check_journal` and `check_power` use `check_board`, and `check_power` uses
`check_journal`. Sol ignores the statements of a module it imports.

## esptool: the library became the command line

The Python called esptool's library (`detect_chip`, `load_ram`, the flasher
stub) over one open port. Sol calls the command line instead. `ESPTOOL` names
it; the default is `esptool.py`, which ESP-IDF's `export.sh` puts on `PATH`.
The value is split on spaces, so `python -m esptool` works.

- **Board checks.** A check RAM-loads an image with `load_ram`, using
  `--before default_reset --after no_reset`. Without an image, it hard-resets
  with `read_mac --after hard_reset`. It then opens the port with `Serial`.
  `--chip esp32c3` takes over the Python's `CHIP_NAME` check.
- **`ota_slot`.** It runs a chain of esptool commands that keeps the C3 in its
  downloader:
  - the first command, `--no-stub get_security_info`, resets the C3 into the
    ROM loader and stays there. Its output gives the chip revision, secure boot
    and flash encryption.
  - each later command uses `--before no_reset --after no_reset_stub`. The
    flasher stub is uploaded once and then reused.
  - `read_mac --after hard_reset` resets the C3 at the end, on failure too, as
    the Python's `finally` did.

  `flash_md5sum` comparisons became `verify_flash` (on the device, a mismatch
  shows as `digest mismatch`). Writes became `write_flash`, which checks the
  written MD5 itself. Reads became `read_flash` into scratch files.
- The partition tables still come from ESP-IDF's `gen_esp32part.py`, as
  before, so `IDF_PATH` and the IDF environment's `python` are needed.

## Sol gaps met

- **A script cannot learn its own path.** `build_app`, `ota_slot` and
  `check_spiffs_power` need the board directory, which the Python took from
  `__file__`. `CB.scriptDir` reads the Sol process's command line
  (`ps -o args= -p $PPID` from a child) and resolves the token that names the
  script. If that fails, set `FPR_C3_BOARD` to the board directory.
- **Serial ports cannot preset DTR/RTS.** `Serial.open` leaves both lines at
  the OS default, which on macOS is both asserted. The Python set both false
  before opening, for `check_board --attach` and `check_power`. esptool's own
  USB Serial/JTAG reset sequence passes through (DTR, RTS) = (1, 1) as a
  non-reset state, but nobody has confirmed this on the board.
- **No random source and no MD5.** The run id comes from `od`. MD5 work goes
  to esptool (`verify_flash`, `write_flash`) and `gen_esp32part.py`.
- `Stream.openRead` refuses `/dev/urandom` ("file reader requires a regular
  file").
- A block in parentheses in a case arm, `[s] -> (_ = g s; "a")`, does not
  parse, and the error points at a later line.
- Name clashes with the prelude: `send` and `run`, renamed `sendB` and
  `runOta`. `List.takeWhile`, `List.sort` and `Str.trimEnd` do not exist.

## Checks (no hardware)

Nothing here opened a real serial port, flashed, or wrote an OTA slot.

- `fpr check` passes on all seven scripts.
- **Pure parts, `ota_slot`.** A harness ran the Python's `image_size` and
  `selection` from the IDF 5.3 environment (esptool 4.9.0) and the Sol port on
  the same inputs, and the 150 output lines were identical. The inputs were:
  - seven real C3 images, both RAM and flash images;
  - 31 mutations: digest, checksum, chip id, `append_digest`, magic,
    revisions with a re-signed digest, a non-flash first segment, a broken app
    descriptor, truncations, 17 segments, a padded slot and an erased slot;
  - each image at chip revisions 3, 4 and 101;
  - 17 otadata layouts.

  The OTA selector sector, its CRC, the sequence choice and both partition
  tables were also identical.
- **Pure parts, `check_endurance` and `check_power`.** The `FPR STATS` parser
  matched the Python regex on 11 edge lines. The digest, the record samples and
  the witness event check were identical.
- **Board scripts against a simulated C3.** A Python simulator on a
  pseudo-terminal speaks the echo, logger, selfcheck, journal and endurance
  protocols. The Python originals (with esptool's `detect_chip`/`load_ram`
  replaced) and the Sol ports (with `ESPTOOL` set to a fake) ran against it.
  Their output was the same, except for elapsed-time jitter in `check_endurance`:
  - `check_board`: every mode, `--attach`, and the failure messages (mismatch,
    trailing data, missing marker with its tail);
  - `check_journal`: healthy, empty and damaged journals;
  - `check_endurance`: pass, bad group, residency change, panic;
  - `check_power`: `arm` and `verify` after a lost connection, with a damaged
    tail repaired, and through the append limit. The witness files were the
    same apart from the random id.
- **`ota_slot` against a fake esptool on a 4 MiB flash file.** The Python ran
  against an equivalent fake stub. The 18-step chain gave the same output and
  the same flash bytes after every step. The steps were `status`, `backup`,
  `install` with and without `--replace-backup`, `select` (rollback),
  `--reference`, `provision-journal` (pass and refused), and secure boot
  refused.
- **`build_app`.** The `idf.py` argument vectors were identical for six
  option sets, including a symlinked source and a relative `--build-dir`. So
  were the usage errors.
- **`check_spiffs_power`.** The compiler command was identical to the shell
  script's. The built check ran with a bad argument and exited 2 both ways.
  The full run takes many minutes and was stopped.

Not exercised: real esptool against a real C3, USB Serial/JTAG line
behaviour, and power removal.
