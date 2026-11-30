# Printer dashboard: the after-print cool-down is shown (30 November 2026)

Jobs sent by coscad's `models/print.sol --cooldown=N` end with the fans at full
speed for N minutes before the printer reports FINISH. During that time the
printer still says RUNNING on its last layer, so the dashboard card looked
like a print that had stalled at the end.

## What the printers report

A full status from each of the four printers (X2D, X1C, P1S, A1) on
30 November carried the same three fan fields, each a level 0 to 15 sent as
text: `cooling_fan_speed` (part cooling), `big_fan1_speed` (auxiliary) and
`big_fan2_speed` (chamber). The X2D also has a `device.airduct` block; it is
not used. No printer reports how much of a G-code wait (`M400 S...`) is left.

## What changed

`examples/printer-dashboard/printertelemetry.fpr` (and its `std/` copy):

- keeps the three fan levels (anything that is not a number 0 to 15 is dropped);
- calls the printer *cooling down* when the state is RUNNING, the layer is the
  last one, the nozzle target is 0 and at least one of the fans is turning.
  A print's own last layer does not match, because its nozzle target is set;
- remembers the monotonic time cooling was first seen (`cooling` in the
  state, 0 otherwise);
- reads the planned minutes from a `-coolN-` part of the job name, which
  `print.sol send` now writes when the job was sliced with a cool-down;
- publishes `cooling`, `cooling_text` and `fans` in the snapshot.

`examples/printers.fpr` shows "COOLING DOWN" with "About 13 of 20 min of
cooling left" in place of the state and time remaining, and a Fans row in the
details ("Part 0% · Aux 100% · Chamber 100%").

## Limits

- The countdown runs from when the host first saw the cool-down. A host
  restart during a cool-down starts it again from the planned minutes.
- A job whose name has no `-coolN-` part counts up ("Cooling for 6 min, fans
  on"). Jobs sent before this change have no such part.
- The printer's own short end-of-print fan run also matches, so a job without
  an added cool-down can show "COOLING DOWN" briefly.

## Checked

`tests/std/printertelemetry.fpr` covers: last layer with the nozzle on is not
cooling; nozzle off with fans on is, timed from first sight; the countdown and
its overrun text; count-up without a name; FINISH and stopped fans end it;
name parsing; fan level bounds. The printer host builds. Not checked: a real
cool-down on a printer, and the card in a browser.
