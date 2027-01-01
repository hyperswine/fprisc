# Printer dashboard: estimated power usage

The print room page (`examples/printer-dashboard`, `examples/printers.fpr`) can show, beside each
printer, an estimate of the electricity it has used and what that cost. It is off until someone
turns it on under **Settings** in the page header. The setting is one for every viewer and the
host keeps it across restarts.

> Since 1 January 2027 a printer on an energy plug is measured instead of estimated: see
> [2027-01-01-TAPO-PLUG-IN-SOL.md](2027-01-01-TAPO-PLUG-IN-SOL.md). What follows still holds for
> every printer without a plug.

## How the figure is reckoned

Nothing is measured: the host has no power meter. `powerusage.fpr` looks at the register every
5 seconds and, for each printer that is connected and reports a job preparing or running, adds
the seconds since the last look times one average wattage for its model. A gap of more than
15 seconds between looks counts as 15, so a host that slept or was stopped does not count the
gap as printing.

| model text contains | watts |
|---|---|
| X2D | 250 |
| X1E | 185 |
| X1 (X1, X1C) | 105 |
| P1P | 110 |
| P1S | 105 |
| P2S | 200 |
| A1 mini | 80 |
| A1 | 95 |
| A2L | 145 |
| H3 | 240 |
| H2 | 200 |
| anything else | 100 |

These are the maker's "average power when printing PLA" figures (Bambu Lab wiki, "Printer and
AMS power parameters", read 26 December 2026). So the estimate is about right for PLA, too low
for PETG on a hot bed and well too low for ABS or PC (the X1C averages 150 W on ABS), and it
leaves out idle time (5 to 10 W a printer), the first heating peak and an AMS that is drying.

Cost uses 33.14 c/kWh: the Australian Energy Regulator's 2026-27 Default Market Offer flat rate
for homes on Sydney's Ausgrid network, from 1 July 2026, GST included. That is the cap on
standing offers, so a market plan is usually somewhat cheaper. The daily supply charge is left
out, because a printer does not change it. The price is one constant,
`priceHundredthsPerKwh` in `powerusage.fpr`.

## Files

Both are written beside the host's store, with `writeDurable`:

- `STORE.power.json`: `{"schema": 1, "since": TIME, "printers": [{"id", "print_s", "energy_ws"}]}`,
  written at most once a minute and only when a total moved. Energy is whole watt-seconds, so a
  later change to a wattage affects only seconds counted after it. A missing or malformed file
  starts the count again from zero; the page says since when the count runs.
- `STORE.settings.json`: `{"schema": 1, "show_power": true}`.

The register carries four public fields per printer (`power_ws`, `power_print_s`, `power_watts`,
`power_since`), so `/api/status` shows them too.

## Checks

`tests/printer_power.fpr`: only connected printers that are preparing or running count, the gap
cap, a clock that goes back, the wattage table, the three texts the page shows, and a round
trip through the totals file. The page was looked at on a demo host (setting on and off, the
card line, both files); a demo printer never prints, so a rising total was not seen on a live
printer.
