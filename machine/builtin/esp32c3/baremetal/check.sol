# RAM-load the bare-metal self-check with esptool, or attach to a flash-booted app.
#
#   fpr sol machine/builtin/esp32c3/baremetal/check.sol PORT IMAGE [--button]
#   fpr sol machine/builtin/esp32c3/baremetal/check.sol PORT --flash [--button]
#
# The RAM path runs `$ESPTOOL --chip esp32c3 --port PORT --baud 115200 --before
# default_reset --no-stub load_ram IMAGE` (ESPTOOL defaults to esptool.py, from
# ESP-IDF's export.sh; esptool 4.x), then reads the result over the same port.
# --button verifies the clock and a physical BOOT press and release.
CLI = use "../../../../sol/lib/cli".

nowUs u = Sys.mtime Unit / 10.
die code message = _ = IO.stderrText "{message}\n"; _ = Script.exit code; error message.
setting name fallback = case unwrap (Env.get name) of
    EnvText value -> if value == "" then fallback else value
  | EnvMissing -> fallback.
bytesOf text = unwrap (Utf8.encode text).
closeFail port message = _ = Serial.close port; error message.
hexDigit d = String.sub "0123456789abcdef" d 1.
# Python's repr of a bytes value
reprByte quote b = if b == 92 then "\\\\" else if b == quote then "\\{String.fromCode quote}"
  else if b == 9 then "\\t" else if b == 10 then "\\n" else if b == 13 then "\\r"
  else if b >= 32 and b < 127 then String.fromCode b else "\\x{hexDigit (b / 16)}{hexDigit (b % 16)}".
bytesRepr bytes = xs = Bytes.toList bytes;
  quote = (if List.has 39 xs and not (List.has 34 xs) then 34 else 39);
  "b{String.fromCode quote}{String.join "" (List.map (reprByte quote) xs)}{String.fromCode quote}".
sliceBytes from to bytes = unwrap (Bytes.slice from (to - from) bytes).
lastBytes n bytes = len = Bytes.len bytes; if len <= n then bytes else sliceBytes (len - n) len bytes.
firstBytes n bytes = if Bytes.len bytes <= n then bytes else sliceBytes 0 n bytes.
# whole tenths of a millisecond from microseconds, as Python's {:.1f}
millis1 us = t = (us + 50) / 100; "{t / 10}.{t % 10}".
absInt n = if n < 0 then 0 - n else n.

# ---- reading -------------------------------------------------------------------------------
receiveGo : unsafe Int -> Int -> Bytes -> Serial -> (Result Bytes Bytes, Serial) .
receiveGo size deadline got port = remaining = (deadline - nowUs Unit) / 1000;
  if Bytes.len got >= size then (Ok got, port)
  else if remaining <= 0 then (Err got, port)
  else (r, p2) = Serial.read (size - Bytes.len got) (if remaining < 200 then remaining else 200) port;
    case r of Ok more -> receiveGo size deadline (Bytes.concat [got, more]) p2 | Err e -> closeFail p2 e.
# exactly size bytes within the timeout
receive : unsafe Int -> Int -> Serial -> (Bytes, Serial) .
receive size seconds port = (r, p2) = receiveGo size (nowUs Unit + seconds * 1000000) (Bytes.empty Unit) port;
  case r of Ok got -> (got, p2) | Err got -> closeFail p2 "Expected {size} bytes, received {bytesRepr got}".
# a tagged eight-byte little-endian millisecond stamp
stamp : unsafe String -> Int -> Serial -> (Int, Serial) .
stamp tag seconds port = (record, p2) = receive 9 seconds port;
  if sliceBytes 0 1 record != bytesOf tag then closeFail p2 "Expected {bytesRepr (bytesOf tag)}, received {bytesRepr record}"
  else case Bytes.u64le 1 record of Some v -> (v, p2) | None -> closeFail p2 "short stamp".

level : unsafe Int -> (String, String, Int) -> Serial -> (Int, Serial) .
level previous step port = (tag, prompt, seconds) = step;
  (current, p2) = stamp tag seconds port;
  if current - previous < 20 then closeFail p2 "Expected a 20 ms debounce window: {previous} → {current}" else
  _ = print "{current} ms: {prompt}";
  (current, p2).

