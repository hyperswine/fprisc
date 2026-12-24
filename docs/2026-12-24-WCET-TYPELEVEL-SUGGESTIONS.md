# WCET and type-level suggestions for fprisc

Kind: suggestions, no code changed. Written against fprisc `main` at
`3b9ebdbb` (24 December 2026, 1:22 PM AEDT), which was still `origin/main`
when this page was written. Nothing here is a decision. Each item is a place
where WCET bounds, type-level invariants (refined types) or function
preconditions could be applied, for Jack to accept, change or drop.

## 1. Method

- **Built:** `fpr` (reported as `fpr 0.25.0-dev`) from `3b9ebdbb` on x86-64 Linux.
- **Checked:** small probe programs with `fpr check`, which type-checks a
  program and reports its precondition results. The probes copy the shape of
  each site; they are not edits to the repository.
- **Bounded:** WCET probes with `fpr wcet --target-manifest=tests/wcet/manifests/rv32imac-54mhz.json`.
  The probe outputs quoted below were rerun for this page and match the survey.

Not checked:

- No probe was linked into an application or run on a board.
- Whether every caller of a suggested site passes a literal, a checked value
  or an unchecked value was not traced. A refined field turns an unproved
  argument into a compile-time error or a run-time check at the call, so the
  cost depends on the callers.
- Behaviour of `Sys.sleepUs` with a zero or negative argument was read in part
  only (see §2.3).

## 2. Shared limits

These apply to the suggestions here and in the matching pages for QOS and the
app repositories.

- **Refined types** (`Refine (x : Int | ...)`) may be a parameter's type, a
  result's type (then a postcondition) or a constructor field's type. A probe
  that put one inside `List (String, Qos)` was refused: "a refined type can
  only be a parameter's, a result's or a constructor field's type".
- **Record fields cannot be refined in 1.0.** A probe declaring
  `Rgba = Record { r : Byte8, ... }` was refused: "a record field cannot be
  refined in 1.0 ... use a constructor field instead".
- **Public API.** Changing the field types of a public constructor, or the
  signature of a public function, changes the API. Under the release rules a
  type change needs a version change, and callers that pass a plain `Int`
  computed at run time may then need a check or a proof.
- **WCET** (`fpr wcet`) bounds RV32 builtin-profile images only. Loops need a
  verified `measure`. A bound that depends on an argument is
  `conditional` unless the function's own precondition limits it. Code that
  allocates, and Sol bytecode, is not bounded.
- **Older compilers.** The probes used `3b9ebdbb`. A repository pinned to an
  older fprisc may not accept the same declarations; see each app's page.

## 3. Suggested sites

### 3.1 `std/view.fpr:300`, `Colour`

```
Colour = Type (Rgb Int Int Int | Rgba Int Int Int Int | RgbaPercent Int Int Int Int | Transparent | CurrentColour | ThemeColour ThemeToken).
```

- **Today:** the channels are plain `Int`. The ranges are checked only when
  the CSS is emitted, in `colourCss` (lines 720-722), which calls
  `error "View.Rgb: expected channels 0..255"` (and the matching messages for
  `Rgba` and `RgbaPercent`). A bad channel is found late, when the view is
  rendered, not where the colour is built.
- **Suggestion:** refined constructor fields, for example a `Byte8`
  (0..255) for each channel and an alpha of 0..100 for `RgbaPercent`.
- **Would catch:** an out-of-range channel where the colour is built.
- **Probes:** a copy of `Colour` with refined fields was accepted.
  `Rgb 300 0 0` was refused: "Rgb requires (c >= 0 and c <= 255, given 300)".
  `RgbaPercent 1 1 1 101` was refused: "RgbaPercent requires (c >= 0 and
  c <= 100, given 101)".
- **Caveats:** `Colour` is part of the public view API (it appears in
  `Foreground`, `Background`, borders and gradients), so changing its field
  types is an API change. Channels computed at run time, for example from a
  parsed string, would need a check before construction.

### 3.2 `std/mqtt.fpr:15-17`, `Packet`

```
Packet = Type (Connect String Bool Int | ConnectAuth String Bool Int Credentials | ConnAck Bool Int |
  Publish String String Int Int Bool Bool | PubAck Int |
  Subscribe Int (List (String, Int)) | SubAck Int (List Int) |
  Unsubscribe Int (List String) | UnsubAck Int | PingReq | PingResp | Disconnect).
```

