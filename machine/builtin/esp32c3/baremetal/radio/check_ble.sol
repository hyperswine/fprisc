# Verify C3 advertising and repeated controller restarts on a Mac.
#
#   fpr sol check_ble.sol PORT OBSERVER [--restarts N] [--seconds S]
#
# OBSERVER is the compiled CoreBluetooth observer (README.md). --restarts defaults
# to 3; --seconds (default 0) is the minimum BLE endurance time. check_coex and
# radio_ota `use` this file (advertising, observe, check).
CLI = use "../../../../../sol/lib/cli".
S = use "check_station".

uuid = "43AA9E7E-1EA0-4AB4-A7C2-1A280B18B13C".
advertising = S.pattern "FPR BLE ADVERTISING {uuid}".
stopped = S.pattern "FPR BLE STOPPED".
heap = S.pattern "FPR BLE HEAP live=(\\d+) peak=(\\d+)".
stats = S.pattern "FPR BLE STATS ms=(\\d+) live=(\\d+) peak=(\\d+)".
arenaBytes = 24 * 1024.
sampleSeconds = 60.

# One CoreBluetooth scan for the service UUID; answers how long it took (microseconds).
observe observer =
  started = S.nowUs Unit;
  case Proc.runNow (ProcessSpec [observer, uuid] "" [] "" 35000) of
      Ok (ProcessResult code out err) ->
        if code != 0 or not (String.contains "BLE PASS {uuid}" out) then Err "The Mac did not discover the C3 service UUID" else
        elapsed = S.nowUs Unit - started;
        _ = print (String.trim out);
        _ = print "Mac discovery took {S.seconds3 elapsed} s";
        Ok elapsed
    | Err e -> Err "The Mac did not discover the C3 service UUID ({e})".
observeOr port observer = case observe observer of Ok t -> (t, port) | Err e -> S.quitFail port e.

# ---- endurance -------------------------------------------------------------------------
Endurance = Record { first : Int, last : Int, live : Int, peak : Int, maxGap : Int, discoveries : List Int, span : Int }.
enduranceGo : unsafe String -> Int -> Endurance -> Serial -> (Endurance, Serial) .
enduranceGo observer seconds e port =
  p1 = S.sendText "S" port;
  (g, p2) = S.until S.onQuit stats 6 p1;
  now = S.groupInt 1 g; live = S.groupInt 2 g; peak = S.groupInt 3 g;
  if not (0 < live and live <= peak and peak <= arenaBytes) then S.quitFail p2 "Invalid BLE heap counters while advertising" else
  firstSample = e.first < 0;
  first = (if firstSample then now else e.first);
  if not firstSample and (live != e.live or peak != e.peak) then S.quitFail p2 "BLE heap occupancy changed during endurance" else
  gap = now - e.last;
  if not firstSample and not (0 < gap and gap <= (sampleSeconds + 5) * 1000) then S.quitFail p2 "Unexpected gap between BLE device samples: {gap} ms" else
  maxGap = (if not firstSample and gap > e.maxGap then gap else e.maxGap);
  sampleTime = S.nowUs Unit;
  (t, p3) = observeOr p2 observer;
  span = now - first;
  next = { first = first, last = now, live = live, peak = peak, maxGap = maxGap, discoveries = List.append e.discoveries [t], span = span };
  if span >= seconds * 1000 then (next, p3) else
  remaining = seconds * 1000 - span;
  wanted = (if sampleSeconds * 1000000 < remaining * 1000 + 50000 then sampleSeconds * 1000000 else remaining * 1000 + 50000);
  delay = wanted - (S.nowUs Unit - sampleTime);
  _ = (if delay > 0 then Sys.sleepUs delay else Unit);
  enduranceGo observer seconds next p3.
minOf xs = List.fold (fn a x -> if x < a then x else a) (xs ! 0) xs.
maxOf xs = List.fold (fn a x -> if x > a then x else a) (xs ! 0) xs.

endurance : unsafe String -> Int -> Serial -> Serial .
endurance observer seconds port =
  (e, p2) = enduranceGo observer seconds { first = 0 - 1, last = 0, live = 0, peak = 0, maxGap = 0, discoveries = [], span = 0 } port;
  _ = print ("BLE endurance PASS: {S.fixed 3 e.span} s device time, "
        + "{List.len e.discoveries} Mac discoveries, max sample gap {e.maxGap} ms, "
        + "discovery {S.seconds3 (minOf e.discoveries)}–{S.seconds3 (maxOf e.discoveries)} s, "
        + "live heap {e.live} bytes, peak {e.peak} bytes");
  p2.

# ---- restarts ------------------------------------------------------------------------------
restartGo : unsafe String -> (n : Int | measure n) -> Serial -> Serial .
restartGo observer n port | n <= 0 = port.
restartGo observer n port =
  p1 = S.sendText "B" port;
  (a, p2) = S.until S.onQuit stopped 15 p1;
  (h, p3) = S.until S.onQuit heap 5 p2;
  if S.groupInt 1 h != 0 or S.groupInt 2 h > arenaBytes then S.quitFail p3 "BLE heap occupancy changed after restart" else
  (b, p4) = S.until S.onQuit advertising 20 p3;
  (t, p5) = observeOr p4 observer;
  restartGo observer (n - 1) p5.

check : unsafe String -> String -> Int -> Int -> Unit .
check path observer restarts seconds =
  p0 = S.sendText "?" (S.openPort path);
  (a, p1) = S.until S.onClose (S.pattern "FPR C3 FLASH ble") 15 p0;
  (b, p2) = S.until S.onQuit advertising 20 p1;
  (t, p3) = observeOr p2 observer;
  p4 = (if seconds != 0 then endurance observer seconds p3 else p3);
  p5 = restartGo observer restarts p4;
  p6 = S.sendText "Q" p5;
  (c, p7) = S.until S.onClose stopped 15 p6;
  (h, p8) = S.until S.onClose heap 5 p7;
  live = S.groupInt 1 h; peak = S.groupInt 2 h;
  if live != 0 or peak > arenaBytes then S.closeFail p8 "BLE heap occupancy changed at shutdown" else
  (d, p9) = S.until S.onClose (S.pattern "FPR DONE") 5 p8;
  _ = Serial.close p9;
  print "BLE PASS: {restarts} restarts, {restarts + 1} Mac observations, peak {peak} bytes".

# ---- command line ----------------------------------------------------------------------------
usage = "usage: check_ble.sol [-h] [--restarts RESTARTS] [--seconds SECONDS] port observer".
help = "{usage}\n\nVerify C3 advertising and repeated controller restarts on a Mac.\n\npositional arguments:\n  port\n  observer\n\noptions:\n  -h, --help           show this help message and exit\n  --restarts RESTARTS\n  --seconds SECONDS    minimum BLE endurance time".
usageError message = S.die 2 "{usage}\ncheck_ble.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "restarts" "" CLI.One, CLI.Option "seconds" "" CLI.One].

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [path, observer] -> runChecks parsed path observer
    | [] -> usageError "the following arguments are required: port, observer"
    | [a] -> usageError "the following arguments are required: observer"
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 2 more)}".
runChecks : unsafe CLI.Parsed -> String -> String -> Unit .
runChecks parsed path observer =
  restarts = S.intOption usageError "restarts" 3 parsed;
  seconds = S.intOption usageError "seconds" 0 parsed;
  if restarts < 0 then usageError "--restarts must be nonnegative"
  else if seconds < 0 then usageError "--seconds must be nonnegative"
  else check path (S.resolvePath observer) restarts seconds.
>! entry Unit.
