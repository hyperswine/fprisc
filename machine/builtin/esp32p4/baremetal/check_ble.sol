# Verify the bare-metal P4's ESP32-C6-backed BLE service from macOS. The Sol
# port of check_ble.py.
#
#   fpr sol machine/builtin/esp32p4/baremetal/check_ble.sol PORT IMAGE OBSERVER [--restarts N] [--seconds S]
#
# esptool RAM-loads IMAGE as check.sol does; OBSERVER is the compiled
# CoreBluetooth observer (README.md). --restarts (default 3) stop/start cycles
# follow the first discovery and silence; --seconds (default 0) is the minimum
# endurance time, sampled once a minute. The end is a hard reset through RTS
# (serial_lines.c; see check.sol). Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.
C = use "check".
CLI = use "../../../../sol/lib/cli".

uuid = "ACAF3791-694C-4F66-AC82-12C4D04D35D9".
sampleSeconds = 60.

# The lines the firmware prints, matched whole as the Python's re.fullmatch.
Pat = Type (Exact String | Stats).
advertising = Exact "FPR P4 BLE ADVERTISING".
stopped = Exact "FPR P4 BLE STOPPED".
recovered = Exact "FPR P4 BLE RECOVERED".
finished = Exact "FPR DONE".
shown pat = case pat of
    Exact text -> C.reprBytes (C.bytesOf text)
  | Stats -> "b'FPR P4 BLE STATS ms=([0-9a-f]\{8}) live=([0-9a-f]\{8}) peak=([0-9a-f]\{8})'".
# the groups of a whole-line match
statsPrefix = "FPR P4 BLE STATS ms=".
statsFields line = if String.len line != 56 or String.sub line 0 20 != statsPrefix
    or String.sub line 28 6 != " live=" or String.sub line 42 6 != " peak=" then None
  else case (C.hexField 8 (String.sub line 20 8), C.hexField 8 (String.sub line 34 8), C.hexField 8 (String.sub line 48 8)) of
    (Some ms, Some live, Some peak) -> Some [ms, live, peak]
  | _ -> None.
matches pat line = case pat of
    Exact text -> if line == text then Some [] else None
  | Stats -> statsFields line.

# ---- the console -----------------------------------------------------------------
fail board s message = C.closeFail board s message.
sendText board text s = (w, s2) = Serial.write (C.bytesOf text) s;
  case w of Ok u -> s2 | Err why -> fail board s2 "serial port: {why}".

# Print each line until one matches; a failed program or the timeout ends the check.
untilGo board pat deadline s =
  remaining = (deadline - C.nowUs Unit) / 1000;
  if remaining <= 0 then fail board s "Missing serial line matching {shown pat}" else
  (r, s2) = Serial.expect "\n" remaining s;
  case r of
    Err why -> if String.contains "timed out" why then fail board s2 "Missing serial line matching {shown pat}"
      else fail board s2 "serial port: {why}"
  | Ok bytes ->
      line = Utf8.decodeReplace (C.sliceB 0 (Bytes.len bytes - 1) bytes);
      _ = print line;
      case matches pat line of
        Some groups -> (groups, s2)
      | None -> if String.contains "P4 Builtin main failed" line then fail board s2 "The P4 BLE program failed"
          else untilGo board pat deadline s2.
until board pat s = untilGo board pat (C.nowUs Unit + 12000000) s.
command board key pat s = until board pat (sendText board key s).

# One CoreBluetooth scan; answers how long it took (microseconds).
observe board observer advertising s =
  start = C.nowUs Unit;
  (code, out, s1) = (case Proc.runNow (ProcessSpec [observer, uuid] "" [] "" 35000) of
      Ok (ProcessResult c o e) -> (c, o, s)
    | Err why -> fail board s "{observer}: {why}");
  _ = print (String.trim out);
  s2 = (if not (String.contains "Bluetooth ready." out) then fail board s1 "The Mac did not start a Bluetooth scan"
    else if advertising then
      (if code != 0 or not (String.contains "BLE PASS {uuid}" out) then fail board s1 "The Mac did not discover the P4 BLE service" else s1)
    else if code != 1 or not (String.contains "No matching BLE advertisement" out) then
      fail board s1 "Expected a complete scan with no P4 BLE advertisements"
    else s1);
  (C.nowUs Unit - start, s2).

