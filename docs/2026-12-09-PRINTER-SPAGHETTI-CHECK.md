# Printer dashboard: DETECT SPAGHETTI (2026-12-09)

Each printer card has a **DETECT SPAGHETTI** button. Pressing it asks the host to take one
picture from that printer's camera and have a failure detector judge it. The answer is one line
under the button, shown to every signed-in viewer, with its age.

## How it works

1. The button sends `Detect id` (examples/printers.fpr). The host's `update` puts
   `Registry.Check id` for a signed-in session (not in demo mode).
2. `printer-dashboard/printcheck.fpr` runs one actor that takes waiting requests
   (`Registry.takeCheck`, dropped after 10 s if not taken; a printer already being checked ignores
   a second press) and sends `GET <detector>/check/<id>` with three headers naming the host's own
   loopback camera listener for that printer: `x-camera-port`, `x-camera-gate`, `x-camera-mode`
   (`h264` or `mjpeg`).
3. The detector reads one picture from that listener, as the gateway does for a viewer (JPEG part,
   or H.264 records from a keyframe decoded with FFmpeg), judges it and answers JSON. The host uses
   only its `text` field (at most 200 characters) and stores it with `Registry.Checked`.
4. The registry publishes `check_note`, `check_at` and `check_busy` per printer.

The camera is started for the check and stopped after it when nobody is watching.

## The detector

Not part of this repository. It is Obico's (The Spaghetti Detective's) open failure-detection
model, AGPL-3.0, behind a small Flask wrapper, running on the same machine as the host:
`--print-check=http://127.0.0.1:PORT` (default `http://127.0.0.1:6740`; `--print-check=off` for
none). Only a loopback address is accepted, because the request carries a camera gate. The
detector cannot reach the printers itself: on macOS a background agent is refused the local
network, which is why the host hands over its own stream.

The verdict wording is the detector's: "Looks right", "Possible spaghetti" (strongest box from
0.25) or "Spaghetti likely" (from 0.50). Those cut-offs were chosen here, not by Obico.

## Checked

- Built from main with this change; local run against the real X1C (H.264) and P1S (JPEG) with a
  local detector: both buttons answered "Looks right: no failure found" in a browser, and the
  decoded X1C picture was a correct frame of the running print.
- The detector marks Obico's own spaghetti example pictures (23 of 30 with at least one box).

## Not known

- How it behaves on a real failure on these printers; no failed print has been checked.
- Failures that are not stringy (a part knocked loose, a nozzle blob): the model has one class.
- A1 and X2D through the host were not in the local run (same two code paths as P1S and X1C).

## Also in this change

`PT.scan` gained a remaining-length argument earlier; three callers in `care.fpr` and
`authservice.fpr` still passed the old arguments, so `examples/printer-host.fpr` did not build
from main. They now pass `(strlen raw)`.

The detector's wrapper, its launchd file and its README are kept in `deploy/printer-dashboard/print-detect/`.

**Later the same day:** the wrapper's two Python files (`serve.py`, `frames.py`) left this repository, whose tree is Sol-only (`tools/sol-only-check.sol` turned CI red on them). They live where they run, `/Users/jq/obico-ml` on the mini, now a local git repository; the launchd file and the README stay in `deploy/printer-dashboard/print-detect/`. The copy first committed here is in `9e252fd1`.

## Card layout (same day, release `card-panes-20261209T155237`)

Each card's controls are now real buttons in one row (Details, Detect spaghetti, Care & print log,
and Cancel print… in red while a job runs); answers and notes are status lines under the row.
Details open in their own pane, grouped (temperatures and fans, filament, printer reports,
camera). The camera has its own pane that is always there and black until **WATCH** is pressed;
**UNWATCH**, in the same bottom-right corner, stops the stream and the pane goes back to black
(the H.264 player now clears its canvas when switched off). Watching no longer needs the details
open. Checked in a browser at 1280 and 390 px wide against the real X1C and P1S.
`tests/check_printer_styles.cjs` is updated for the new markup (real buttons, separate panes,
WATCH/UNWATCH, details leaving the stream alone) and passes. It also showed the page header
overflowing a 320 px screen by 6 px, which was there before this change; the header badges now wrap.

