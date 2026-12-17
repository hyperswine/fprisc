# Verify concurrent C3 BLE advertisements, Wi-Fi echo and runtime counters on a Mac.
#
#   fpr sol check_coex.sol PORT SSID ADDRESS OBSERVER [--open] [--reconnect] [--seconds S]
#
# OBSERVER is the compiled Mac BLE observer; --seconds (default 1800) is the minimum
# coexistence test duration. The WPA2 passphrase comes from C3_TEST_AP_PASSPHRASE
# unless --open is given (check_station.sol). radio_ota `use`s `check`.
CLI = use "../../../../../sol/lib/cli".
S = use "check_station".
BLE = use "check_ble".

stats = S.pattern "FPR COEX ms=(\\d+) heap=(\\d+) peak=(\\d+) rx-drop=(\\d+) tx-error=(\\d+)".
arenaBytes = 65536.

# ---- the counters every console line updates ------------------------------------------
# lastMs is -1 when no sample is pending (Python's None)
Metrics = Record { lastMs : Int, maxGap : Int, samples : Int, peak : Int, minLive : Int, maxLive : Int,
            dropped : Int, txErrors : Int, echo : Int, linkEnds : Int }.
metrics0 = { lastMs = 0 - 1, maxGap = 0, samples = 0, peak = 0, minLive = arenaBytes, maxLive = 0,
             dropped = 0, txErrors = 0, echo = 0, linkEnds = 0 }.
larger a b = if a > b then a else b.
smaller a b = if a < b then a else b.
sample m g =
  now = S.groupInt 1 g; live = S.groupInt 2 g; peak = S.groupInt 3 g; drops = S.groupInt 4 g; errors = S.groupInt 5 g;
  gap = now - m.lastMs;
  if not (m.peak <= peak and peak <= arenaBytes) or not (0 <= live and live <= peak) then Err "Invalid radio heap counters"
  else if m.lastMs >= 0 and not (0 < gap and gap <= 2500) then Err "Unexpected gap between device samples: {gap} ms"
  else Ok { m | maxGap = (if m.lastMs >= 0 then larger m.maxGap gap else m.maxGap), lastMs = now, peak = peak,
                minLive = smaller m.minLive live, maxLive = larger m.maxLive live,
                dropped = larger m.dropped drops, txErrors = larger m.txErrors errors, samples = m.samples + 1 }.
onLine m line =
  m1 = (if line == "FPR WIFI LINK ENDED" then { m | linkEnds = m.linkEnds + 1, lastMs = 0 - 1, echo = 0 }
        else if line == "FPR BLE STOPPED" then { m | lastMs = 0 - 1 } else m);
  m2 = (case S.fullMatch S.echo line of Ok g -> { m1 | echo = S.groupInt 1 g } | Err e -> m1);
  case S.fullMatch stats line of Ok g -> sample m2 g | Err e -> Ok m2.

# the console with the counters (S.onQuit / S.onClose as in S.until)
untilAt : unsafe Bool -> S.Pattern -> Int -> Metrics -> Serial -> (List String, Metrics, Serial) .
untilAt quitting p deadline m port = (r, m2, p2) = S.untilGo p deadline onLine m port;
  case r of Ok groups -> (groups, m2, p2) | Err e -> S.failOn quitting p2 e.
untilM : unsafe Bool -> S.Pattern -> Int -> Metrics -> Serial -> (List String, Metrics, Serial) .
untilM quitting p seconds m port = untilAt quitting p (S.nowUs Unit + seconds * 1000000) m port.

# ---- BLE and Wi-Fi in the same window ---------------------------------------------------------
pingJob ip = Proc.start (PipelineSpec [ProcessSpec ["ping", "-c", "25", "-i", "0.5", "-W", "1000", S.dotted ip] "" [] "" 0]
  (PipeBytes (Bytes.empty Unit)) PipeDiscard PipeDiscard 0 PipeLast).
