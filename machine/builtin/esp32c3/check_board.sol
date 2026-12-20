# check_board.sol: validate a RAM-loaded or flash-booted example over USB.
# The Sol port of check_board.py (29 November 2026). From this directory:
#
#   fpr sol check_board.sol PORT [IMAGE] {echo,write,read,exclusive,selfcheck}
#   fpr sol check_board.sol PORT read --attach
#
# With IMAGE, esptool RAM-loads it; without, esptool resets the C3 into its
# installed firmware. --attach reads an already running logger without a
# reset. esptool (4.x) is Espressif's command line tool: ESPTOOL names it (default
# `esptool.py`, as `uv tool install "esptool<5"` installs it; split on spaces, so
# `python -m esptool` works). check_endurance, check_journal and check_power
# use this file's helpers, as their Python originals imported check_board.
# Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.

# ---- shared helpers -------------------------------------------------------------
eprint message =
  (r, w) = Stream.writeChunk (unwrap (Utf8.encode "{message}\n")) (unwrap (Stream.stderr 4096));
  _ = Stream.closeWrite w;
  Unit.
# ends the run with the message on stderr
die code message = _ = eprint message; _ = Script.exit code; error message.
usageError usage script message = _ = eprint usage; die 2 "{script}: error: {message}".
# prints help and ends the run successfully
helpExit text = _ = print text; _ = Script.exit 0; error "help".

nowMs u = Sys.mtime Unit / 10000.
bytesOf text = unwrap (Utf8.encode text).
bytesFrom xs = unwrap (Bytes.fromList xs).
textOf bytes = strJoin "" (List.map String.fromCode (Bytes.toList bytes)).
upto n = if n <= 0 then [] else List.range 0 (n - 1).
sliceB start count b = unwrap (Bytes.slice start count b).

# Python's repr of a bytes value, for messages that quote device bytes
reprBytes b =
  xs = Bytes.toList b;
  quote = if List.has 39 xs and not (List.has 34 xs) then 34 else 39;
  hexDigit n = String.sub "0123456789abcdef" n 1;
  one c = if c == 92 then "\\\\" else if c == quote then "\\" + String.fromCode c
    else if c == 9 then "\\t" else if c == 10 then "\\n" else if c == 13 then "\\r"
    else if c >= 32 and c < 127 then String.fromCode c
    else "\\x" + hexDigit (c / 16) + hexDigit (c % 16);
  "b" + String.fromCode quote + strJoin "" (List.map one xs) + String.fromCode quote.

sha256Hex b = Hex.encode (Sha256.bytes b).
# a whole file's bytes, now (an immediate read: esptool writes the files read here)
readFileBytes path = case Stream.openRead path 65536 of
    Err why -> Err why
  | Ok reader ->
      (result, next) = Stream.foldChunks (fn acc b -> b :: acc) [] reader;
      _ = Stream.closeRead next;
      (case result of Ok parts -> Ok (Bytes.concat (List.rev parts)) | Err why -> Err why).
# a new file with these bytes, now; refuses an existing file (Python's "x" mode)
createFileNow path bytes = case Stream.openWrite path (Numeric.max 1 (Bytes.len bytes)) of
    Err why -> Err why
  | Ok writer ->
      (result, next) = Stream.writeChunk bytes writer;
      closed = Stream.closeWrite next;
      (case result of Err why -> Err why | Ok u -> closed).

# the esptool command: ESPTOOL split on spaces, or esptool.py
esptoolCommand u = case Env.get "ESPTOOL" of
    Ok (EnvText v) -> (case String.words v of [] -> ["esptool.py"] | ws -> ws)
  | _ -> ["esptool.py"].
# one esptool run against the C3 at the downloader's 115200 baud
esptoolArgv port before after rest =
  List.concat [esptoolCommand Unit, ["--chip","esp32c3","--port",port,"--baud","115200","--before",before,"--after",after], rest].
# runs it with its output on the terminal; a failure ends the run
esptool argv = case Proc.streamNow (ProcessSpec argv "" [] "" 0) of
    Ok 0 -> Unit
  | Ok code -> die 1 "esptool exited {code}: {strJoin " " argv}"
  | Err why -> die 1 "esptool did not run ({strJoin " " argv}): {why}".