## Equal-height cards, popups and the care log (same day, release `equal-cards-20261209T160759`)

Every card now reserves the same lines whatever its printer is doing, so cards in a row are one
height: the job name, a one-line fault summary and one status line (the newest of the cancel
answer and the spaghetti check) are each cut with an ellipsis, with the full text as the tooltip;
all four buttons are always there (Cancel print… is dimmed when nothing can be cancelled).
Anything longer is a popup: **Details**, the cancel question, and **notifications**, opened by a
bell in the card head whose count is faults + a paused or failed print + maintenance due + open
issues. The maintenance banners above the cards are gone from view (kept in the page for the
browser-reminder script); what is due is listed under the bell.

Care & print log: the printer chooser and every control are real buttons; **Observations** has its
own pane with a text box, **Record observation now** (new care action `observe`: a history entry
of kind "Observation", stamped by the server with the current time, shown in UTC) and the latest
ten; the tabs sit in a second pane.

Checked: three real printers in a browser at 1280 and 390 px (equal heights, each popup, one
observation recorded); `tests/check_printer_styles.cjs` updated and passing.
Not run: `check_printer_care_program.cjs` and `check_printer_public_browser.cjs` (they need a
running host and arguments).

## The printers' own detection on the cards (2026-12-09, evening)

The X1C and X2D run their own camera checks and say so in the `xcam` block of their status report
(`spaghetti_detector`, `print_halt`, `halt_print_sensitivity`, `first_layer_inspector`,
`buildplate_marker_detector`, `printing_monitor`). The P1S and A1 send no such block.

- `printertelemetry.fpr` keeps those six values only (booleans, and a sensitivity of low, medium or
  high; anything else in the block is dropped) and the snapshot carries `detect` (one line, such as
  "On · pauses the print · sensitivity high"), `detect_reported`, `detect_on`, `detect_halts`,
  `detect_first_layer`, `detect_plate`, `detect_monitor` and `detect_paused`.
- `detect_paused` is true when the print is paused and a fault code comes from module 0C, the
  printers' camera module: a print error whose top byte is 0C, or an HMS entry whose attribute's top
  byte is 0C.
- On the card: the status line reads "Printer's own detection: …" until a manual check has been
  made, and says so when a printer has none of its own. A camera-check pause changes the alert line
  and the notifications popup to "Paused by the printer's own camera check". The details popup lists
  spaghetti detection, first-layer inspection and the build-plate check in its Camera group, and the
  notifications popup repeats the spaghetti line.

Read from the printers on the day: X1C on, pauses, sensitivity high; X2D on, pauses, sensitivity
medium.

### Checked

- `tests/std/printertelemetry.fpr`: settings reported, unknown keys dropped, a later partial report
  changes one switch, a printer without the block, and the four pause cases (camera print error,
  camera HMS entry, a runout pause, a camera alert with no pause).
- `tests/check_printer_styles.cjs` passes.
- Deployed to the mini as `own-detection-20261209T213715` (rollback copy of the same name); the
  host restarted, holds its printer connections, and the public page answers 200.

### Not known

- A real detection pause has not been seen on these printers. That module 0C is the camera module
  is from Bambu's code tables as remembered, not from an observed pause, and which 0C code means
  spaghetti is not known; the card therefore says "camera check", not "spaghetti".
- The signed-in page was not looked at after this deploy.

### Defect found on the way

Adding a seventh `group` to the details popup's list made the test server stop with
`layout check: the layout table has no entry for this constructor` as soon as the popup was opened
(seen under `tests/check_printer_styles.cjs`; six groups with more rows work). Not investigated. The
rows were put in the existing Camera group instead.
