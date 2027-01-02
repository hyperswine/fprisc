# Printer power meters

Intent: the dashboard host measures a printer's electricity when the printer
is on a Tapo P110 energy plug, and estimates it otherwise
(`examples/printer-dashboard/powerusage.fpr`). This timer is what reads the
plugs. Installed on the mini on 2027-01-01.

Every 60 seconds launchd runs `tapo-meter.sol` (one pass, then it exits). It
logs in to each configured plug over the LAN, reads its draw and energy
counters, and writes `native-view.kvlog.meters.json` beside the host's store.
The host reads that file on every look. Nothing goes to TP-Link's cloud.

## Installed

- Scripts: `/Users/jq/printer-host/ops/tapo/` (`tapo.sol`, `tapo-meter.sol`,
  `tapo-check.sol`, copied from `examples/printer-dashboard/`). They run under
  the installed Sol 0.24.0, whose own `std` they use; there is no `std` folder
  beside them on purpose.
- Agent: `~/Library/LaunchAgents/cloud.cswine.tapo-meter.plist`
- Configuration: `~/.config/tapo-meters.json` (mode 600; it names the home
  subnet, so it is not in this repository). The header of `tapo-meter.sol`
  gives its fields. The found-address file sits beside it.
- Password: the `TAPO_PASSWORD` line of `~/.config/tapo.env` (mode 600). It is
  used for the login proof and is never sent or logged.
- Log: `/Users/jq/printer-host/logs/tapo-meter.log`, one line a plug a pass,
  about 60 KB a day. Nothing rotates it.

## Commands

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/cloud.cswine.tapo-meter.plist   # start
launchctl bootout gui/$(id -u)/cloud.cswine.tapo-meter                                  # stop
tail -3 ~/printer-host/logs/tapo-meter.log
~/.fpr/0.24.0/bin/sol ~/printer-host/ops/tapo/tapo-check.sol                            # after copying new scripts
```

To add a printer's plug: name the plug in the Tapo app, add
`{"id": PRINTER_ID, "name": PLUG_NAME}` to `meters` in the configuration. The
next pass searches the subnet for it (up to two minutes, once).

## Limits

- The agent sets `TAPO_TRANSPORT=curl`: the scripts then talk to the plug
  through `/usr/bin/curl`. Without it the first pass under launchd failed with
  "couldn't connect" although the same command worked over ssh: macOS Local
  Network privacy lets a launchd job reach the LAN only through Apple's own
  programs.

- A pass logs in afresh each time: about 4 seconds a plug.
- A plug that is lost is searched for at most every `rescan_s` seconds
  (900 by default), because a search asks all 254 addresses.
- If the agent stops, the host keeps the printer's total waiting for a day
  and then goes back to the estimate; see `meterHoldS` in `powerusage.fpr`.