# RAM-load an image; the C3 runs it once esptool exits. --chip esp32c3
# refuses any other chip, as the Python's CHIP_NAME check did.
loadRam port image = esptool (esptoolArgv port "default_reset" "no_reset" ["load_ram", image]).

# This script's directory (Python's Path(__file__).parent): Sol does not give a
# script its own path, so take it from the command line of the Sol process
# (the token naming `name`); FPR_C3_BOARD overrides it.
scriptDir name = case Env.get "FPR_C3_BOARD" of
    Ok (EnvText d) -> (if d != "" then d else scriptDirFromCommand name)
  | _ -> scriptDirFromCommand name.
scriptDirFromCommand name =
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["sh","-c","ps -o args= -p \"$PPID\""] "" [] "" 0));
  case List.filter (fn w -> w == name or String.endsWith "/{name}" w) (String.words out) of
    script :: _ ->
      ProcessResult c2 dir e2 = unwrap (Proc.runNow (ProcessSpec ["sh","-c","cd \"$(dirname \"$1\")\" && pwd -P","scriptdir",script] "" [] "" 0));
      if c2 == 0 then String.trim dir else die 1 "cannot find the directory of {script}; set FPR_C3_BOARD"
  | [] -> die 1 "cannot find {name} on the command line; set FPR_C3_BOARD to its directory".

# A failure closes the port first.
fail s message = _ = Serial.close s; die 1 message.

# everything up to and including the marker within 12 s; bytes after it stay
# for the next read
until marker s =
  (r, s2) = Serial.expect marker 12000 s;
  case r of
    Ok seen -> (seen, s2)
  | Err why ->
      (tail, s3) = Serial.read 1048576 0 s2;
      got = (case tail of Ok b -> b | Err e -> Bytes.empty Unit);
      start = if Bytes.len got > 1024 then Bytes.len got - 1024 else 0;
      fail s3 "Missing {reprBytes (bytesOf marker)}. Serial tail: bytearray({reprBytes (sliceB start (Bytes.len got - start) got)})".

# up to `size` bytes, waiting at most 12 s in all; Err on a port failure
receiveResult size s = receiveGo size (nowMs Unit + 12000) (Bytes.empty Unit) s.
receiveGo size deadline acc s =
  left = deadline - nowMs Unit;
  if Bytes.len acc >= size or left <= 0 then (Ok acc, s) else
    (r, s2) = Serial.read (size - Bytes.len acc) left s;
    case r of
      Ok b -> receiveGo size deadline (Bytes.concat [acc, b]) s2
    | Err why -> (Err why, s2).
receive size s = (r, s2) = receiveResult size s; case r of Ok b -> (b, s2) | Err why -> fail s2 "serial port: {why}".

sendB b s = (r, s2) = Serial.write b s; case r of Ok _ -> s2 | Err why -> fail s2 "serial port: {why}".

# Drain what the device still has queued: quiet is no byte for 0.2 s.
quiet limitMs message s = quietGo (nowMs Unit + limitMs) message s.
quietGo deadline message s =
  (r, s2) = Serial.read 1024 200 s;
  case r of
    Ok b -> if Bytes.len b == 0 then s2 else if nowMs Unit >= deadline then fail s2 message else quietGo deadline message s2
  | Err why -> fail s2 "serial port: {why}".

# ---- this check -----------------------------------------------------------------
payloadBytes u = Bytes.concat [bytesFrom (List.concat (List.map (fn i -> upto 256) (upto 4))), bytesFrom [0, 255, 13, 10]].

readFile payload s =
  s2 = sendB (bytesOf "R") s;
  (actual, s3) = receive (Bytes.len payload) s2;
  if actual != payload then fail s3 "File mismatch: received {Bytes.len actual} bytes; prefix {reprBytes (sliceB 0 (Numeric.min 64 (Bytes.len actual)) actual)}"
  else
    (done, s4) = until "FPR DONE 0" s3;
    if done != bytesOf "FPR DONE 0" then fail s4 "Trailing file data before EOF" else s4.

passLine label payload = print "{label} PASS: {Bytes.len payload} bytes, SHA-256 {sha256Hex payload}".

attachRead port =
  # Serial.open cannot preset DTR/RTS as pyserial did; it leaves both at the
  # OS default (asserted together), which the C3's USB Serial/JTAG does not
  # treat as a reset.
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> die 1 "{port}: {why}");
  # The USB device can still have boot output queued after the host opens
  # the port. Drain it before requesting any binary file bytes.
  s2 = quiet 12000 "Logger console did not become quiet" s;
  payload = payloadBytes Unit;
  s3 = readFile payload s2;
  _ = Serial.close s3;
  passLine "attached read" payload.

