# Printer dashboard: history of prints, a queue with intent, spools and alerts (24 December 2026)

The dashboard gains three sections under the printer cards, fed by one new module,
`examples/printer-dashboard/jobbook.fpr` ("the book"). It follows the filament ledger and the job
checks: small files beside the host's store, written on one side and read on the other.

## What is shown

- **Queue**: jobs that are sliced and wait for a bed, each with its bed preview, hours, grams,
  material and the reason it waits ("after the main bed finishes"). Each has a **Bed is clear,
  send…** button, live while its printer is connected and reports no job running.
- **Spools and alerts**, one tile a printer: what is loaded, the filament left, what the queued
  jobs need from each spool (with a warning when a spool runs short), and the alerts that sends go
  past, each marked active or not.
- **History**: the 40 newest jobs the printers reported as ended, from any tool: name, printer,
  FINISHED or FAILED, when, the layer reached, and for jobs sent with cofab the bed preview, hours,
  grams and material, and the owner's answer to how it came out.

## History comes from the printers

The host writes `STORE.history.jsonl` itself, from the public telemetry it already holds, so a
job sent from Bambu Studio or a phone is in it too. A line is written once: when a printer that
was seen running a job reports it `FINISH` or `FAILED`, or when a printer first reports an ended
job whose name is not the last one written for it (a job that ended while the host was down; such
a line has no start time). The same name run again is a second job. An offline printer's retained
values write nothing. On the first start with no history file, each printer's last ended job is
written once, with the time the host saw it as its end.

## The files

| file (beside the store) | written by | read by |
|---|---|---|
| `STORE.history.jsonl` | the host, one line per ended job | the host at start (last 400 lines) |
| `STORE.releases.jsonl` | the host, one line per confirmed press | cofab `queue run` |
| `STORE.jobs.json` | cofab at each send | the host, every 6 s |
| `STORE.queue.json` | cofab `queue add`, `drop`, `push`, and each send | the host, every 6 s |
| `STORE.outcomes.jsonl` | the host (job checks) | the host, for the history |
| `STORE.jobs/NAME.png` | cofab: the preview inside the sliced package | the gateway |

Every read is bounded (256 KiB a file, 2048 bytes a history line, bounded counts and text
lengths); a missing, oversized or malformed file changes nothing that is shown. The formats are
at the top of `jobbook.fpr`.

`/job/NAME.png` is a new gateway route for signed-in viewers only. NAME may hold letters, digits,
dot, dash and underscore, at most 160 characters, no leading dot and no "..". The file must be a
PNG of at most 1 MiB; anything else is 404.

## A press starts nothing by itself

"Bed is clear, send…" takes two presses in the same tab: ask, then confirm in a popup that names
the job and the printer. The confirmation is refused unless the job is still queued and its
printer is connected with no job running. It appends one line to `STORE.releases.jsonl` with the
queue id, printer, job, time and session number. That line is a statement, not a command to a
printer: the host still sends nothing but a cancel. cofab reads the line on the workshop machine
(`cofab queue run`) and runs its own send, with every check a send always makes; a press older
than 15 minutes, made before the job was queued, or already tried, is ignored there. The badge now
reads "MONITOR · CANCEL · RELEASE QUEUED".

As with cancelling and answering "how did it come out", anyone signed in can press.

## Code

- `examples/printer-dashboard/jobbook.fpr`: `observe` and `look` (when a history line is written),
  `assemble` (what the page is given), `watch` (the actor), `release`, `picture`, `demo`.
- `examples/printer-dashboard/registry.fpr`: the `Book` command; the snapshot carries `book`.
- `examples/printer-dashboard/gateway.fpr`: the `/job/NAME.png` route (`cfg.picture`).
- `examples/printers.fpr`: `ReleaseAsk`, `ReleaseConfirm`, `ReleaseDismiss`; the three sections.
- `examples/printer-dashboard/presentation.fpr`: `section`, `tiles`, `tile`, `thumb`, `noThumb`.
- `examples/printer-host.fpr`: starts the book, `confirmRelease`, the picture source.
- cofab (its own repository): `lib/book.sol`, `cofab queue ...`.

## Checked

- `tests/printer_jobbook.fpr` passes: the once-only history rules above; object lines only; the
  starting memory; history joined with cofab's facts and the newest answer; a queue entry with no
  id dropped; a press joined by id; names that may and may not be a path; the release line; no
  picture for an unsafe name or a missing file.
- `tests/printer_jobchecks.fpr`, `tests/printer_filament.fpr`, `tests/printer_care.fpr` still pass;
  `fpr check` passes for `examples/printer-host.fpr` and `examples/printers.fpr`.
- A demo host built with the documented command, signed in with a throwaway key: the three
  sections render in a browser; `/job/NAME.png` returns a real bed preview byte for byte, 404 for a
  file that is not a PNG and for a name with "..", and 401 signed out; the queued job shows its
  picture; the button opens the popup and the confirmation shows the host's answer (in a demo:
  nothing is written).

## Deployed

On the mini as release `job-book-20261224T234649` (rollback copy of the same name), 24 December, built from this
branch with the state-dump commit 7ad5d63f of `actor-state-dump` applied on top, as the release
before it had. After the restart `/health` answered, the public page returned 200 and
`/api/status` 401 signed out, and the host logged "history starts with 0 jobs" and then wrote the
last ended job of three printers (A1, P1S, X1C) with the restart time as their end. cofab's queue
file and one bed preview were already beside the store.

## Not known / not done

- The new sections have not been seen signed in on the live site.
- No press has made the round trip from the button to a cofab send.
- The narrow (phone) layout was not looked at; `tests/check_printer_styles.cjs` was not run.
- The history has no page beyond the newest 40, and an answer cannot be given from a history tile.
- A job's model and G-code are not kept, so there is no model viewer or layer view yet.
