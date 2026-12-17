# check_journal.sol: append three records to the test journal and check
# ordered replay across reset. The Sol port of check_journal.py
# (29 November 2026). From this directory:
#
#   fpr sol check_journal.sol PORT JOURNAL_RAM_IMAGE
#
# esptool RAM-loads the image twice (ESPTOOL names the command; see
# check_board.sol). check_power uses `replay`.
# Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.
CB = use "./check_board".

# RAM-load the image and wait for the mounted journal's ACK
boot port image =
  _ = CB.loadRam port image;
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> CB.die 1 "{port}: {why}");
  (r1, s1) = CB.until "FPR READY free_heap=" s;
  (heap, s2) = CB.until "\n" s1;
  _ = print "Entry heap {String.trim (Utf8.decodeReplace heap)}";
  (r2, s3) = CB.until (String.fromCode 6) s2;
  s3.

# The journal's records in order and whether it reports a healthy tail
# (ACK) or a damaged suffix (NAK).
replayHealth s = replayGo [] (CB.sendB (CB.bytesOf "L") s).
replayGo records s =
  (length, s2) = CB.receive 1 s;
  if length == CB.bytesFrom [0] then
    (status, s3) = CB.receive 1 s2;
    if status != CB.bytesFrom [6] and status != CB.bytesFrom [21] then CB.fail s3 "Invalid journal status {CB.reprBytes status}"
    else ((List.rev records, status == CB.bytesFrom [6]), s3)
  else
    n = (case Bytes.u8 0 length of Some v -> v | None -> 0 - 1);
    if n < 0 or n > 64 then CB.fail s2 "Invalid record length {CB.reprBytes length}" else
      (record, s3) = CB.receive n s2;
      if Bytes.len record != n then CB.fail s3 "Incomplete replay" else replayGo (record :: records) s3.
# replay that insists on a healthy journal
replay s =
  ((records, healthy), s2) = replayHealth s;
  if not healthy then CB.fail s2 "Journal reports damaged suffix" else (records, s2).

samples = [CB.bytesFrom (CB.upto 64), Bytes.concat [CB.bytesFrom [0, 255], CB.bytesOf "FP-RISC"], CB.bytesOf "x"].

appendAll items s = case items of
    [] -> s
  | payload :: rest ->
      s2 = CB.sendB (Bytes.concat [CB.bytesOf "A", CB.bytesFrom [Bytes.len payload], payload]) s;
      (ack, s3) = CB.receive 1 s2;
      if ack != CB.bytesFrom [6] then CB.fail s3 "Append failed" else appendAll rest s3.

check port image =
  s = boot port image;
  (before, s2) = replay s;
  expected = List.append before samples;
  s3 = appendAll samples s2;
  (after, s4) = replay s3;
  s5 = (if after != expected then CB.fail s4 "Replay mismatch" else s4);
  # an incomplete frame, then the reset of the second boot
  s6 = CB.sendB (Bytes.concat [CB.bytesOf "A", CB.bytesFrom [64], CB.bytesOf "incomplete"]) s5;
  _ = Serial.close s6;
  t = boot port image;
  (again, t2) = replay t;
  t3 = (if again != expected then CB.fail t2 "Replay mismatch after reset" else t2);
  _ = Serial.close t3;
  print "PASS: acknowledged records survived reset during an incomplete serial frame".

usage = "usage: fpr sol check_journal.sol [-h] port image".
help = usage + "\n\nAppend three records to the test journal and check ordered replay across reset.\n\n" +
  "positional arguments:\n  port\n  image       journal RAM image\n\noptions:\n  -h, --help  show this help message and exit\n\n" +
  "environment:\n  ESPTOOL     the esptool command (default esptool.py)".

main argv =
  _ = (if List.has "-h" argv or List.has "--help" argv then _ = print help; Script.exit 0 else Unit);
  case argv of
    [port, image] -> (if String.startsWith "-" port or String.startsWith "-" image then CB.usageError usage "check_journal.sol" "unrecognized arguments: {strJoin " " argv}" else check port image)
  | [] -> CB.usageError usage "check_journal.sol" "the following arguments are required: port, image"
  | [p] -> CB.usageError usage "check_journal.sol" "the following arguments are required: image"
  | _ -> CB.usageError usage "check_journal.sol" "unrecognized arguments: {strJoin " " (List.drop 2 argv)}".

>! main (args Unit).