echoChunks payload start s =
  if start >= Bytes.len payload then s else
    part = sliceB start (Numeric.min 193 (Bytes.len payload - start)) payload;
    s2 = sendB part s;
    (back, s3) = receive (Bytes.len part) s2;
    if back != part then fail s3 "Echo mismatch at chunk starting at {start}" else echoChunks payload (start + 193) s3.

writeChunks payload start s =
  if start >= Bytes.len payload then s else
    part = sliceB start (Numeric.min 64 (Bytes.len payload - start)) payload;
    s2 = sendB (Bytes.concat [bytesFrom [Bytes.len part], part]) s;
    (ack, s3) = receive (Bytes.len part) s2;
    if ack != part then fail s3 "Write failed at {start}: {reprBytes ack}" else writeChunks payload (start + 64) s3.

check port image mode =
  _ = (if image == "" then esptool (esptoolArgv port "default_reset" "hard_reset" ["read_mac"]) else loadRam port image);
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> die 1 "{port}: {why}");
  (r1, s1) = until "FPR READY free_heap=" s;
  (heap, s2) = until "\n" s1;
  _ = print "Free heap at entry: {String.trim (Utf8.decodeReplace heap)}";
  payload = payloadBytes Unit;
  s3 = (if List.has mode ["write","read","exclusive"] then (r, t) = until (String.fromCode 6) s2; t else s2); # filesystem mounted; boot diagnostics have ended
  if mode == "echo" then
    # Each write forces reads spanning several 64-byte device buffers.
    s4 = echoChunks payload 0 s3; _ = Serial.close s4; passLine mode payload
  else if mode == "write" then
    s4 = writeChunks payload 0 (sendB (bytesOf "W") s3);
    (r, s5) = until "FPR DONE 0" (sendB (bytesFrom [0]) s4);
    _ = Serial.close s5; passLine mode payload
  else if mode == "exclusive" then
    (r, s4) = until "FPR DONE -17" (sendB (bytesOf "W") s3); # EEXIST
    _ = Serial.close s4; print "exclusive create PASS"
  else if mode == "read" then
    s4 = readFile payload s3; _ = Serial.close s4; passLine mode payload
  else
    (r, s4) = until "827204 [PASS]" s3; Serial.close s4.

modes = ["echo","write","read","exclusive","selfcheck"].
usage = "usage: fpr sol check_board.sol [-h] [--attach] port [image] \{echo,write,read,exclusive,selfcheck}".
help = usage + "\n\nValidate a RAM-loaded or flash-booted example over USB, using the esptool CLI.\n\n" +
  "positional arguments:\n  port\n  image       RAM image; omit to reset and boot installed firmware\n  \{echo,write,read,exclusive,selfcheck}\n\n" +
  "options:\n  -h, --help  show this help message and exit\n  --attach    read an already running logger without reset\n\n" +
  "environment:\n  ESPTOOL     the esptool command (default esptool.py)".
bad message = usageError usage "check_board.sol" message.

main argv =
  flags = List.filter (String.startsWith "-") argv;
  positional = List.filter (fn a -> not (String.startsWith "-" a)) argv;
  attach = List.has "--attach" flags;
  _ = (if List.has "-h" flags or List.has "--help" flags then _ = print help; Script.exit 0 else Unit);
  unknown = List.filter (fn f -> f != "--attach") flags;
  _ = (if unknown != [] then bad "unrecognized arguments: {strJoin " " unknown}" else Unit);
  (port, image, mode) = (case positional of
      [p, m] -> (p, "", m)
    | [p, i, m] -> (p, i, m)
    | [] -> bad "the following arguments are required: port, mode"
    | [p] -> bad "the following arguments are required: mode"
    | _ -> bad "unrecognized arguments: {strJoin " " (List.drop 3 positional)}");
  _ = (if not (List.has mode modes) then bad "argument mode: invalid choice: '{mode}' (choose from 'echo', 'write', 'read', 'exclusive', 'selfcheck')" else Unit);
  if attach then
    (if image != "" or mode != "read" then bad "--attach requires read mode with no RAM image" else attachRead port)
  else check port image mode.

>! main (args Unit).
