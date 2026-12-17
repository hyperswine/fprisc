# check_power.sol: compare a flash-booted journal with a host witness across
# physical power removal. The Sol port of check_power.py (29 November 2026).
# From this directory:
#
#   fpr sol check_power.sol arm PORT WITNESS [--max-records N]
#   fpr sol check_power.sol verify PORT WITNESS
#
# Both attach to the running journal without a reset (no esptool). `arm`
# creates WITNESS (refusing an existing file), appends acknowledged records
# until the serial connection is lost, and records each send and ACK there.
# `verify` checks the journal against the witness after power returns.
# Exit status: 0 pass (or arm ended by the lost connection), 1 failure, 2 usage.
unsafe program.
CB = use "./check_board".
CJ = use "./check_journal".
J = use "std/jsondoc".

# Attach without a reset and drain the console until it is quiet (see
# check_board.sol's attachRead on DTR/RTS).
attach port =
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> CB.die 1 "{port}: {why}");
  CB.quiet 10000 "Console did not become quiet" s.

# SHA-256 over each record as a length byte and its bytes
digest records = CB.sha256Hex (Bytes.concat (List.concat (List.map (fn item -> [CB.bytesFrom [Bytes.len item], item]) records))).

sample runId index = Bytes.concat [CB.bytesOf "C3POWER", runId, Bytes.putU32le index].

# the witness header: Python's json.dumps of [count, digest, run id hex]
header count fingerprint runIdHex = "[{count}, \"{fingerprint}\", \"{runIdHex}\"]".

# eight random bytes as hex (Python used secrets.token_bytes)
randomHex u = case Proc.runNow (ProcessSpec ["od","-An","-N8","-tx1","/dev/urandom"] "" [] "" 0) of
    Ok (ProcessResult 0 out err) -> (case strJoin "" (String.words out) of h -> if String.len h == 16 then h else CB.die 1 "od gave '{out}'")
  | Ok (ProcessResult code out err) -> CB.die 1 "od exited {code}: {err}"
  | Err why -> CB.die 1 "od: {why}".

note path line = appendNow path "{line}\n".

lost s = _ = Serial.close s; print "Serial connection lost. Reconnect power and run verify.".

# Wait out the incomplete frame until the port fails.
waitForLoss s =
  (r, s2) = Serial.read 1 250 s;
  case r of
    Ok b -> if Bytes.len b != 0 then CB.fail s2 "Unexpected response to incomplete frame" else waitForLoss s2
  | Err why -> Serial.close s2.

armGo path runId maxRecords index s =
  if index >= maxRecords then
    # Keep a frame incomplete so a late physical power removal cannot
    # consume the rest of a small dedicated journal.
    (w, s2) = Serial.write (Bytes.concat [CB.bytesOf "A", CB.bytesFrom [64], CB.bytesOf "partial"]) s;
    (case w of
      Err why -> CB.fail s2 "serial port: {why}"
    | Ok u -> _ = print "Append limit reached. Remove C3 power during the incomplete frame."; waitForLoss s2)
  else
    item = sample runId index;
    _ = note path "send {index}";
    (w, s2) = Serial.write (Bytes.concat [CB.bytesOf "A", CB.bytesFrom [Bytes.len item], item]) s;
    (r, s3) = (case w of Ok u -> CB.receiveResult 1 s2 | Err why -> (Err why, s2));
    case r of
      Err why -> if index == 0 then CB.fail s3 "serial port: {why}" else lost s3
    | Ok status ->
        if status != CB.bytesFrom [6] then CB.fail s3 "Missing ACK for {index}, response {CB.reprBytes status}" else
          _ = note path "ack {index}";
          _ = (if index == 0 then print "First ACK recorded. Remove C3 power while appends continue." else Unit);
          _ = Sys.sleepUs 100000;
          armGo path runId maxRecords (index + 1) s3.

arm port path maxRecords =
  runIdHex = randomHex Unit;
  runId = unwrap (Hex.decode runIdHex);
  s = attach port;
  (initial, s2) = CJ.replay s;
  case CB.createFileNow path (CB.bytesOf "{header (List.len initial) (digest initial) runIdHex}\n") of
    Err why -> CB.fail s2 "{path}: {why}"
  | Ok u -> armGo path runId maxRecords 0 s2.

# The witness events in order: Ok (sent, acked) or Err.
witnessCounts events = List.fold (fn acc entry -> case acc of
    Err e -> Err e
  | Ok (sent, acked) ->
      if entry == "send {sent}" and sent == acked then Ok (sent + 1, acked)
      else if entry == "ack {acked}" and sent == acked + 1 then Ok (sent, acked + 1)
      else Err "Inconsistent host witness") (Ok (0, 0)) events.

