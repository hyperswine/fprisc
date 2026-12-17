# RAM-load the ESP32-P4 Builtin hardware checks. The Sol port of check.py.
#
#   fpr sol machine/builtin/esp32p4/baremetal/check.sol [--ble-hci | --timer | --button-dtr] PORT IMAGE
#
# esptool RAM-loads IMAGE (`$ESPTOOL --chip esp32p4 --port PORT --baud 115200
# --before default_reset --after no_reset --no-stub load_ram IMAGE`; ESPTOOL
# defaults to esptool.py, from ESP-IDF's export.sh, and is split on spaces, so
# `python -m esptool` works). The check then opens the same port at 115,200
# baud, sends the mode letter and reads the result. --button-dtr bounces the
# board's BOOT input (GPIO35) through the CH343's DTR line. Sol's Serial API
# cannot drive DTR or RTS, so the checks compile serial_lines.c with the host
# cc (HOST_CC, default cc) and run it on the open port; P4_SERIAL_LINES names a
# replacement command. The end is a hard reset through RTS, as esptool's.
#
# check_ble, check_flash and flash_bench `use` this file's shared helpers.
# The repository is $FPRISC_ROOT, else the one holding the current directory.
# Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.
CLI = use "../../../../sol/lib/cli".

# ---- shared helpers -------------------------------------------------------------
here = "machine/builtin/esp32p4/baremetal".
die code message = _ = IO.stderrText "{message}\n"; _ = Script.exit code; error message.
usageFail usage script message = die 2 "{usage}\n{script}: error: {message}".
setting name fallback = case unwrap (Env.get name) of
    EnvText value -> if value == "" then fallback else value
  | EnvMissing -> fallback.
nowUs u = Sys.mtime Unit / 10.
bytesOf text = unwrap (Utf8.encode text).
bytesFrom xs = unwrap (Bytes.fromList xs).
upto n = if n <= 0 then [] else List.range 0 (n - 1).
sliceB start count b = unwrap (Bytes.slice start count b).
hexDigit n = String.sub "0123456789abcdef" n 1.
# Python's "{:#x}"
hexOf n = if n < 16 then hexDigit n else hexOf (n / 16) + hexDigit (n % 16).
hex0x n = "0x{hexOf n}".
# Python's repr of a bytes value
reprBytes b =
  xs = Bytes.toList b;
  quote = if List.has 39 xs and not (List.has 34 xs) then 34 else 39;
  one c = if c == 92 then "\\\\" else if c == quote then "\\" + String.fromCode c
    else if c == 9 then "\\t" else if c == 10 then "\\n" else if c == 13 then "\\r"
    else if c >= 32 and c < 127 then String.fromCode c
    else "\\x" + hexDigit (c / 16) + hexDigit (c % 16);
  "b" + String.fromCode quote + strJoin "" (List.map one xs) + String.fromCode quote.
# a lower-case hexadecimal field of exactly `width` digits (the regexes' [0-9a-f]{8})
hexField width text =
  codes = String.codes text;
  if String.len text != width or not (List.all (fn c -> (c >= 48 and c <= 57) or (c >= 97 and c <= 102)) codes) then None
  else Some (List.fold (fn acc c -> acc * 16 + (if c <= 57 then c - 48 else c - 87)) 0 codes).
# milliseconds as Python's f"{ms / 1000:.3f}" (non-negative)
seconds3 ms = frac = str (ms % 1000); "{ms / 1000}.{String.repeat (3 - String.len frac) "0"}{frac}".

# The repository root: $FPRISC_ROOT, else the nearest ancestor of the current
# directory that holds this directory (a Sol script cannot see its own path).
parentDir p = parts = List.filter (fn s -> s != "") (String.split 47 p);
  if List.len parts <= 1 then "/" else "/" + String.join "/" (List.take (List.len parts - 1) parts).
absolute p = if String.startsWith "/" p then p else "{unwrap (IO.cwd Unit)}/{p}".
findRootFrom dir = if exists "{dir}/{here}/serial_lines.c" then dir
  else if dir == "/" then die 1 "run inside the FP-RISC repository or set FPRISC_ROOT"
  else findRootFrom (parentDir dir).
