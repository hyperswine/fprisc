# Intent: Runs the standard library's tests that are Sol scripts. Every tests/std/NAME.sol
# has to print exactly its NAME.expected, and one without an expected output fails here:
# until 23 December 2026 five of the six were in no check. The programs of the same
# folder are std-golden's.
H = use "helpers".
# pvector.sol runs this one, against what the native program prints
elsewhere = ["solpvector"].
# (script, argument, exit code, standard output, what the standard error has to say)
withArgument = [("solparallel", "fail", 1, "", "parallel callback failed"),
  ("solparallel", "recover", 0, "Sol parallel recovered\n", "parallel callback failed")].
scripts files = List.filter (fn n -> not (List.has n elsewhere))
  (List.concat (List.map (fn f -> if String.endsWith ".sol" f then [String.slice f 0 (String.len f - 4)] else []) files)).
plain : String -> List String -> String -> List (String, String, Int, String, String) .
plain root files name = if List.has "{name}.expected" files
  then [(name, "", 0, readPath "{root}/tests/std/{name}.expected", "")]
  else error "std-sol: tests/std/{name}.sol has no {name}.expected, so no check would notice what it prints".
job root work (name, arg, _, _, _) = label = String.trim "{name} {arg}";
  (label, List.append ["{root}/fpr","sol","{root}/tests/std/{name}.sol"] (if arg == "" then [] else [arg]), work,
   [("FPR_HOME",root),("FPR_PATH",root),("SOL_STATE_DIR","{work}/state-{name}{arg}")], 120000).
verdict ((_, _, wantCode, wantOut, says), (label, code, out, err)) =
  if code == wantCode and out == wantOut and (says == "" or String.contains says err) then _ = print "PASS {label}"; []
  else _ = print "FAIL {label}: exit {code}, expected {wantCode}\n--- expected\n{wantOut}--- printed\n{out}--- standard error\n{err}"; [label].
main : unsafe Unit -> Unit .
main u = root = H.root Unit; work = tempDir "fpr-std-sol"; files = ls "{root}/tests/std";
  cases = List.append (List.concat (List.map (plain root files) (scripts files))) withArgument;
  failed = List.concat (List.map verdict (List.zip cases (H.parallel 3 (List.map (job root work) cases))));
  if failed == [] then print "Sol std tests: {List.len cases} runs PASS" else error "std-sol: {failed}".
>! main Unit.
