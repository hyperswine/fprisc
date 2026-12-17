# Verify the temporary P4 cold-boot journal via the board's UART. The Sol port
# of check_flash.py.
#
#   fpr sol machine/builtin/esp32p4/baremetal/check_flash.sol PORT {power-cycle,begin,recover,endurance} [--seconds S]
#
# flash_bench.sol installs the bench image first. `begin` resets the P4 and
# arms the power-cut test, `recover` checks the journal after the cut,
# `power-cycle` does both and waits for the USB-UART to go and come back, and
# `endurance` appends once a minute for --seconds (default 7200) and replays
# the log after a reset. The port's DTR and RTS are off while it is open, and
# the reset is an RTS pulse: Sol's Serial API cannot drive them, so
# serial_lines.c does (see check.sol). Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.
C = use "check".
CLI = use "../../../../sol/lib/cli".

ok = "00000000".
sampleSeconds = 60.

# The lines the firmware prints, matched whole as the Python's re.fullmatch:
# the pattern's repr, then the text (Within: anywhere in the line; Hex8: the
# text, then eight lower-case hex digits).
Pat = Type (Exact String String | Within String String | Hex8 String String).
exact text = Exact (C.reprBytes (C.bytesOf text)) text.
hex8 text = Hex8 ("b'" + text + "([0-9a-f]\{8})'") text.
uptime = hex8 "FPR P4 UPTIME ms ".
shown pat = case pat of Exact d t -> d | Within d t -> d | Hex8 d t -> d.
matches pat line = case pat of
    Exact d text -> if line == text then Some 0 else None
  | Within d text -> if String.contains text line then Some 0 else None
  | Hex8 d text -> if String.startsWith text line then C.hexField 8 (String.slice line (String.len text) (String.len line)) else None.

# ---- the console -----------------------------------------------------------------
Console = Record { path : String, tool : List String }.
fail s message = _ = Serial.close s; C.die 1 message.
writeText text s = (w, s2) = Serial.write (C.bytesOf text) s;
  case w of Ok u -> s2 | Err why -> fail s2 "serial port: {why}".
setLines con steps s = case C.lines con.tool con.path steps of Ok u -> s | Err why -> fail s why.

openConsole con =
  s = (case Serial.open con.path 115200 of Ok p -> p | Err why -> C.die 1 "{con.path}: {why}");
  setLines con C.idleSteps s.

shownLine line = String.startsWith "FPR P4" line or String.startsWith "P4 BARE METAL" line or String.contains "Loaded app from partition" line.
# without its trailing carriage returns (rstrip(b"\r"))
chompCr t = if String.endsWith "\r" t then chompCr (String.slice t 0 (String.len t - 1)) else t.

# The next line within `ms`: Ok, or Err (True, why) on a timeout, (False, why) on a port failure.
lineR ms s = if ms <= 0 then (Err (True, "Timed out waiting for P4 UART output"), s) else
  (r, s2) = Serial.expect "\n" ms s;
  case r of
    Err why -> (Err (String.contains "timed out" why, if String.contains "timed out" why then "Timed out waiting for P4 UART output" else "serial port: {why}"), s2)
  | Ok bytes ->
      line = chompCr (Utf8.decodeReplace (C.sliceB 0 (Bytes.len bytes - 1) bytes));
      _ = (if shownLine line then print line else Unit);
      (Ok line, s2).
line s = (r, s2) = lineR 15000 s; case r of Ok t -> (t, s2) | Err e -> (timeout, why) = e; fail s2 why.

# The first line matching pat within `ms`: Ok with its hex field (0 if none),
# or Err (timeout, why). A FAIL line is a failure.
untilGo pat deadline s =
  remaining = (deadline - C.nowUs Unit) / 1000;
  if remaining <= 0 then (Err (True, "Did not receive {shown pat}"), s) else
  (r, s2) = lineR remaining s;
  case r of
    Err e -> (Err e, s2)
  | Ok text -> case matches pat text of
      Some v -> (Ok v, s2)
    | None -> if String.contains "FAIL" text then (Err (False, text), s2) else untilGo pat deadline s2.