stopJob job = _ = Proc.cancel job; Unit.
stopWith job result = _ = Proc.cancel job; result.
# Ok status when the job ends by the deadline, else Err (and the job is stopped)
waitJob : unsafe Int -> ProcessJob -> Result Int String .
waitJob deadline job = (r, j2) = Proc.poll job;
  case r of
      Err e -> stopWith j2 (Err (str e))
    | Ok True -> (case Proc.wait j2 of Ok (PipelineResult status statuses out errs) -> Ok status | Err e -> Err (str e))
    | Ok False -> if S.nowUs Unit >= deadline then stopWith j2 (Err "ping did not finish within 15 seconds")
                  else waitJob deadline (pause j2).
pause job = _ = Sys.sleepUs 50000; job.
echoGo : unsafe Int -> Int -> Metrics -> Serial -> (Metrics, Serial) .
echoGo baseline deadline m port = if m.echo > baseline then (m, port)
  else if S.nowUs Unit >= deadline then S.quitFail port "The C3 did not count a new ICMP reply"
  else (g, m2, p2) = untilAt S.onQuit S.echo deadline m port; echoGo baseline deadline m2 p2.

concurrentEcho : unsafe List Int -> String -> Metrics -> Serial -> (Metrics, Serial) .
concurrentEcho ip observer m port = case pingJob ip of
    Err e -> S.quitFail port (str e)
  | Ok job -> afterObserve m.echo (BLE.observe observer) job m port.
afterObserve : unsafe Int -> Result Int String -> ProcessJob -> Metrics -> Serial -> (Metrics, Serial) .
afterObserve baseline observed job m port = case observed of
    Err e -> stopWith job (S.quitFail port e)
  | Ok t -> (running, j2) = Proc.poll job;
      case running of
          Ok False -> afterPing baseline (waitJob (S.nowUs Unit + 15000000) j2) m port
        | Ok True -> stopWith j2 (S.quitFail port "BLE was observed outside the active Wi-Fi ping window")
        | Err e -> stopWith j2 (S.quitFail port (str e)).
afterPing : unsafe Int -> Result Int String -> Metrics -> Serial -> (Metrics, Serial) .
afterPing baseline waited m port = case waited of
    Err e -> S.quitFail port e
  | Ok status -> if status != 0 then S.quitFail port "No IPv4 echo reply during the BLE scan window" else
      (m2, p2) = echoGo baseline (S.nowUs Unit + 10000000) m port;
      _ = print "PASS: BLE advertising and IPv4 echo observed during the same test";
      (m2, p2).

# ---- the steady window -------------------------------------------------------------------------
samplesUntil : unsafe Int -> Metrics -> Serial -> (Metrics, Serial) .
samplesUntil window m port = if S.nowUs Unit >= window then (m, port)
  else (g, m2, p2) = untilM S.onQuit stats 4 m port; samplesUntil window m2 p2.
steady : unsafe List Int -> String -> Int -> Int -> Metrics -> Serial -> (Metrics, Serial) .
steady ip observer started seconds m port = now = S.nowUs Unit;
  if now - started >= seconds * 1000000 then (m, port) else
  window = smaller (started + seconds * 1000000) (now + 60000000);
  (m2, p2) = concurrentEcho ip observer m port;
  (m3, p3) = samplesUntil window m2 p2;
  steady ip observer started seconds m3 p3.

endurance : unsafe List Int -> String -> Int -> Metrics -> Serial -> (Metrics, Serial) .
endurance ip observer seconds m port =
  started = S.nowUs Unit;
  (m2, p2) = steady ip observer started seconds m port;
  elapsed = S.nowUs Unit - started;
  samples = m2.samples - m.samples;
  if m2.linkEnds != m.linkEnds then S.quitFail p2 "Wi-Fi disconnected during the steady coexistence window"
  else if samples * 10 < seconds * 8 then S.quitFail p2 "Only {samples} samples during {S.fixed 1 ((elapsed + 50000) / 100000)} seconds"
  else
    _ = print ("Endurance PASS: {S.fixed 1 ((elapsed + 50000) / 100000)} s, {samples} samples, "
          + "max sample gap {m2.maxGap} ms, live heap {m2.minLive}–{m2.maxLive} bytes, "
          + "peak {m2.peak} bytes, RX drops {m2.dropped}, TX errors {m2.txErrors}");
    (m2, p2).