checkButton : unsafe Serial -> Serial .
checkButton port =
  (first, p1) = stamp "A" 10 port;
  hostStart = nowUs Unit;
  (second, p2) = stamp "B" 5 p1;
  hostUs = nowUs Unit - hostStart;
  deviceMs = second - first;
  if not (1000 <= deviceMs and deviceMs <= 1005) or absInt (hostUs - deviceMs * 1000) > 150000 then
    closeFail p2 "Clock mismatch: device={deviceMs} ms, host={millis1 hostUs} ms" else
  _ = print "Clock PASS: device={deviceMs} ms, host={millis1 hostUs} ms";
  (t1, p3) = level second ("1", "GPIO9 high. Press and release BOOT.", 10) p2;
  (t2, p4) = level t1 ("0", "GPIO9 low. Release BOOT.", 600) p3;
  (t3, p5) = level t2 ("1", "GPIO9 high again.", 60) p4;
  (done, p6) = receive (String.len "FPR DONE\n") 10 p5;
  if done != bytesOf "FPR DONE\n" then closeFail p6 "Missing return from FP-RISC main" else
  _ = print "BOOT press/release PASS";
  p6.

selftestMarker = "C3 BARE METAL integer self-check: 827204 [PASS]\nFPR DONE\n".
selftestGo : unsafe Int -> Bytes -> Serial -> Serial .
selftestGo deadline output port =
  if Bytes.contains (bytesOf selftestMarker) output then _ = print (String.trim (Utf8.decodeReplace output)); port
  else if nowUs Unit >= deadline then closeFail port "Missing self-check result. Received {bytesRepr (firstBytes 1800 output)}"
  else (r, p2) = Serial.read 256 200 port;
    case r of Ok more -> selftestGo deadline (Bytes.concat [output, more]) p2 | Err e -> closeFail p2 e.
checkSelftest : unsafe Serial -> Serial .
checkSelftest port = selftestGo (nowUs Unit + 10000000) (Bytes.empty Unit) port.

# ---- the two ways in -------------------------------------------------------------------------
# Opening the port after USB re-enumerates preserves normal flash boot.
openRetry : unsafe String -> Int -> Serial .
openRetry path deadline = case Serial.open path 115200 of
    Ok port -> port
  | Err e -> if nowUs Unit >= deadline then error e else openRetry path (pausedFor 100 deadline).
pausedFor ms value = _ = sleepMs ms; value.

checkFlash : unsafe String -> Bool -> Unit .
checkFlash path button =
  name = (if button then "button" else "selfcheck");
  marker = "FPR C3 FLASH {name}\n";
  deadline = nowUs Unit + 30000000;
  p0 = openRetry path deadline;
  (w, p1) = Serial.write (bytesOf "?") p0;
  remaining = (deadline - nowUs Unit) / 1000;
  (r, p2) = Serial.expect marker (if remaining > 0 then remaining else 0) p1;
  case r of
      Err e -> (pending, p3) = Serial.read 1048576 0 p2;
        closeFail p3 "Missing flash startup marker: {bytesRepr (lastBytes 1024 (case pending of Ok b -> b | Err x -> Bytes.empty Unit))}"
    | Ok seen ->
        _ = print (String.trim marker);
        Serial.close (if button then checkButton p2 else checkSelftest p2).

checkRam : unsafe String -> String -> Bool -> Unit .
checkRam path image button =
  esptool = [setting "ESPTOOL" "esptool.py", "--chip", "esp32c3", "--port", path, "--baud", "115200",
             "--before", "default_reset", "--no-stub", "load_ram", image];
  status = unwrap (Proc.streamNow (ProcessSpec esptool "" [] "" 0));
  if status != 0 then error "{String.join " " esptool} exited {status}" else
  port = (case Serial.open path 115200 of Ok p -> p | Err e -> error e);
  Serial.close (if button then checkButton port else checkSelftest port).

# ---- command line ---------------------------------------------------------------------------------
usage = "usage: check.sol [-h] [--flash] [--button] port [image]".
help = "{usage}\n\nRAM-load the bare-metal self-check using esptool 4.x.\n\npositional arguments:\n  port\n  image\n\noptions:\n  -h, --help  show this help message and exit\n  --flash     attach to a normally booted flash app\n  --button    verify a physical BOOT press and release".
usageError message = die 2 "{usage}\ncheck.sol: error: {message}".
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "flash" "" CLI.Switch, CLI.Option "button" "" CLI.Switch].

entry : unsafe Unit -> Unit .
entry u = parsed = (case CLI.parse specs (args Unit) of Ok p -> p | Err e -> usageError e);
  flash = CLI.flag "flash" parsed;
  button = CLI.flag "button" parsed;
  if CLI.flag "help" parsed then print help else
  case CLI.operands parsed of
      [] -> usageError "the following arguments are required: port"
    | [path] -> if not flash then usageError "Specify a RAM image or --flash" else checkFlash path button
    | [path, image] -> if flash or image == "" then usageError "Specify a RAM image or --flash" else checkRam path image button
    | more -> usageError "unrecognized arguments: {String.join " " (List.drop 2 more)}".

>! entry Unit.
