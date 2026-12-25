# Intent: hold the reservation of `toString` (render resolution Q9 and
# section 12, docs/2026-12-15-RENDER-RESOLUTION-INTENT.md). A later version
# looks in scope for a `toString : T -> String` when a T is put into a string.
# So a definition that such a search would pick gets a warning that names its
# type, on standard error, natively and in Sol, and the program is accepted
# and means what it meant. This catches a compiler that stops warning (the
# name could then get its meaning only by breaking programs), one that warns
# about a function no search could pick, one that lets the warning into
# standard output, and an editor report that hides it or calls it an error.
H = use "helpers".
point = "Point = Type (Point Int Int).\n".
shown = "toString : Point -> String.\ntoString p = case p of Point x y -> \"<\{x},\{y}>\".\n".
# name, program, what it prints, what the warning must say ("" when there must be none)
cases : List (String, String, String, String) .
cases =
  [("signed", point + shown + "main = print (toString (Point 1 2)).\n", "<1,2>\n", "signed.fpr:2: in toString: toString is a reserved name"),
   ("its-type", point + shown + "main = print (toString (Point 3 4)).\n", "<3,4>\n", "this one has the type for it: Point -> String"),
   # today nothing calls it: a Point put into a string is still written as its constructor
   ("not-called", point + shown + "main = print \"\{Point 1 2}\".\n", "Point 1 2\n", "Nothing calls it for you today"),
   ("generic", "toString x = \"[\{x}]\".\nmain = print (toString 5).\n", "[5]\n", "has the type for it: a -> String"),
   ("local", "main =\n  toString n = \"#\{n}\";\n  print (toString 7).\n", "#7\n", "in main: toString is a reserved name"),
   # none of these could be picked to render a value, so none is warned about
   ("two-arguments", "toString : Int -> Int -> String.\ntoString a b = \"\{a}/\{b}\".\nmain = print (toString 1 2).\n", "1/2\n", ""),
   ("not-a-string", "toString : Int -> Int.\ntoString n = n + 1.\nmain = print (toString 1).\n", "2\n", ""),
   ("a-parameter", "apply toString x = toString x.\nmain = print (apply (fn n -> \"\{n}!\") 4).\n", "4!\n", ""),
   ("another-name", "toStringLike : Int -> String.\ntoStringLike n = \"\{n}\".\nmain = print (toStringLike 3).\n", "3\n", "")].

env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
source work c = (name, body, _, _) = c; path = "{work}/{name}.fpr";
  _ = H.writeFile path (unwrap (Utf8.encode body)); path.
# each program is asked twice: the checker, and a run in Sol
job root work command p = ((name, _, _, _), path) = p;
  ("{command}:{name}", ["{root}/fpr",command,path], work, env root work, 120000).
verdict wantsOutput p = ((name, _, prints, want), (label, code, out, err)) = p;
  warned = String.contains "toString is a reserved name" err;
  ok = code == 0 and not (String.contains "reserved name" out)
    and (if want == "" then not warned else String.contains "warning: " err and String.contains want err)
    and (not wantsOutput or out == prints);
  if ok then [] else _ = print "FAIL {label}: exit {code}, wanted {if want == "" then "no warning" else want}\nstdout: {out}\nstderr: {err}"; [label].
# The editor's report says it as a warning (severity 2) of a check that passed.
report : unsafe String -> String -> List String.
report root work = path = "{work}/signed.fpr";
  results = H.parallel 1 [("editor", ["{root}/fpr","compile","--system=posix","--check-only","--editor-json",path,"/dev/null"], work, env root work, 120000)];
  (_, code, out, err) = (case results of [r] -> r | _ -> ("editor", 1, "", "the report job did not run"));
  ok = code == 0 and String.contains "\"ok\":true" err and String.contains "\"code\":\"reserved-name\"" err
    and String.contains "\"severity\":2" err and not (String.contains "\"severity\":1" err);
  if ok then [] else _ = print "FAIL editor report: exit {code}\n{err}"; ["editor-report"].
check : unsafe Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-reserved-names";
  written = List.zip cases (List.map (source work) cases);
  natives = H.parallel (H.cpus Unit) (List.map (job root work "check") written);
  scripts = H.parallel (H.cpus Unit) (List.map (job root work "sol") written);
  failed = List.concat [List.concat (List.map (verdict False) (List.zip cases natives)),
    List.concat (List.map (verdict True) (List.zip cases scripts)), report root work];
  if failed == [] then print "reserved names: {List.len cases} programs, checked and run in Sol, and the editor's report: PASS"
  else error "reserved-names: {failed}".
>! check Unit.