untilR pat seconds s = untilGo pat (C.nowUs Unit + seconds * 1000000) s.
until pat s = (r, s2) = untilR pat 20 s; case r of Ok v -> (v, s2) | Err e -> (timeout, why) = e; fail s2 why.
sendLetter letter pat s = until pat (writeText letter s).

# The CH343's modem control lines can reset the target when the serial device
# opens. Retry this read-only query through boot.
readyGo deadline s = if C.nowUs Unit >= deadline then fail s "P4 journal console did not become ready" else
  (r, s2) = untilR uptime 1 (writeText "H" s);
  case r of
    Ok v -> s2
  | Err e -> (timeout, why) = e; if timeout then readyGo deadline s2 else fail s2 why.
waitReady s = readyGo (C.nowUs Unit + 15000000) s.

resetAndCheck con s =
  s1 = setLines con ["rts=1", "ms=150", "rts=0"] s;
  (a, s2) = until (Within "b'.*Loaded app from partition at offset 0xd10000.*'" "Loaded app from partition at offset 0xd10000") s1;
  (b, s3) = until (exact "FPR P4 FLASH BOOT") s2;
  (c, s4) = until (Exact "b'P4 BARE METAL integer self-check: 827204 \\\\[PASS\\\\]'" "P4 BARE METAL integer self-check: 827204 [PASS]") s3;
  (d, s5) = until (exact "FPR P4 FLASH LAYOUT {ok}") s4;
  (e, s6) = until (exact "FPR P4 JOURNAL MOUNT {ok}") s5;
  (f, s7) = until (exact "FPR P4 FLASH BOUNDS PASS") s6;
  (g, s8) = until (exact "FPR P4 FLASH READY") s7;
  s8.

recordsGo acc s =
  (text, s2) = line s;
  case matches (hex8 "FPR P4 RECORD ") text of
    Some v -> recordsGo (v :: acc) s2
  | None -> case matches (hex8 "FPR P4 JOURNAL records ") text of
      Some count -> if count != List.len acc then fail s2 "Journal record count mismatched" else
        (l, s3) = until (exact "FPR P4 LIST {ok}") s2;
        (List.rev acc, s3)
    | None -> if String.startsWith "FPR P4 LIST" text then fail s2 "Journal readback failed" else recordsGo acc s2.
records s = recordsGo [] (writeText "L" s).

# ---- the phases ----------------------------------------------------------------------
enduranceGo seconds started before first last seen s =
  sample = C.nowUs Unit;
  (now, s1) = sendLetter "H" uptime s;
  first2 = (if first < 0 then now else first);
  s2 = (if last >= 0 and not (0 < now - last and now - last <= (sampleSeconds + 5) * 1000) then
          fail s1 "Unexpected device time gap or reboot" else s1);
  (w, s3) = sendLetter "W" (exact "FPR P4 APPEND {ok}") s2;
  elapsed = now - first2;
  if elapsed >= seconds * 1000 and C.nowUs Unit - started >= seconds * 1000000 then (elapsed, seen + 1, s3) else
  interval = Numeric.min (sampleSeconds * 1000000) (Numeric.max 1000000 (seconds * 1000000 - elapsed * 1000 + 100000));
  delay = interval - (C.nowUs Unit - sample);
  _ = (if delay > 0 then Sys.sleepUs delay else Unit);
  enduranceGo seconds started before first2 now (seen + 1) s3.

checkEndurance con seconds s =
  (before, s1) = records s;
  s2 = (if before != [1, 3] then fail s1 "Expected the committed records from the power-cut test" else s1);
  (elapsed, seen, s3) = enduranceGo seconds (C.nowUs Unit) before (0 - 1) (0 - 1) 0 s2;
  expected = List.append before (List.map (fn i -> 4) (C.upto seen));
  (after, s4) = records s3;
  s5 = (if after != expected then fail s4 "Journal endurance records did not match" else s4);
  s6 = resetAndCheck con s5;
  (replayed, s7) = records s6;
  s8 = (if replayed != expected then fail s7 "Journal endurance records did not replay after reset" else s7);
  _ = print "Journal endurance PASS {C.seconds3 elapsed} s, {seen} verified appends";
  s8.

