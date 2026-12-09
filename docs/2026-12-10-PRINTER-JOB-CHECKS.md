# Printer dashboard: a sent job's checks, and how it came out (10 December 2026)

The dashboard now shows what CoScad's print checks said about the job last sent to each printer, and
lets a signed-in viewer say how that job came out. It follows the filament ledger: files beside the
host's store, written on one side and read on the other.

## What is shown

Under a printer's **Details**, a group "Last job sent from CoScad":

- **Job**: the name the job was sent under.
- **Checks before printing**: the weakest body on the plate, each flag with what could be done about
  it, and the layer-time line (CoScad `docs/2026-12-10-PRINT-GEOMETRY-CHECK.md`).
- **How it came out**: "Not said yet", or the answer and when it was given.
- Three buttons: **Printed well**, **Poor**, **Failed**. They are hidden in demo mode and when no
  job from CoScad is known for the printer.

## The two files

| file (default) | setting | written by | read by |
|---|---|---|---|
| `STORE.checks.json` | `job-checks` | CoScad's `print.sol send`, copied over ssh | the host, every 5 s |
| `STORE.outcomes.jsonl` | `job-outcomes` | the host, one line per answer | CoScad's `print.sol outcomes --pull` |

```json
{"schema": 1, "printers": [{"id": "x2d", "ref": "models/part/x2d", "job": "part-x2d-20261210-101500",
  "sent": "2026-12-10T10:15:00+1100", "lines": ["the weakest of 12 bodies is ...", "flag: ...", "could: ..."]}]}
```

```json
{"printer": "x2d", "ref": "models/part/x2d", "job": "part-x2d-20261210-101500", "result": "ok", "at": "2026-12-10T03:10:00Z"}
```

The checks file is bounded as the filament ledger is: at most 64 KiB, 24 printers, 12 lines of 300
characters each, 900 characters shown; a missing, oversized or malformed file changes nothing that
is shown and is logged once. An answer is one of `ok`, `poor`, `failed`; anything else is not
written. The answer is for the job the checks file names at that moment, and a new job (another
`ref`) clears the answer shown.

## Code

- `examples/printer-dashboard/jobchecks.fpr`: the reader (`parse`, `facts`, `watch`) and the
  answer line (`outcomeLine`, `record`).
- `examples/printer-dashboard/registry.fpr`: `JobCheck` and `Reported` commands; the snapshot
  carries `sent_ref`, `sent_job`, `sent_checks`, `outcome_note`.
- `examples/printers.fpr`: the `Report` message, the Details group and the buttons.
- `examples/printer-host.fpr`: starts the reader; a `Report` from a signed-in session appends the
  line and records what to show.

## Checked

- `tests/printer_jobchecks.fpr` passes: an entry's reference, job and joined lines; empty and
  non-text lines dropped; a printer with no entry; another schema, malformed text and deep nesting
  refused; an answer line is one JSON object; a known answer is appended and acknowledged; an
  unknown answer and an answer with no known job are not written.
- `examples/printer-host.fpr` builds with the documented command; `fpr check` passes for it and for `examples/printers.fpr`.
- `tests/printer_filament.fpr`, `tests/printer_care.fpr`, `tests/std/printertelemetry.fpr` and
  `tests/std/cameraframe.fpr` still pass.

## Deployed

On the mini as release `job-checks-20261210T020806` (rollback copy of the same name), 10 December. After the restart the
page returned 200, `/api/status` 401 signed out, four printer connections were up, and the host
logged reading `native-view.kvlog.checks.json` with entries for three printers.

## Not known / not done

- The new rows and buttons have not been seen in a browser.
- No answer has made the round trip from a button to a CoScad run record.
- An answer carries no cause; CoScad records "not stated" for poor and failed.
- Anyone signed in can answer, as anyone signed in can cancel.