- **Today:** QoS levels and packet identifiers are plain `Int`. They are
  checked by hand when encoding: `subscriptions` (lines 69-71) refuses a QoS
  outside 0..1, `identifier` (line 21) is `n > 0 and n <= 65535`, and the
  encoder (lines 89-91) checks `Publish` QoS and ids.
- **Suggestion:** refined constructor fields, QoS 0..1 and packet identifiers
  1..65535, where the field means one of those.
- **Would guarantee:** that a `Packet` built in code carries a valid QoS or id,
  instead of finding it at encode time.
- **Caveats:** `Subscribe` carries `List (String, Int)`, and a refined type
  cannot sit inside a list or tuple element (see §2), so the subscription QoS
  would stay checked by `subscriptions`. `Publish` uses id 0 when QoS is 0, so
  a 1..65535 field does not fit that id without a change of shape. `Packet` is
  public, so field type changes are API changes. Values decoded from the
  network still need the decoder's checks.

### 3.3 `std/live.fpr:147` and `:171`, `After` and `Every`

```
Cmd msg = Type (After Int msg | ...
Sub msg = Type (Every Int msg | SyncClientState Int msg).
```

- **Today:** the delay and period are plain `Int`. `After ms msg` sleeps
  `ms * 1000` microseconds (lines 847-848). `ticker` (lines 919-923) loops on
  `Sys.sleepUs (ms * 1000)`. No check of `ms` was found in `std/live.fpr`.
  QOS's hosted layer already bounds its helpers: `std/hosted.fpr:75-78` has
  `after : (ms : Int | ms >= 0) -> msg -> Cmd msg` and
  `every : (ms : Int | ms >= 1) -> msg -> Sub msg`.
- **Suggestion:** refined constructor fields, delay >= 0 and period >= 1, or
  bounded helper constructors like QOS's.
- **Would catch:** a zero or negative period, or a negative delay, passed
  to `Sys.sleepUs`. What that sleep then does was not checked.
- **Not checked:** what `Sys.sleepUs` does with 0 or a negative value was not
  run. `ms * 1000` for a negative `ms` is negative.
- **Caveats:** both constructors are public, so this is an API change. A
  period computed at run time would need a check first.

### 3.4 `std/color.fpr:17`, `Rgba` record

```
Rgba = Record { r : Int, g : Int, b : Int, a : Int }.
```

- **Today:** `clampByte` (line 19) clamps each channel to 0..255 silently in
  `rgba`. The header says every function is total.
- **Suggestion:** record fields cannot be refined in 1.0 (§2), so the option
  is a refined result on the extractors `red`, `green`, `blue` and `alpha`
  (lines 29-37), and on `blendChan` (line 56), stating that they return 0..255.
  Alternatively, make `Rgba` a constructor type, which the compiler's message
  suggests.
- **Would guarantee:** that users of an extracted channel see the 0..255 range
  in the type.
- **Probe:** with `Byte8` = 0..255, `clampByte : Int -> Byte8` was proved.
  `blendChan : Byte8 -> Byte8 -> Byte8 -> Byte8` kept 2 run-time checks
  ("blendChan -> ensures (result >= 0 and result <= 255)" and the call in
  `main`), so the prover did not show the blend stays in range.
- **Caveats:** refined results on public functions change their signatures.
  Run-time checks left in place cost time.

### 3.5 `examples/tangnano20k_servo.fpr:9`, `hold`

```
hold : (widths : List Int | measure widths) -> Unit .
hold widths = case widths of
    [] -> Unit
  | us :: rest -> case Pin.pulseUs us of
      Err why -> error why
```

- **Today:** `Pin.pulseUs` (`std/tangnano20k/pin76.fpr:17-18`) returns
  `Err` outside 1000..2000 microseconds, and `hold` turns that into `error`.
- **Suggestion:** a `require` on `us` in `hold`, or a check of each parsed
  width before it is put in the list. A `Pulse` refinement cannot be written
  as `List Pulse`, because a refined type cannot sit inside a list (§2).
- **Would catch:** a bad width before it reaches the pin. A `require` whose
  condition cannot be proved becomes a run-time check, and a condition that
  is provably false is refused at compile time.
- **Caveat:** the widths come from command-line arguments
  (`listMap parseInt given`, line 24), so a refinement needs a check where the
  arguments are parsed. The arguments would otherwise fail a run-time check
  or be refused only if they are literals.

### 3.6 `examples/tangnano20k_fact.fpr:36`, `fact`, for WCET

