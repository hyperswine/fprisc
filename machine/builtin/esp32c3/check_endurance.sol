# check_endurance.sol: RAM-load the Builtin endurance workload and measure two
# hours without reset. The Sol port of check_endurance.py (29 November 2026).
# From this directory:
#
#   fpr sol check_endurance.sol PORT IMAGE [--seconds N]
#
# esptool RAM-loads the image (ESPTOOL names the command; see check_board.sol).
# Exit status: 0 pass, 1 failure, 2 usage.
unsafe program.
CB = use "./check_board".

digitsOnly t = t != "" and List.all (fn c -> c >= 48 and c <= 57) (String.codes t).
isSpace c = c == 32 or (c >= 9 and c <= 13).
# Python's bytes.strip(): ASCII whitespace off both ends
stripText t =
  n = String.len t;
  first = List.fold (fn acc i -> if acc < 0 and not (isSpace (String.at t i)) then i else acc) (0 - 1) (CB.upto n);
  last = List.fold (fn acc i -> if not (isSpace (String.at t i)) then i else acc) (0 - 1) (CB.upto n);
  if first < 0 then "" else String.slice t first (last + 1).
rstripText t =
  n = String.len t;
  last = List.fold (fn acc i -> if not (isSpace (String.at t i)) then i else acc) (0 - 1) (CB.upto n);
  String.slice t 0 (last + 1).

# "FPR STATS G blocks=B live=L peak=P heap=H minheap=M stack=S", the whole
# stripped line: Some [G, B, L, P, H, M, S]
fieldNames = ["blocks","live","peak","heap","minheap","stack"].
parseStats line =
  words = String.split 32 (stripText line);
  case words of
    "FPR" :: "STATS" :: group :: rest ->
      if List.len rest != 6 or not (digitsOnly group) then None else
        values = List.map (fn pair -> (name, word) = pair;
            prefix = name + "=";
            if String.startsWith prefix word and digitsOnly (String.slice word (String.len prefix) (String.len word))
            then parseInt (String.slice word (String.len prefix) (String.len word)) else 0 - 1) (List.zip fieldNames rest);
        if List.any (fn v -> v < 0) values then None else Some (parseInt group :: values)
  | _ -> None.

# "" when a checkpoint is consistent with the expected group
checkpointProblem index fields = case fields of
    [group, blocks, live, peak, heap, minheap, stack] ->
      if group != index or not (0 < live and live <= peak and peak <= 8192 and 0 < minheap and minheap <= heap and stack > 0) then "Invalid checkpoint" else ""
  | _ -> "Invalid checkpoint".

pad3 n = if n < 10 then "00{n}" else if n < 100 then "0{n}" else "{n}".
# seconds with three decimals, from milliseconds
secondsText ms = "{ms / 1000}.{pad3 (ms % 1000)}".

# The next checkpoint line within 90 s; other lines are printed and skipped.
nextCheckpoint deadline s =
  left = deadline - CB.nowMs Unit;
  if left <= 0 then CB.fail s "No device checkpoint within 90 seconds" else
    (r, s2) = Serial.expect "\n" left s;
    case r of
      Err why -> (if CB.nowMs Unit >= deadline then CB.fail s2 "No device checkpoint within 90 seconds" else CB.fail s2 "serial port: {why}")
    | Ok data ->
        text = CB.textOf data;
        _ = print (Utf8.decodeReplace (CB.bytesOf (rstripText text)));
        (case parseStats text of
          Some fields -> (fields, s2)
        | None -> if String.contains "PANIC" text or String.contains "FPR DONE" text or String.contains "FPR READY" text
                  then CB.fail s2 "Device exited or restarted" else nextCheckpoint deadline s2).

# start: the monotonic millisecond of the first checkpoint (-1 before it)
measure seconds index start baseline s =
  (fields, s2) = nextCheckpoint (CB.nowMs Unit + 90000) s;
  problem = checkpointProblem index fields;
  if problem != "" then CB.fail s2 problem else
    group = fields ! 0;
    now = CB.nowMs Unit;
    residency = [fields ! 1, fields ! 2, fields ! 4];
    (start2, baseline2) = (if start < 0 then (now, residency) else (start, baseline));
    s3 = (if start >= 0 and residency != baseline then
            CB.fail s2 "Residency changed from ({baseline ! 0}, {baseline ! 1}, {baseline ! 2})" else s2);
    elapsed = now - start2;
    _ = print "checkpoint={group} elapsed_s={secondsText elapsed}";
    if elapsed >= seconds * 1000 then _ = Serial.close s3; print "PASS: {group + 1} checkpoints"
    else measure seconds (index + 1) start2 baseline2 s3.

check port image seconds =
  _ = CB.loadRam port image;
  s = (case Serial.open port 115200 of Ok p -> p | Err why -> CB.die 1 "{port}: {why}");
  (r1, s1) = CB.until "FPR READY free_heap=" s;
  (heap, s2) = CB.until "\n" s1;
  _ = print "Entry heap {String.trim (Utf8.decodeReplace heap)}";
  measure seconds 0 (0 - 1) [] s2.

usage = "usage: fpr sol check_endurance.sol [-h] [--seconds SECONDS] port image".
help = usage + "\n\nRAM-load the Builtin endurance workload and measure two hours without reset.\n\n" +
  "positional arguments:\n  port\n  image\n\noptions:\n  -h, --help           show this help message and exit\n  --seconds SECONDS    (default 7200)\n\n" +
  "environment:\n  ESPTOOL     the esptool command (default esptool.py)".
bad message = CB.usageError usage "check_endurance.sol" message.

# (positional, seconds text)
parseArgs argv positional seconds = case argv of
    [] -> (List.rev positional, seconds)
  | a :: rest ->
      if a == "-h" or a == "--help" then CB.helpExit help
      else if a == "--seconds" then (case rest of v :: more -> parseArgs more positional v | [] -> bad "argument --seconds: expected one argument")
      else if String.startsWith "--seconds=" a then parseArgs rest positional (String.slice a 10 (String.len a))
      else if String.startsWith "-" a and a != "-" and not (digitsOnly (String.slice a 1 (String.len a))) then bad "unrecognized arguments: {a}"
      else parseArgs rest (a :: positional) seconds.

main argv =
  (positional, secondsText0) = parseArgs argv [] "7200";
  seconds = (case Try.parseInt (String.trim secondsText0) of Ok n -> n | Err e -> bad "argument --seconds: invalid int value: '{secondsText0}'");
  case positional of
    [port, image] -> (if seconds <= 0 then bad "duration must be positive" else check port image seconds)
  | [] -> bad "the following arguments are required: port, image"
  | [p] -> bad "the following arguments are required: image"
  | _ -> bad "unrecognized arguments: {strJoin " " (List.drop 2 positional)}".

>! main (args Unit).