# ---- endurance -------------------------------------------------------------------
Sample = Record { first : Int, last : Int, live : Int, peak : Int, discoveries : Int, span : Int }.
enduranceGo board observer seconds started e s =
  (g, s1) = command board "S" Stats s;
  now = g ! 0; live = g ! 1; peak = g ! 2;
  firstSample = e.first < 0;
  first = (if firstSample then now else e.first);
  (live0, peak0) = (if firstSample then (live, peak) else (e.live, e.peak));
  s2 = (if not (0 <= live and live <= peak and peak <= 8192) or live != live0 or peak != peak0 then
          fail board s1 "Builtin heap changed during BLE endurance" else s1);
  s3 = (if not firstSample and not (0 < now - e.last and now - e.last <= (sampleSeconds + 10) * 1000) then
          fail board s2 "Unexpected gap in device samples" else s2);
  sampleStart = C.nowUs Unit;
  (t, s4) = observe board observer True s3;
  span = now - first;
  next = { first = first, last = now, live = live0, peak = peak0, discoveries = e.discoveries + 1, span = span };
  if span >= seconds * 1000 and C.nowUs Unit - started >= seconds * 1000000 then (next, s4) else
  # min(SAMPLE_SECONDS, max(1, seconds - span + 0.1)), less the time this sample took
  interval = Numeric.min (sampleSeconds * 1000000) (Numeric.max 1000000 (seconds * 1000000 - span * 1000 + 100000));
  delay = interval - (C.nowUs Unit - sampleStart);
  _ = (if delay > 0 then Sys.sleepUs delay else Unit);
  enduranceGo board observer seconds started next s4.

endurance board observer seconds s =
  (e, s2) = enduranceGo board observer seconds (C.nowUs Unit) { first = 0 - 1, last = 0, live = 0, peak = 0, discoveries = 0, span = 0 } s;
  _ = print "BLE endurance PASS {C.seconds3 e.span} s, {e.discoveries} Mac discoveries, live heap {e.live} bytes, peak {e.peak} bytes";
  s2.

# ---- the check ---------------------------------------------------------------------
restartGo board observer n s = if n <= 0 then s else
  (a, s1) = command board "A" advertising s;
  (t, s2) = observe board observer True s1;
  (b, s3) = command board "X" stopped s2;
  restartGo board observer (n - 1) s3.

check path image observer restarts seconds =
  board = { path = path, tool = C.linesTool (C.findRoot Unit) };
  _ = (case C.esptoolRun (C.esptoolArgv path "default_reset" "no_reset" ["--no-stub", "load_ram", image]) of
      Ok u -> Unit
    | Err why -> C.resetFail board why);
  s0 = (case Serial.open path 115200 of Ok p -> p | Err why -> C.resetFail board why);
  s1 = (case C.lines board.tool path C.idleSteps of Ok u -> s0 | Err why -> fail board s0 why);
  s2 = sendText board "?" s1;
  (a1, s3) = command board "A" advertising s2;
  (t1, s4) = observe board observer True s3;
  (x1, s5) = command board "X" stopped s4;
  (t2, s6) = observe board observer False s5;
  s7 = restartGo board observer restarts s6;
  (a2, s8) = command board "A" advertising s7;
  (r1, s9) = command board "R" recovered s8;
  (t3, s10) = observe board observer True s9;
  s11 = (if seconds != 0 then endurance board observer seconds s10 else s10);
  (q1, s12) = command board "Q" stopped s11;
  (d1, s13) = until board finished s12;
  _ = print "BLE PASS, {restarts} stop/start cycles and companion reset recovery";
  reset = C.hardReset board.tool path;
  _ = Serial.close s13;
  case reset of Ok u -> Unit | Err why -> C.die 1 why.

# ---- command line ------------------------------------------------------------------
usage = "usage: check_ble.sol [-h] [--restarts RESTARTS] [--seconds SECONDS] port image observer".
help = "{usage}\n\nVerify the bare-metal P4's ESP32-C6-backed BLE service from macOS.\n\npositional arguments:\n  port\n  image\n  observer\n\noptions:\n  -h, --help           show this help message and exit\n  --restarts RESTARTS\n  --seconds SECONDS".
usageError message = C.usageFail usage "check_ble.sol" message.
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "restarts" "" CLI.One, CLI.Option "seconds" "" CLI.One].
# an argparse type=int option
intOption name fallback parsed = text = CLI.valueOr "" name parsed;
  if text == "" then fallback else case Try.parseInt (String.trim text) of
      Ok n -> n
    | Err e -> usageError "argument --{name}: invalid int value: '{text}'".
# Path.resolve(): the real path when it exists, else the absolute spelling
resolvePath path = case Proc.runNow (ProcessSpec ["realpath", path] "" [] "" 0) of
    Ok (ProcessResult 0 out err) -> String.trim out
  | _ -> C.absolute path.

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [path, image, observer] ->
        restarts = intOption "restarts" 3 parsed;
        seconds = intOption "seconds" 0 parsed;
        if restarts < 0 or seconds < 0 then usageError "restarts and seconds must be nonnegative"
        else check path image (resolvePath observer) restarts seconds
    | [] -> usageError "the following arguments are required: port, image, observer"
    | [a] -> usageError "the following arguments are required: image, observer"
    | [a, b] -> usageError "the following arguments are required: observer"
    | more -> usageError "unrecognized arguments: {strJoin " " (List.drop 3 more)}".

>! entry Unit.
