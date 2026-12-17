# Assumptions (docs/2026-12-01-ASSUME-FACTS.md). Where the precondition pass
# knows a predicate it leaves an assumption: no code, a fact for the range
# pass. FPR_NO_ASSUME=1 leaves none, and FPR_ASSUME_CHECK=1 keeps each one as
# a test that stops the program when the "known" predicate is false. Each
# program is run in the three modes: the output and the exit code must be the
# same, and no run may stop on an assumption.
H = use "helpers".
programs = ["tests/conformance/precond-assumed-facts.fpr", "tests/conformance/precond-length-index.fpr",
  "tests/conformance/precond-fixed-width.fpr", "tests/conformance/precond-later-parameter.fpr",
  "tests/conformance/precond-string-index.fpr"].
modes = [("assume", []), ("off", [("FPR_NO_ASSUME","1")]), ("check", [("FPR_ASSUME_CHECK","1")])].
label mode i = "{mode}-{i}".
job root (i, file) (mode, extra) = (label mode i, ["{root}/fpr","run","{root}/{file}"], root,
  List.append extra [("FPR_HOME",root),("FPR_PATH",root),("GHCRTS","")], 600000).
jobsFor root numbered = List.map (job root numbered) modes.
find name results = case List.filter (fn r -> case r of (n, _, _, _) -> n == name) results of [r] -> r | _ -> error "no result for {name}".
verdict results (i, file) =
  (_, aCode, aOut, aErr) = find (label "assume" i) results;
  (_, oCode, oOut, oErr) = find (label "off" i) results;
  (_, cCode, cOut, cErr) = find (label "check" i) results;
  problems = List.concat [
    if aOut == oOut and aCode == oCode then [] else ["with and without assumptions the run differs (exit {aCode} and {oCode})"],
    if cOut == oOut and cCode == oCode then [] else ["the check mode's run differs (exit {cCode}, want {oCode}): {cErr}"],
    if String.contains "assumption violated" aErr or String.contains "assumption violated" cErr or String.contains "assumption violated" oErr
      then ["a run stopped on an assumption"] else []];
  if problems == [] then _ = print "PASS {file}"; [] else _ = print "FAIL {file}: {problems}"; [file].
main : unsafe Unit -> Unit.
main u = root = H.root Unit;
  numbered = List.zip [1, 2, 3, 4, 5] programs;
  results = H.parallel (H.cpus Unit) (List.concat (List.map (jobsFor root) numbered));
  failed = List.concat (List.map (verdict results) numbered);
  if failed == [] then Unit else error "assumptions changed a program: {failed}".
>! main Unit.