reconnectCheck : unsafe List Int -> String -> Metrics -> Serial -> (Metrics, Serial) .
reconnectCheck ip observer m port =
  _ = print "Restart the test AP and reconnect this Mac to it.";
  (e, m1, p1) = untilM S.onQuit (S.pattern "FPR WIFI LINK ENDED") 120 m port;
  (c, m2, p2) = untilM S.onQuit S.connected 120 m1 p1;
  if S.groupInt 1 c != 2 then S.quitFail p2 "Unexpected Wi-Fi reassociation generation" else
  concurrentEcho ip observer m2 p2.

check : unsafe String -> List Int -> String -> String -> Bool -> Bool -> Int -> Unit .
check path ip ssid observer openNetwork reconnect seconds =
  message = S.provision ip ssid (S.passphrase openNetwork);
  p0 = S.sendText "?" (S.openPort path);
  (a, m1, p1) = untilM S.onClose (S.pattern "FPR C3 FLASH coex") 15 metrics0 p0;
  (b, m2, p2) = untilM S.onClose (S.pattern "FPR WIFI CONFIG") 15 m1 p1;
  p3 = S.sendBytes message p2;
  (c, m3, p4) = untilM S.onQuit BLE.advertising 20 m2 p3;
  (d, m4, p5) = untilM S.onQuit S.connected 120 m3 p4;
  if S.groupInt 1 d != 1 then S.quitFail p5 "Unexpected initial Wi-Fi association" else
  (m5, p6) = endurance ip observer seconds m4 p5;
  p7 = S.sendText "B" p6;
  (e, m6, p8) = untilM S.onQuit (S.pattern "FPR BLE STOPPED") 15 m5 p7;
  (f, m7, p9) = untilM S.onQuit BLE.advertising 20 m6 p8;
  (m8, p10) = concurrentEcho ip observer m7 p9;
  (m9, p11) = (if reconnect then reconnectCheck ip observer m8 p10 else (m8, p10));
  p12 = S.sendText "Q" p11;
  (g, m10, p13) = untilM S.onClose (S.pattern "FPR DONE") 15 m9 p12;
  Serial.close p13.

# ---- command line --------------------------------------------------------------------------------
usage = "usage: check_coex.sol [-h] [--open] [--reconnect] [--seconds SECONDS] port ssid address observer".
help = "{usage}\n\nVerify concurrent C3 BLE advertisements, Wi-Fi echo and runtime counters on a Mac.\nThe WPA2 passphrase comes from ${S.passphraseVariable}.\n\npositional arguments:\n  port\n  ssid\n  address\n  observer             path to the compiled Mac BLE observer\n\noptions:\n  -h, --help           show this help message and exit\n  --open               use an open test AP\n  --reconnect          also check after an AP restart\n  --seconds SECONDS    minimum coexistence test duration".
usageError message = S.die 2 "{usage}\ncheck_coex.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "open" "" CLI.Switch, CLI.Option "reconnect" "" CLI.Switch, CLI.Option "seconds" "" CLI.One].

runChecks : unsafe CLI.Parsed -> String -> String -> String -> String -> Unit .
runChecks parsed path ssid address observer = case S.ipv4 address of
    Err e -> usageError "argument address: {e}"
  | Ok ip -> seconds = S.intOption usageError "seconds" 1800 parsed;
      if seconds <= 0 then usageError "--seconds must be positive"
      else check path ip ssid (S.resolvePath observer) (CLI.flag "open" parsed) (CLI.flag "reconnect" parsed) seconds.

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [path, ssid, address, observer] -> runChecks parsed path ssid address observer
    | more -> if List.len more > 4 then usageError "unrecognized arguments: {String.join " " (List.drop 4 more)}"
              else usageError "the following arguments are required: {String.join ", " (List.drop (List.len more) ["port","ssid","address","observer"])}".

>! entry Unit.