# The witness file's text: Ok (count, fingerprint, run id hex, sent, acked)
parseWitness text = case String.lines text of
    [] -> Err "Empty host witness"
  | first :: events -> (case J.parse first of
      Ok (J.JArr [J.JNum count, J.JStr fingerprint, J.JStr runIdHex]) ->
        (case witnessCounts events of
          Err e -> Err e
        | Ok (sent, acked) -> if acked == 0 then Err "No acknowledged test record" else Ok (count, fingerprint, runIdHex, sent, acked))
    | _ -> Err "Malformed host witness header").

# The decision on the replayed journal: Ok (appended count) or Err; the
# caller repairs a damaged tail when Ok and not healthy.
judge count fingerprint runIdHex sent acked records healthy =
  if List.len records < count or digest (List.take count records) != fingerprint then Err "Original journal prefix changed" else
    appended = List.drop count records;
    n = List.len appended;
    runId = (case Hex.decode runIdHex of Ok b -> b | Err e -> Bytes.empty Unit);
    if not (acked <= n and n <= sent) then Err "Expected {acked} to {sent} test records, got {n}"
    else if appended != List.map (sample runId) (CB.upto n) then Err "Unexpected record contents or ordering"
    else if not healthy and (n != acked or sent != acked + 1) then Err "Damaged suffix outside the single interrupted append"
    else Ok n.

passLine count acked n healthy = "PASS: {count} prior records, {acked} acknowledged, {n} recovered, repaired={if healthy then "False" else "True"}".

verify port path =
  text = (case CB.readFileBytes path of Ok b -> Utf8.decodeReplace b | Err why -> CB.die 1 "{path}: {why}");
  (count, fingerprint, runIdHex, sent, acked) = (case parseWitness text of Ok w -> w | Err why -> CB.die 1 why);
  s = attach port;
  ((records, healthy), s2) = CJ.replayHealth s;
  case judge count fingerprint runIdHex sent acked records healthy of
    Err why -> CB.fail s2 why
  | Ok n ->
      s5 = (if healthy then s2 else
              s3 = CB.sendB (CB.bytesOf "R") s2;
              (ack, s4) = CB.receive 1 s3;
              (if ack != CB.bytesFrom [6] then CB.fail s4 "Damaged-tail recovery failed" else
                 (again, t) = CJ.replay s4;
                 if again != records then CB.fail t "Damaged-tail recovery failed" else t));
      _ = Serial.close s5;
      print (passLine count acked n healthy).

usage = "usage: fpr sol check_power.sol [-h] [--max-records MAX_RECORDS] \{arm,verify} port witness".
help = usage + "\n\nCompare a flash-booted journal with a host witness across physical power removal.\n\n" +
  "positional arguments:\n  \{arm,verify}\n  port\n  witness\n\noptions:\n  -h, --help            show this help message and exit\n  --max-records MAX_RECORDS   (default 128)".
bad message = CB.usageError usage "check_power.sol" message.

digitsOnly t = t != "" and List.all (fn c -> c >= 48 and c <= 57) (String.codes t).
parseArgs argv positional maxText = case argv of
    [] -> (List.rev positional, maxText)
  | a :: rest ->
      if a == "-h" or a == "--help" then CB.helpExit help
      else if a == "--max-records" then (case rest of v :: more -> parseArgs more positional v | [] -> bad "argument --max-records: expected one argument")
      else if String.startsWith "--max-records=" a then parseArgs rest positional (String.slice a 14 (String.len a))
      else if String.startsWith "-" a and a != "-" and not (digitsOnly (String.slice a 1 (String.len a))) then bad "unrecognized arguments: {a}"
      else parseArgs rest (a :: positional) maxText.

main argv =
  (positional, maxText) = parseArgs argv [] "128";
  maxRecords = (case Try.parseInt (String.trim maxText) of Ok n -> n | Err e -> bad "argument --max-records: invalid int value: '{maxText}'");
  case positional of
    [mode, port, witness] ->
      if mode != "arm" and mode != "verify" then bad "argument mode: invalid choice: '{mode}' (choose from 'arm', 'verify')"
      else if maxRecords < 1 then bad "max-records must be positive"
      else if mode == "arm" then arm port witness maxRecords
      else verify port witness
  | _ -> if List.len positional > 3 then bad "unrecognized arguments: {strJoin " " (List.drop 3 positional)}"
         else bad "the following arguments are required: {strJoin ", " (List.drop (List.len positional) ["mode","port","witness"])}".

>! main (args Unit).
