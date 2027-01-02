# Reading a Tapo energy plug in Sol (1 January 2027)

The printer dashboard estimates each printer's power from a published average
([2026-12-26-PRINTER-POWER-USAGE.md](2026-12-26-PRINTER-POWER-USAGE.md)). The
owner put a Tapo P110 energy plug on the X2D and asked whether the dashboard
could read it. The plug's current firmware only speaks TPAP, and the one
client that worked was the Python binding of a Rust library. The owner asked
for the login to be ported to Sol first. This page records that port, and,
from the same day, how the dashboard came to use it (last section).

## What was added

| file | what it is |
|---|---|
| `examples/printer-dashboard/tapo.sol` | the login and the encrypted request, as a library |
| `examples/printer-dashboard/tapo-read.sol` | reads one plug and prints one line of JSON |
| `examples/printer-dashboard/tapo-check.sol` | 23 known answers the library must reproduce; listed in `tests/sol-checks.tsv` as `tapo-check` |

```
fpr sol examples/printer-dashboard/tapo-read.sol HOST [ENV_FILE]
{"watts":93,"today_wh":73,"month_wh":73}
```

`today_wh` and `month_wh` are the plug's own counters. Energy between two
reads is the difference of the counters, so a reader can poll once a minute
and still be exact; a counter that went down has restarted (midnight, or the
month's end).

## The login

TPAP is SPAKE2+ (RFC 9383) on P-256 with SHA-256, then AES-128-CCM. All of it
is in `tapo.sol`; the header there gives the three steps. What Sol already
had: SHA-256, base64, hex, bytes, exact integers of any size, HTTP. What the
file adds, each checked against a published answer:

| piece | checked against |
|---|---|
| SHA-1 (the plug wants the password as its SHA-1 in hex) | FIPS 180 examples |
| HMAC-SHA256, PBKDF2, HKDF | RFC 4231 case 1; the reference library's `w0`/`w1` and default-passcode values |
| P-256 points (Jacobian), SEC1 encoding | the generator is on the curve; order x generator is the identity |
| SPAKE2+ prover | RFC 9383's P-256 vector: share, both confirmations, shared key |
| AES-128, CCM | FIPS 197 C.1; the reference library's request body for a fixed key and sequence number |

The protocol was read from the `tapo` library (github.com/mihai-dinculescu/tapo,
`src/api/protocol/tpap_*.rs` at 6cb7313); its unit-test values are the source
of the TP-Link-specific answers.

## Measured

On the Mac mini, Sol 0.24.0, against the P110 on the X2D (it asks for 3000
PBKDF2 iterations and password transform 2):

- the first real login worked, and four reads in a row gave the same numbers
  as the Python reader run straight after (93 W, 73 Wh today, 73 Wh this month);
- one read, login included, takes 3.8 s of wall time and 1.8 s of CPU;
- `tapo-check.sol` takes 0.8 s.

## Limits and what is left

- **No random source in Sol.** `tapo-read.sol` runs `/usr/bin/od` on
  `/dev/urandom` for its 72 random bytes: Sol has no random call, and
  `Stream.openRead` takes regular files only. A `Random.bytes` primitive would
  remove the one process this needs.
- **Not constant-time.** Fine for a plug on the home LAN; do not reuse the
  P-256 or AES code where an attacker can time it.
- **Only what a P110 asked for.** Password transforms 2 (SHA-1) and 4 (plain)
  are handled; 5 (sha256-crypt, seen on cameras), TLS and the setup-mode
  default passcode are not.
- **A plug locks after failed logins.** Run `tapo-check.sol` before a first
  login from a new machine. A wrong password was not tried against the plug.
- **One login per read.** `T.request` hands back the session for a next
  request, but `tapo-read.sol` logs in each time. How long a session lives
  was not measured.
- Defining a top-level `str` in a Sol library broke `std/string` under Sol
  0.24.0 (it shadowed the built-in for the library's imports); the helper is
  named `utf8` for that reason.

## The dashboard reads it (same day)

The owner then asked for the dashboard to be wired to the plug.

| piece | what it does |
|---|---|
| `examples/printer-dashboard/tapo-meter.sol` | one pass: reads every plug of a small configuration and writes `STORE.meters.json` |
| `deploy/printer-dashboard/tapo-meter/` | the launchd timer that runs it every 60 s on the mini, and its notes |
| `examples/printer-dashboard/powerusage.fpr` | adds up the differences of a plug's month counter in place of the estimate |
| `examples/printers.fpr` | "Power 93 W now · ..." for a measured printer, "Power est. ..." for the rest |

Decisions, and why:

- **A separate process reads the plug.** A login is seconds of arithmetic and
  a plug may not answer; neither may hold up the host. The host only reads a
  small file on each look.
- **Counter differences, not watts times time.** The plug integrates its own
  power, so a reading once a minute loses nothing in between, and a reader that
  was down for an hour loses nothing either: the next difference covers it.
  The counter is whole watt-hours, so a total moves in 1 Wh steps.
- **The month counter.** It restarts once a month instead of once a day. A
  counter that went down is read as restarted: its value is what the plug
  delivered since. Energy between the last reading before a restart and the
  restart itself is lost (at most a minute's worth while the timer runs).
- **One bound, from the socket.** A reading may not add more than 2400 W
  (10 A at 240 V, the outlet's and the plug's rating) for the time since the
  last one, plus the counter's 1 Wh step. A bigger jump is a replaced or reset
  plug and only moves the baseline.
- **A silent meter is waited for, for a day.** While it is silent the printer's
  total stands still rather than mixing in an estimate that the next
  difference would then count twice. After 24 hours the printer is estimated
  again and the next reading starts a new baseline.
- **Measured means everything the plug delivered**: idle time, heating and an
  AMS drying. The X2D idles near 93 W, about 2.2 kWh a day, which the estimate
  (250 W while printing only) never counted. The total on the page is the old
  estimate up to the moment of the first reading plus measurements after it;
  the tooltip says so.
- **The plug is found by its name.** The configuration names the subnet and
  the plug's name in the Tapo app; the address it was found at is remembered,
  and all 254 addresses are asked again (at most every 15 minutes) when it
  stops answering or answers as another device. A first search took 1 min 54 s;
  a pass at a remembered address takes about 4 s.
- **`TAPO_TRANSPORT=curl`.** Under launchd on macOS, Sol's own HTTP client was
  refused the local network ("couldn't connect", the same call worked over
  ssh). With this variable `tapo.sol` sends each request through
  `/usr/bin/curl`, body and answer as hex on pipes.

Checked: `tests/printer_power.fpr` (first reading, repeat, difference, restart,
impossible jump, future reading, the day of waiting, the file round trip); a
demo host fed two readings 3 Wh apart wrote `energy_ws` 10800 and showed
"Power 91 W now"; on the mini the timer's passes read the real plug and the
deployed host took the readings.

Not done: nothing rotates the timer's log; only the X2D has a plug; the
Settings total still adds measured and estimated printers into one figure.
