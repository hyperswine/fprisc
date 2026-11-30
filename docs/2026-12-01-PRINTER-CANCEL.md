# Printer dashboard: cancelling a print (1 December 2026)

The dashboard was read-only. The owner asked for a way to cancel a job from
it, after two prints ran out of filament and had to be stopped from a script.

## What it does

A card whose printer is connected and reports a job running, paused or
preparing shows "Cancel print…". Pressing it asks, in that tab only, "Stop
“JOB” on PRINTER? The print cannot be resumed afterwards." with "Yes, stop
the print" and "Keep printing". Confirming sends the printer its own stop
command. The card then shows what happened for two minutes ("Cancel sent to
the printer.", or why it was not sent).

It is the only command the host can send besides the status request. The
header badge now reads "MONITOR · CANCEL ONLY" and the footer says so.

## How it is built

- `examples/printers.fpr`: messages `CancelAsk`, `CancelConfirm`,
  `CancelDismiss`; the tab's session holds `cancelling`, the printer it has
  asked about. `cancellable` is the rule for when a job can be cancelled.
- `examples/printer-host.fpr`: on `CancelConfirm` from a signed-in session
  that had asked about the same printer, and only while that printer is
  still cancellable, it puts `Stop` in the registry and writes a dated line
  to stderr with the session number.
- `examples/printer-dashboard/registry.fpr`: `Stop`, `TakeStop`, `Outcome`.
  A request is held for 10 seconds (`stopWindowMs`); taking it clears it.
  One that is not taken in time is dropped, so a stop asked for while a
  printer was unreachable cannot land on a later job.
- `examples/printer-telemetry.fpr`: `cancel` publishes
  `{"print": {"sequence_id": "0", "command": "stop", "param": ""}}` on the
  printer's existing MQTT connection, and refuses when there is no connection
  or the printer's own last report shows no job.

The registry still never holds credentials; the collector that owns the
connection is the only thing that publishes.

## Who can cancel

Anyone signed in. The gateway already limits the live page to signed-in
sessions; there is no separate permission for cancelling.

## Checked

`tests/printer_cancel.fpr`: the request is taken once and only by its
printer; a request older than the window is dropped; asking marks one tab;
idle, disconnected, unknown and demo printers cannot be cancelled; the
confirmation names the job and printer; the collector sends nothing without
a connection; the stop message's fields. The host builds and serves in demo
mode. The telemetry and care tests still pass.

Not checked: the button in a browser, and a cancel reaching a real printer
through the host. The same stop message, sent from a script, stopped a P1S
and an X1C job earlier today.
