# Intent: what std/txn/durable promises, for a real program, a real file and a
# real kill. examples/bookings.fpr sells a seat: it holds the seat, charges the
# card and mails the ticket, each by a command it runs. Here that command kills
# the program (SIGKILL) at every such call, just before it does its work and just
# after, and then kills the next run, the one that cleans up, at each of its calls
# too. However it went, the seat must end sold, with one charge and one ticket, or
# given back, with neither, and then it can be sold to the next customer. Fails
# when an act is lost, done twice, or left with nobody paying for it, when a
# customer who was told yes has no seat, when a later sale is taken for this one
# (cat's, with an id that was used before), and when a seat is sold that the
# theatre did not give us (dan's).
# tests/base/txndurable.fpr does the same without processes, also at each write,
# and tests/std/txndurable.fpr cuts the file at every byte.
# docs/2026-12-24-DURABLE-TRANSACTIONS.md
H = use "helpers".
must ok why = if ok then Unit else error "txn-durable: {why}".

# The theatre, the bank and the post: a folder for each seat we have, a file for
# each charge and mail, and what was done, in order, in `log`. STOP="N before" and
# "N after" say at which call, counted over all runs, the caller is killed. It is
# a shell script because it needs the caller's process number, $PPID.
outside = String.join "\n" [
  "#!/bin/sh",
  "cd \"$WORLD\" || exit 9",
  "echo \"$*\" >> calls; n=$(($(wc -l < calls)))",
  "if [ \"$STOP\" = \"$n before\" ]; then kill -9 $PPID; exit 9; fi",
  "new() ( [ -e \"$1\" ] || (: > \"$1\"; echo \"$2\" >> log) )",
  "case $1 in",
  "  hold) mkdir \"seat-$2\" 2> /dev/null && echo \"hold $2\" >> log ;;",
  "  free) [ ! -d \"seat-$2\" ] || (rmdir \"seat-$2\" && echo \"free $2\" >> log) ;;",
  "  charge) new \"id-$2\" \"charge $3\" ;;",
  "  charged) [ -e \"id-$2\" ] ;;",
  "  mail) new \"id-$2\" \"mail $3 $4\" ;;",
  "  *) exit 9 ;;",
  "esac",
  "code=$?",
  "if [ \"$STOP\" = \"$n after\" ]; then kill -9 $PPID; exit 9; fi",
  "exit $code", ""].

# a run of the program in its own folder, told where to stop ("" for nowhere)
run work words (dir, stop) = ("{dir} [{stop}]", List.append ["{work}/bookings", "{dir}/store.kvlog", "{work}/outside"] words,
  "", [("WORLD",dir),("STOP",stop)], 60000).
# every place to stop in the `n` calls after the first `from`
stops from n = List.concat (List.map (fn k -> ["{from + k} before", "{from + k} after"]) (List.range 1 n)).

sold = ["hold 12A", "charge ann", "mail ann 12A"].
resold = ["hold 12A", "charge bob", "mail bob 12A"].
another = ["hold 13B", "charge cat", "mail cat 13B"].

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-txn-durable";
  jobs = (n = H.cpus Unit / 2; if n < 1 then 1 else n);
  sh argv = (ProcessResult code out err = H.call argv [] 60000; _ = must (code == 0) "{argv}: {err}"; out);
  lines path = List.filter (fn l -> l != "") (String.lines (sh ["cat", path]));
  _ = H.writeFile "{work}/outside" (unwrap (Utf8.encode outside)) >>
      sh ["chmod", "+x", "{work}/outside"];
  ProcessResult built _ why = H.call ["{root}/fpr","build","{root}/examples/bookings.fpr","-o","{work}/bookings"] [("FPR_HOME",root)] 280000;
  _ = must (built == 0) "the example does not build:\n{why}";
  # ann buys, and the program is killed at each of its three calls
  first = List.map (fn (i, stop) -> ("{work}/a{i}", stop)) (List.zip (List.range 0 6) ("" :: stops 0 3));
  _ = sh (List.append ["mkdir"] (List.map (fn (dir, _) -> dir) first)) >>
      sh (List.append ["mkdir"] (List.map (fn (dir, _) -> "{dir}/seat-14C") first));
  bought = List.map (fn ((dir, stop), (_, code, out, err)) ->
      (_ = must ((code == 0) == (stop == "")) "{dir} [{stop}]: exit {code}\n{out}{err}"; (dir, String.contains "booked 12A for ann" out)))
    (List.zip first (H.parallel jobs (List.map (run work ["book","12A","ann"]) first)));
  # each of these is cleaned up, killed at each call of that; a third call there
  # would be one this check does not kill at, so there may be none
  second = List.concat (List.map (fn (dir, told) -> (n = List.len (lines "{dir}/calls");
      List.map (fn (j, stop) -> ("{dir}-{j}", stop, dir, told)) (List.zip (List.range 0 6) ("" :: stops n 3)))) bought);
  _ = List.map (fn (dir, _, from, _) -> sh ["cp","-R",from,dir]) second;
  third n = ["{n} before", "{n} after"];
  cleaned = List.map (fn ((dir, stop, from, _), (_, code, out, err)) -> (n = List.len (lines "{from}/calls");
      must (code == 0 or not (List.has stop (third (n + 3)))) "{dir} [{stop}]: a third call: {lines "{dir}/calls"}"; code != 0))
    (List.zip second (H.parallel jobs (List.map (fn (dir, stop, _, _) -> run work ["who","12A"] (dir, stop)) second)));
  # whatever is left is cleaned up in peace, bob asks for the same seat and cat
  # for another
  all = List.append bought (List.map (fn (dir, _, _, told) -> (dir, told)) second);
  calm words = List.map (fn (l, code, out, err) -> (_ = must (code == 0 and err == "") "{l}: exit {code}\n{out}{err}"; String.trim out))
    (H.parallel jobs (List.map (fn (dir, _) -> run work words (dir, "")) all));
  owners = calm ["who","12A"]; bobs = calm ["book","12A","bob"]; cats = calm ["book","13B","cat"];
  _ = must (List.all (fn cat -> cat == "booked 13B for cat") cats) "cat was told {cats}";
  dans = calm ["book","14C","dan"];
  _ = must (List.all (fn dan -> dan == "not booked: the hold was refused") dans) "dan was told {dans}";
  ends = List.map (fn ((dir, told), (who, bob)) -> (log = lines "{dir}/log"; was = fn acts -> log == List.append acts another;
      anns = who == "12A: ann" and bob == "not booked: 12A is ann's" and was sold;
      free = who == "12A: free" and bob == "booked 12A for bob" and (was resold or was (List.append ["hold 12A", "free 12A"] resold));
      _ = must (anns or (free and not told)) "{dir}: told {told}, then '{who}', then '{bob}'; outside {log}, asked {lines "{dir}/calls"}";
      anns)) (List.zip all (List.zip owners bobs));
  killed = List.len (List.filter (fn k -> k) cleaned);
  yes = List.len (List.filter (fn k -> k) ends);
  must (killed > 0 and yes > 0 and yes < List.len ends) "nothing was tried: {killed} killed while cleaning up, {yes} of {List.len ends} sold" >>
  print "txn-durable: killed at each of 6 moments of a sale, and at {killed} of the clean-up: {yes} sales kept, {List.len ends - yes} taken back PASS".
>! main Unit.
