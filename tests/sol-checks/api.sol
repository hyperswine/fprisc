# Intent: a typed API is one definition with four ends -- the server's routes, the
# client the server makes for itself, and that client run natively and by Sol --
# and none may drift from another. examples/notes.fpr is the server and
# tests/api/calls.fpr the calls; this check fails when
# - the client the API answers is not tests/api/notes.fpr, which the calls use
#   (`fpr run examples/notes.fpr 8080 x.kvlog`, then GET /api/v1/client.fpr, to
#   make it again after a change that is meant)
# - the native or the Sol client reads another answer than tests/api/first.expected
# - a server killed without warning forgets a change it answered, a nonce, an
#   idempotency key or a used-up limit (again.expected, over the same store)
# - programs that ask for the same change at once get more than one
# - a change is answered that is not on disk, or is lost when the disk returns
# docs/2026-12-24-TYPED-WRITE-APIS.md
H = use "helpers".
E = use "std/encoding".
Ed = use "std/ed25519".
must ok why = if ok then Unit else error "api: {why}".

# the first four keys of RFC 8032's test vectors, saved as a page saves its own;
# the server is told of all but eve
people = [
  ("ada", "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"),
  ("bob", "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"),
  ("cy", "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"),
  ("eve", "f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5")].
keyFile work (name, hex) =
  seed = unwrap (E.fromHex hex); public = E.hex (Ed.publicKey seed);
  secret = E.base64 (unwrap (E.fromHex "302e020100300506032b657004220420") + seed);
  _ = writeNow "{work}/{name}.json" "\{\"v\":1,\"algorithm\":\"Ed25519\",\"name\":\"{name}\",\"public\":\"{public}\",\"private\":\"{secret}\"\}\n";
  "{name}={public}".
keyFiles work = List.map (fn (name, _) -> "{work}/{name}.json") people.

# a started server, once it says which port it was given
started : List String -> (Int, Child).
started argv = (line, child) = Child.expect "\n" 60000 (unwrap (Child.open argv)); text = String.trim (H.text (unwrap line));
  if String.startsWith "ready " text then (parseInt (String.slice text 6 (String.len text)), child)
  else _ = Child.kill child; error "api: {argv} said {text}, not its port".
get port path = ProcessResult code out err = H.call ["curl","-s","-i","--max-time","10","http://127.0.0.1:{port}{path}"] [] 15000;
  _ = must (code == 0) "GET {path}: {err}"; out.
bodyOf answer = at = strIndexOf "\r\n\r\n" answer; String.slice answer (at + 4) (String.len answer).

# one run of the calls: `host` is the start of its command
calls root work host mode port at = ("{mode}, {String.join " " host}", List.concat [host, [mode, "http://127.0.0.1:{port}", "{at}"], keyFiles work], "", [("FPR_HOME",root)], 100000).
said (name, code, out, err) = _ = must (code == 0) "{name}: exit {code}\n{out}{err}"; out.
golden root name (label, code, out, err) = want = readPath "{root}/tests/api/{name}.expected";
  must (code == 0 and out == want) "{label}: exit {code}, it said\n{out}{err}\nwant\n{want}".

# `before` calls a server that is then killed, and `after` the one started over its store
round : unsafe (String, String, String, List String) -> (String, List String, List String) -> Unit.
round (root, work, server, names) (side, before, after) =
  serve = List.append [server, "0", "{work}/{side}.kvlog"] names;
  (port, child) = started serve;
  client = bodyOf (get port "/api/v1/client.fpr");
  _ = must (client == readPath "{root}/tests/api/notes.fpr") "the client the API makes is not tests/api/notes.fpr:\n{client}";
  # a signed request is good for five minutes
  at = timeNow Unit;
  _ = List.map (golden root "first") (H.parallel 1 [calls root work before "first" port at]);
  page = get port "/";
  _ = must (String.contains "Notes (6)" page and String.contains "bob" page) "the page does not show what the API changed: {page}";
  _ = Child.kill child;
  (port2, child2) = started serve;
  _ = List.map (golden root "again") (H.parallel 1 [calls root work after "again" port2 at]);
  _ = Child.kill child2; Unit.

# waits, at most this many half seconds, for a file to hold the text
holds : unsafe Int -> String -> String -> Bool.
holds tries text path = ProcessResult code _ _ = H.call ["grep","-q","-F",text,path] [] 5000;
  if code == 0 then True else (if tries <= 0 then False else (_ = Sys.sleepUs 500000; holds (tries - 1) text path)).

# eight programs at once with one idempotency key, then a store that is a folder for a while
trouble : unsafe (String, String, String, List String) -> List String -> Unit.
trouble (root, work, server, names) native =
  store = "{work}/trouble.kvlog"; serve = List.append [server, "0", store] names; at = timeNow Unit;
  (port, child) = started serve;
  same = List.map said (H.parallel 8 (List.map (fn i -> calls root work native "race" port at) (List.range 1 8)));
  _ = must (List.map (fn out -> out == "one of many: 1 from all of us by cy, red\n") same == List.map (fn _ -> True) same) "eight at once: {same}";
  _ = must (String.contains "\"total\":1" (get port "/api/v1/notes")) "eight at once made more than one note";
  run = fn argv -> (ProcessResult code _ err = H.call argv [] 5000; must (code == 0) "{argv}: {err}");
  unsaved = fn u -> String.trim (String.join "" (List.map said (H.parallel 1 [calls root work native "unsaved" port at])));
  refusal = "unsaved: failed, the store cannot be written: the change, if there was one, is not saved yet (503)";
  _ = run ["mv", store, "{store}.away"]; _ = run ["mkdir", store];
  first = unsaved Unit; second = unsaved Unit;
  _ = must (first == refusal and second == refusal) "with no store: {first}, then {second}";
  _ = run ["rmdir", store]; _ = run ["mv", "{store}.away", store];
  # it is tried again every second, with nobody asking
  _ = must (holds 60 "kept?" store) "the store came back, and half a minute later the change is not in it";
  _ = Child.kill child;
  (port2, child2) = started serve;
  notes = get port2 "/api/v1/notes?order=Oldest";
  _ = must (String.contains "\"total\":2" notes and String.contains "kept?" notes) "the change made with no store was lost: {notes}";
  after = String.trim (String.join "" (List.map said (H.parallel 1 [calls root work native "unsaved" port2 at])));
  _ = must (after == "unsaved: 2 kept? by cy, red") "asked again once it is saved: {after}";
  _ = Child.kill child2; Unit.

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-api"; fpr = "{root}/fpr";
  build = fn (source, name) -> (name, [fpr,"build","{root}/{source}","-o","{work}/{name}"], "", [("FPR_HOME",root)], 280000);
  _ = List.map said (H.parallel 2 (List.map build [("examples/notes.fpr","notes"),("tests/api/calls.fpr","calls")]));
  names = List.take 3 (List.map (keyFile work) people);
  native = ["{work}/calls"]; sol = [fpr,"sol","{root}/tests/api/calls.fpr"];
  all = (root, work, "{work}/notes", names);
  _ = round all ("native", native, sol);
  _ = round all ("sol", sol, native);
  _ = trouble all native;
  print "api: a generated client, native and in Sol: the same answers, once each, over a crash, a race and a missing store PASS".
>! main Unit.