findRoot u = case unwrap (Env.get "FPRISC_ROOT") of
    EnvText path -> if path == "" then findRootFrom (unwrap (IO.cwd Unit)) else absolute path
  | EnvMissing -> findRootFrom (unwrap (IO.cwd Unit)).

# the esptool command: ESPTOOL split on spaces, or esptool.py
esptoolCommand u = case String.words (setting "ESPTOOL" "esptool.py") of [] -> ["esptool.py"] | ws -> ws.
# one esptool run against the P4 at the ROM downloader's 115,200 baud
esptoolArgv port before after rest =
  List.concat [esptoolCommand Unit, ["--chip","esp32p4","--port",port,"--baud","115200","--before",before,"--after",after], rest].
# runs it with its output on the terminal: Ok, or Err with the reason
esptoolRun argv = case Proc.streamNow (ProcessSpec argv "" [] "" 0) of
    Ok 0 -> Ok Unit
  | Ok code -> Err "esptool exited {code}: {strJoin " " argv}"
  | Err why -> Err "esptool did not run ({strJoin " " argv}): {why}".

# The DTR/RTS tool: P4_SERIAL_LINES (split on spaces), else serial_lines.c built
# now with the host compiler into this run's scratch directory.
linesTool root = case unwrap (Env.get "P4_SERIAL_LINES") of
    EnvText cmd -> if cmd != "" then String.words cmd else buildLines root
  | EnvMissing -> buildLines root.
buildLines root =
  out = "{tempDir "p4-lines"}/serial_lines";
  argv = [setting "HOST_CC" "cc", "-O2", "-o", out, "{root}/{here}/serial_lines.c"];
  case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 o e) -> [out]
  | Ok (ProcessResult code o e) -> die 1 "{strJoin " " argv} exited {code}: {String.trim (e + o)}"
  | Err why -> die 1 "{strJoin " " argv}: {why}".
# Run the steps (dtr=0|1, rts=0|1, lines=DR, ms=N) on the port: Ok, or Err.
lines tool port steps = argv = List.concat [tool, [port], steps];
  case Proc.runNow (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult 0 o e) -> Ok Unit
  | Ok (ProcessResult code o e) -> Err "{strJoin " " argv} exited {code}: {String.trim (e + o)}"
  | Err why -> Err "{strJoin " " argv}: {why}".
# esptool's HardReset: RTS (EN low) for 0.1 s with DTR off, so GPIO35 stays high
hardResetSteps = ["lines=01", "ms=100", "rts=0"].
hardReset tool port = _ = print "Hard resetting via RTS pin..."; lines tool port hardResetSteps.
# after opening: both lines off, the state esptool's reset sequences leave
idleSteps = ["lines=00"].

# ---- this check -----------------------------------------------------------------
Board = Record { path : String, tool : List String }.

# Python's `finally: chip.hard_reset(); chip._port.close()`, then the failure
resetBoard board = case hardReset board.tool board.path of Ok u -> Unit | Err why -> _ = IO.stderrText "{why}\n"; Unit.
resetFail board message = _ = resetBoard board; die 1 message.
closeFail board s message = _ = resetBoard board; _ = Serial.close s; die 1 message.

pass1 = "P4 BARE METAL integer self-check: 827204 [PASS]\n".
done = "FPR DONE\n".
expectedFor mode = List.concat [[pass1, done],
  (if mode == "B" then ["P4 SDIO HCI Reset Command Complete PASS\n"] else []),
  (if mode == "T" or mode == "G" then ["P4 machine trap PASS\n", "P4 monotonic deadline IRQ PASS\n"] else []),
  (if mode == "G" then ["P4 GPIO debounce PASS\n"] else [])].

# The CH343 auto-download circuit drives P4 GPIO35 from DTR while RTS is
# deasserted. Inject bounce on both transitions.
bounceSteps = ["dtr=1","ms=7","dtr=0","ms=7","dtr=1","ms=7","ms=750","dtr=0","ms=7","dtr=1","ms=7","dtr=0","ms=7"].