```
fact n acc = if n == 0 then acc else fact (n - 1) (acc * n).
```

- **Today:** the loop has no `measure`, so `fpr wcet` cannot bound it.
- **Suggestion:** add `measure n` to `fact`, and bound `n` to 0..12 on
  `fact` itself if a constant bound is wanted.
- **Probes (`fpr wcet`, copies of `fact`):**

| Probe | Result for `fact` |
|---|---|
| no measure | `UNBOUNDED`: "the loop ... in fpr_fn_fact has no verified measure" |
| `measure n` | `conditional <= 466 + 539*k cycles [if small-ints]`, `k = max(0, n)` |
| `n >= 0 and n <= 12 and measure n` | `conditional <= 5151 cycles [if small-ints]`, "loop: at most 12 turns" |
| wrapper `boundedFact` with `n >= 0 and n <= 12` calling `fact` with only `measure n` | `boundedFact` `UNBOUNDED`: "it calls fpr_fn_fact, whose bound depends on its argument" |

- **Lesson from the probes:** a precondition on a wrapper did not give the
  wrapper a constant bound. The bound has to sit on the measured function.
- **Caveats:** the bounds stay `conditional` on `small-ints`. The example is
  `profile builtin` and reads the UART directly; the probes used copies with
  only `fact`. The whole example failed `fpr wcet` with "profile builtin RV32:
  F64 and I64 require a 64-bit value ABI".

## 4. Sites that already use these features

- `std/math.fpr:44`: `NonZero = Refine (b : Int | b != 0).`, used by `mod`,
  `quot` and `rem` (lines 46, 53, 65).
- `std/geom.fpr:27`: `lerpInt` takes `(den : M.NonZero)`.
- `std/program.fpr:29-30`: `ExitCode = Refine (code : Int | code >= 0 and code <= 255).`.
- `std/browser.fpr:209`: `require (limit >= 1)`; lines 183 and 195 take
  `(limit : Int | limit >= 1)`.
- `std/std.fpr:39`: `backoffMs` with `base > 0`, `cap > 0`, `i >= 1`; line 42:
  `pow2` with `n >= 0`.
- `std/crypto.fpr:32`: `random` with `count >= 1 and count <= 4096`.
- `std/mqtt.fpr:115`: `decoder` with `packetLimit >= 1 and packetLimit <= 268435455`
  and `chunkLimit >= 1`.
- `std/transport.fpr:39` and `std/ownedtransport.fpr:9`: `open` with
  `chunk > 0`; `std/transport.fpr:187`: `resolverCreate` with `count >= 1`.
- `std/parse.fpr:205`: `hexN` with `n >= 0`. `std/txn.fpr:18`: `run` with `n > 0`.
- `std/tangnano20k/sd.fpr:37`: `octet` with `0 <= shift and shift < 32`.
- `examples/lib/pagination.fpr:20-21`: `PageSize` (size > 0) and `Count`
  (count >= 0).
- `examples/pos1_core.fpr:17`: `Qty` (0..999).
- `examples/printer-dashboard/resourcecore.fpr:5`: `Frame` (4..4194304).
- `examples/tangnano20k_motor.fpr:31`: `require (count >= 1 and onMs >= 1 and offMs >= 1)`.

## 5. WCET manifest note

The WCET manifests `tests/wcet/manifests/rv32imac-54mhz.json` and
`rv32imac-27mhz.json` name `"generated_by": "boards/tangnano20k/rv32imac/timing.fpr"`.
That file is not in hdl `main` at `427e09a`. It was removed from hdl `main`
by `09ec108` ("Keep Spectre-32 and Spectre-MPU as the Tang Nano systems and
archive the experiments") and is still on the branches `experiments` and
`ari/rv32imac-wcet-manifest`. The hdl `components/improved-rv32imac/README.md`
says "The baseline WCET manifest does not describe this core." So a bound
quoted for the improved core would not rest on these manifests.

## 6. Corrections to the survey notes

- The survey placed `fact` at `examples/tangnano20k_fact.fpr:55`. It is on
  line 36.
- The survey placed `sd.fpr`'s `octet` at line 36. Line 36 is the end of
  `response`; `octet` is on line 37.

## 7. Questions for Jack

1. Which of §3.1-§3.3, if any, are worth an API change before or after 1.0?
2. For `std/color`, is a refined result on the extractors useful, given that
   `blendChan` kept run-time checks in the probe?
3. Should `fact` get a `measure`, as an example of WCET on a board program?
