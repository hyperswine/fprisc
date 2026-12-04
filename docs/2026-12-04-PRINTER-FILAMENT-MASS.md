# Printer dashboard: filament left on each spool (4 December 2026)

The dashboard at 3dprint.cswine.cloud shows a "Filament left" row in each printer's details, and
`/api/status` carries the same text as `filament_left`.

## Where the numbers come from

The printers do not report how much filament a spool holds (an AMS reads only Bambu's own tagged
spools). CoScad's print driver keeps a ledger instead (coscad `models/lib/filament.sol`,
`models/printer-filament.json`): when a printer acknowledges a job, the slicer's gram estimate for
each filament is taken off the spool it prints from, and the ledger is copied over ssh to
`<store>.filament.json` beside the host's store. The host only reads that file.

```
{"schema": 1, "updated": TIME, "printers": [{"id": "a1", "spools": [
  {"feed": "AMS 1 slot 1", "material": "PLA", "colour": "FFFFFFFF",
   "remaining_g": 958.4 or null, "used_g": 41.6, "since": TIME, "updated": TIME}]}]}
```

A spool whose mass the owner has not given shows what has been used since tracking began
("82 g used since 2026-12-04 (spool mass not set)"); one with a mass shows "951 g left"; an
estimate that has run past zero shows "empty by estimate (12 g over)". A printer with no entry
shows "Not tracked".

## In the host

- `examples/printer-dashboard/filamentledger.fpr`: reads the file every 5 seconds, at most 64 KiB
  and through the same depth check as printer reports. A file that is missing, too large,
  malformed or of another schema changes nothing shown and is logged once. On new contents it
  sends each printer's text to the registry (`Registry.Filament id text`).
- `registry.fpr`: each row keeps the text (at most 400 bytes) and the snapshot adds
  `filament_left`.
- `examples/printers.fpr`: the "Filament left" row.
- `examples/printer-host.fpr`: `--filament-ledger=PATH` (default `<store>.filament.json`).

Check: `tests/printer_filament.fpr` (text for known, unknown and overrun spools; rounding; refused
files). Run locally in demo mode with a ledger for printer id `demo` and a throwaway sign-in key:
`/api/status` showed the text, followed a change within 5 seconds and kept the last value when the
file was broken.

## Deployed

Release `filament-mass-20261204T210401` on the mini (rollback copy of the previous app under
`rollback/` of the same name), built from this branch on main 3136897c. After the restart the host
held its four printer connections, `/` answered 200 and `/api/status` 401, and the host log shows
the ledger being read. Not checked: the row in a signed-in browser.

## Limits

The estimate is the slicer's: a cancelled job is still taken off in full, and failed prints and
manual purges are not seen. Jobs started from Bambu Studio or the printer's screen are not
counted. Weighing the spool and `sol models/print.sol setmass` corrects the number.