gather board mode deadline bounced output s =
  if Bytes.contains (bytesOf done) output or nowUs Unit >= deadline then (output, s) else
  (r, s2) = Serial.read 256 200 s;
  case r of
    Err why -> closeFail board s2 "serial port: {why}"
  | Ok more ->
      out2 = Bytes.concat [output, more];
      if mode == "G" and not bounced and Bytes.contains (bytesOf "P4 GPIO35 ready\n") out2 then
        (case lines board.tool board.path bounceSteps of
          Ok u -> gather board mode deadline True out2 s2
        | Err why -> closeFail board s2 why)
      else gather board mode deadline bounced out2 s2.

# re.search(rb"P4 GPIO35 IRQs ([0-9a-f]{8})\n", output): the count, or -1
irqCountFrom text from =
  marker = "P4 GPIO35 IRQs ";
  at = strIndexFrom marker text from;
  if at < 0 then 0 - 1 else
  start = at + String.len marker;
  case hexField 8 (String.sub text start 8) of
    Some n -> if String.sub text (start + 8) 1 == "\n" then n else irqCountFrom text (at + 1)
  | None -> irqCountFrom text (at + 1).

check path image mode =
  board = { path = path, tool = linesTool (findRoot Unit) };
  _ = (case esptoolRun (esptoolArgv path "default_reset" "no_reset" ["--no-stub", "load_ram", image]) of
      Ok u -> Unit
    | Err why -> resetFail board why);
  s0 = (case Serial.open path 115200 of Ok p -> p | Err why -> resetFail board why);
  s1 = (case lines board.tool path idleSteps of Ok u -> s0 | Err why -> closeFail board s0 why);
  (w, s2) = Serial.write (bytesOf mode) s1;
  s3 = (case w of Ok u -> s2 | Err why -> closeFail board s2 "serial port: {why}");
  (output, s4) = gather board mode (nowUs Unit + 15000000) False (Bytes.empty Unit) s3;
  text = Utf8.decodeReplace output;
  _ = IO.stdoutText text;
  s5 = (if List.any (fn line -> not (Bytes.contains (bytesOf line) output)) (expectedFor mode) then
         closeFail board s4 "The P4 did not pass the requested RAM checks" else s4);
  s6 = (if mode == "G" and irqCountFrom text 0 < 4 then closeFail board s5 "The P4 did not register the injected bounce" else s5);
  reset = hardReset board.tool path;
  _ = Serial.close s6;
  case reset of Ok u -> Unit | Err why -> die 1 why.

# ---- command line ---------------------------------------------------------------
usage = "usage: check.sol [-h] [--ble-hci | --timer | --button-dtr] port image".
help = "{usage}\n\nRAM-load the ESP32-P4 Builtin hardware checks.\n\npositional arguments:\n  port\n  image\n\noptions:\n  -h, --help    show this help message and exit\n  --ble-hci\n  --timer\n  --button-dtr".
usageError message = usageFail usage "check.sol" message.
specs = [CLI.Option "help" "h" CLI.Switch, CLI.Option "ble-hci" "" CLI.Switch, CLI.Option "timer" "" CLI.Switch, CLI.Option "button-dtr" "" CLI.Switch].
modeFlags = [("ble-hci", "B"), ("timer", "T"), ("button-dtr", "G")].

entry : unsafe Unit -> Unit .
entry u = argv = args Unit;
  parsed = (case CLI.parse specs argv of Ok p -> p | Err e -> usageError e);
  if CLI.flag "help" parsed then print help else
  # argparse names the clash in command-line order
  given = List.filter (fn a -> List.any (fn f -> (name, letter) = f; a == "--{name}") modeFlags) argv;
  _ = (case given of
      a :: b :: rest -> if a != b then usageError "argument {b}: not allowed with argument {a}" else Unit
    | _ -> Unit);
  mode = List.fold (fn acc f -> (name, letter) = f; if CLI.flag name parsed then letter else acc) "?" modeFlags;
  case CLI.operands parsed of
      [path, image] -> check path image mode
    | [] -> usageError "the following arguments are required: port, image"
    | [p] -> usageError "the following arguments are required: image"
    | more -> usageError "unrecognized arguments: {strJoin " " (List.drop 2 more)}".

>! entry Unit.