armPowerCut con s =
  s1 = resetAndCheck con s;
  (staged, s2) = records s1;
  s3 = (if staged != [] then fail s2 "Expected an empty journal after staging" else s2);
  (a, s4) = sendLetter "E" (exact "FPR P4 SCRATCH {ok}") s3;
  (b, s5) = sendLetter "1" (exact "FPR P4 APPEND {ok}") s4;
  (one, s6) = records s5;
  s7 = (if one != [1] then fail s6 "Expected one committed journal record" else s6);
  (c, s8) = sendLetter "2" (exact "FPR P4 CUT READY") s7;
  s8.

present path = case Proc.runNow (ProcessSpec ["test", "-e", path] "" [] "" 0) of
    Ok (ProcessResult code o e) -> code == 0
  | Err why -> C.die 1 "test -e {path}: {why}".
# seconds with two decimals, from microseconds
seconds2 us = h = (us + 5000) / 10000; frac = str (h % 100); "{h / 100}.{String.repeat (2 - String.len frac) "0"}{frac}".
usbGo path deadline detached s =
  if C.nowUs Unit >= deadline then fail s "No P4 USB disconnect and reconnect observed" else
  if not (present path) then
    (if detached < 0 then _ = print "P4 USB-UART detached"; usbGo path deadline (C.nowUs Unit) (pause s)
     else usbGo path deadline detached (pause s))
  else if detached >= 0 then
    elapsed = C.nowUs Unit - detached;
    if elapsed < 1600000 then fail s "P4 USB detach was too brief ({seconds2 elapsed} s)" else
    _ = print "P4 USB-UART reattached after {seconds2 elapsed} s";
    s
  else usbGo path deadline detached (pause s).
pause s = _ = Sys.sleepUs 100000; s.
waitForUsbCycle path s =
  _ = print "Disconnect all power from the P4 for at least two seconds, then reconnect.";
  usbGo path (C.nowUs Unit + 1800000000) (0 - 1) s.

verifyRecovery s =
  (first, s1) = records s;
  s2 = (if first != [1] then fail s1 "Expected only the committed record after power loss" else s1);
  (a, s3) = sendLetter "3" (exact "FPR P4 APPEND {ok}") s2;
  (both, s4) = records s3;
  s5 = (if both != [1, 3] then fail s4 "The journal did not resume after the torn append" else s4);
  _ = print "Journal power-cut recovery PASS";
  s5.

check path phase seconds =
  con = { path = path, tool = C.linesTool (C.findRoot Unit) };
  _ = (if phase == "begin" or phase == "power-cycle" then
         s = armPowerCut con (openConsole con);
         Serial.close (if phase == "power-cycle" then waitForUsbCycle path s else s)
       else Unit);
  if phase == "begin" then Unit else
  s1 = waitReady (openConsole con);
  s2 = (if phase == "recover" or phase == "power-cycle" then verifyRecovery s1
    else if phase == "endurance" then checkEndurance con seconds s1 else s1);
  Serial.close s2.

# ---- command line ------------------------------------------------------------------
phases = ["power-cycle", "begin", "recover", "endurance"].
usage = "usage: check_flash.sol [-h] [--seconds SECONDS] port \{power-cycle,begin,recover,endurance}".
help = "{usage}\n\nVerify the temporary P4 cold-boot journal via the board's UART.\n\npositional arguments:\n  port\n  \{power-cycle,begin,recover,endurance}\n\noptions:\n  -h, --help            show this help message and exit\n  --seconds SECONDS".
usageError message = C.usageFail usage "check_flash.sol" message.
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "seconds" "" CLI.One].

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  text = CLI.valueOr "" "seconds" parsed;
  seconds = (if text == "" then 7200 else case Try.parseInt (String.trim text) of
      Ok n -> n
    | Err e -> usageError "argument --seconds: invalid int value: '{text}'");
  case CLI.operands parsed of
      [path, phase] ->
        if not (List.has phase phases) then usageError "argument phase: invalid choice: '{phase}' (choose from 'power-cycle', 'begin', 'recover', 'endurance')"
        else if seconds <= 0 then usageError "--seconds must be positive"
        else check path phase seconds
    | [] -> usageError "the following arguments are required: port, phase"
    | [p] -> usageError "the following arguments are required: phase"
    | more -> usageError "unrecognized arguments: {strJoin " " (List.drop 2 more)}".

>! entry Unit.
