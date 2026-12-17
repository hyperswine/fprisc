# Reject repository-owned Python/shell files, including extensionless launchers.
profile sol, effects.
Ops = use "../sol/lib/ops".

gitQuery : List String -> String | effect Ops.Process.
gitQuery argv =
  case perform Ops.Process.run (ProcessSpec argv "" [] "" 0) of
    Ok (ProcessResult code out err) ->
      if code == 0 or code == 1 then out else error "policy query failed: {err}"
  | Err msg -> error "policy query failed: {msg}".

# The Python programs of the Benchmarks Game suite are what is measured, not tooling: the suite compares
# the same eight programs across languages (tests/bench/clbg/SPEC.md).
measured : String -> Bool | pure.
measured path = String.startsWith "tests/bench/clbg/python/" path.

legacy : String -> Bool | pure.
legacy path = (String.endsWith ".py" path or String.endsWith ".sh" path) and not (measured path).

isLegacyScript : String -> Bool | effect Ops.FileRead.
isLegacyScript path =
  if not (perform Ops.FileRead.exists path) then False
  else
    first = case perform Ops.FileRead.readText path of
      Ok body -> (case String.lines body of line :: _ -> line | [] -> "")
    | Err _ -> "";
    not (measured path) and String.startsWith "#!" first and List.any (fn word -> String.contains word first) ["/sh","bash","python"].

checkPolicy : Unit -> Unit | effect Ops.Process, Ops.FileRead, IO.
checkPolicy Unit =
  trackedRaw = String.lines (gitQuery ["git","ls-files","--cached","--others","--exclude-standard","--","*.py","*.sh"]);
  tracked = List.filter (fn p -> p != "" and perform Ops.FileRead.exists p) trackedRaw;
  candidates = List.filter (fn p -> p != "") (String.lines (gitQuery ["git","grep","--untracked","-I","-l","-E","^#!.*(bash|/sh|python)","--"]));
  bad = List.append (List.filter legacy tracked) (List.filter isLegacyScript candidates);
  if bad == [] then print "Sol-only script policy: passed" else error "retired script files: {bad}".

>! stage "Policy Check" {
  handle
      Ops.Process.run spec -> Ops.liveProcess spec
    | Ops.FileRead.readText p -> Ops.transactionalRead p
    | Ops.FileRead.exists p -> exists p
  in {
    checkPolicy Unit
  }
}.
