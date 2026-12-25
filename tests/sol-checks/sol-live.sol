# Intent: std/live has two servers, the compiled one (std/live.fpr) and Sol's
# (sol/lib/live.sol), and an app must not be able to tell which one runs it. This
# check runs the same programs on both, against the same clients:
# - counter: a Sol script over the library (sol/examples/live-counter.sol); a
#   frame the codec refuses changes nothing
# - room: examples/room.fpr from Sol, then compiled, then from Sol again over ONE
#   store: sessions, After, a subscription, patches, Quit, and a durable count
#   each server goes on with from where the other left it
# - parts: tests/mvu/liveparts.fpr on both at once: routes, titles, statuses and
#   every other command. Both must give the transcript in live/parts.expected,
#   and rebuild the same model from their own journals
# The websocket half needs Node's built-in WebSocket (Node 22). Without it (the CI
# container) the two servers' pages are still compared, and the check says so.
# docs/2026-12-15-UNIFIED-MVU-DRIVERS-PROPOSAL.md
H = use "helpers".
must ok why = if ok then Unit else error "sol-live: {why}".

# the next line a server prints
said child = (line, next) = Child.expect "\n" 60000 child; (String.trim (H.text (unwrap line)), next).
# a started server, once it says which port it was given
started : List String -> (Int, Child).
started argv = (line, child) = said (unwrap (Child.open argv));
  if String.startsWith "ready " line then (parseInt (String.slice line 6 (String.len line)), child)
  else _ = Child.kill child; error "sol-live: {argv} said {line}, not its port".
ended name child = status = Child.wait 10000 child; must (status == Ok 0) "{name}: it ended with {status}".

get port path = ProcessResult code out err = H.call ["curl","-s","-i","--max-time","10","http://127.0.0.1:{port}{path}"] [] 15000;
  _ = must (code == 0) "GET {path}: {err}"; out.
# a client's run against a port, and what it has to answer
client root script (name, port, _) = (name, ["node","{root}/tests/sol-checks/live/{script}.mjs","{port}"], "", [], 60000).
answered ((name, _, want), (_, code, out, err)) = must (code == 0 and String.trim out == String.trim want) "{name}: exit {code}, it said\n{out}{err}\nwant\n{want}".

# one stay in the room, from whatever count the store holds
stay : unsafe String -> List String -> Int -> Unit.
stay root argv start =
  (port, child) = started argv;
  _ = must (String.contains "Count {start}<" (get port "/")) "room: the first page does not show the stored count, {start}";
  room = ("room, from {start}", port, "{start}: a joined, a sees 2 online, 5 more on b, 100 more later, ticker ticks, ticker stopped, a sees 1 online, the server stopped; snapshot, slots, splices");
  _ = List.map answered (List.zip [room] (H.parallel 1 [client root "room" room]));
  ended "room, from {start}" child.

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-sol-live"; fpr = "{root}/fpr";
  # no node at all is the same as a Node without WebSocket
  hasWs = (case Proc.runNow (ProcessSpec ["node","-e","process.stdout.write(typeof WebSocket)"] "" [] "" 10000) of
      Ok (ProcessResult nc no _) -> nc == 0 and no == "function"
    | Err _ -> False);
  build = fn name -> (name, [fpr,"build","{root}/{name}.fpr","-o","{work}/{if name == "examples/room" then "room" else "parts"}"], "", [("FPR_HOME",root)], 280000);
  _ = List.map (fn (name, code, out, err) -> must (code == 0) "{name}: {out}{err}") (H.parallel 2 (List.map build ["examples/room","tests/mvu/liveparts"]));
  parts = fn side -> ["0","{work}/{side}.kvlog","{work}/{side}.txt"];
  (counterPort, counter) = started [fpr,"sol","{root}/sol/examples/live-counter.sol","0","{work}/counter.kvlog"];
  (solPort, sol) = started (List.append [fpr,"sol","{root}/tests/mvu/liveparts.fpr"] (parts "sol"));
  (nativePort, native) = started ("{work}/parts" :: parts "native");
  shown = get counterPort "/";
  _ = must (String.contains "Count 0" shown and String.contains "__LV__" shown and String.contains "WebSocket" shown) "GET / is not the std/live page";
  # an address's first paint, without a script: the same document but for the server's own headers
  body = fn port path -> (text = get port path; at = strIndexOf "<!doctype" text; (String.slice text 9 12, String.slice text at (String.len text)));
  _ = List.map (fn (path, status) -> (code, page) = body solPort path;
        _ = must ((code, page) == body nativePort path) "GET {path}: Sol and native answer different pages";
        must (code == status) "GET {path}: status {code}, want {status}")
      [("/","200"),("/first?q=1","200"),("/missing/here","404")];
  if not hasWs then
    _ = Child.kill counter; _ = Child.kill sol; _ = Child.kill native;
    print "sol-live: the same pages from Sol and native; no Node WebSocket here, so the websocket half was skipped"
  else
    transcript = readPath "{root}/tests/sol-checks/live/parts.expected";
    count = ("counter", counterPort, "0 5 15 0");
    both = [("parts, Sol", solPort, transcript), ("parts, native", nativePort, transcript)];
    runs = H.parallel 3 (client root "counter" count :: List.map (client root "parts") both);
    _ = Child.kill counter;
    _ = List.map answered (List.zip (count :: both) runs);
    _ = over work "sol" sol;
    _ = over work "native" native;
    store = "{work}/room.kvlog"; script = [fpr,"sol","{root}/examples/room.fpr","0",store];
    _ = stay root script 0;
    _ = stay root ["{work}/room","0",store] 105;
    _ = stay root script 210;
    print "sol-live: one app from Sol and compiled: the same pages, transcript and replayed model, and one durable count between them PASS".
# the parts app after Quit: its journal gives its model back, its file is
# written, and twenty changes inside one window of a field were a few records
over work side child =
  (stopped, child2) = said child; (replayed, child3) = said child2;
  _ = must (stopped == "stopped" and replayed == "replayed: count 21, 1 here, said asked, 200 True, second, saved, not saved, mirrored seen, refused 1") "parts, {side}: {stopped}, {replayed}";
  _ = ended "parts, {side}" child3;
  _ = must (readPath "{work}/{side}.txt" == "kept") "parts, {side}: WriteFile";
  counts = List.filter (String.contains "\"model.count\"") (String.lines (readPath "{work}/{side}.kvlog"));
  must (List.len counts < 10 and String.contains "\"v\":21\}" (String.join "" (List.take 1 (List.rev counts)))) "parts, {side}: the throttled field was written {List.len counts} times".
>! main Unit.
