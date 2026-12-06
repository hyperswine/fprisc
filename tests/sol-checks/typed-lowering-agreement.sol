# The typed lowering against the erased one
# (docs/2026-12-01-TYPED-LOWERING-AUTHORITATIVE.md). A compile emits a
# typed-class function from its typed lowering without lowering its erased
# Core when the two stand for the same Core. FPR_TYPED_LOWER_CHECK=1 lowers
# every one both ways and stops on a difference. Variant twins and the
# functions that call one have only a typed lowering (they answer words where
# the erased Core builds a cell) and are reported as `variant=`, not
# `direct=` (docs/2026-12-06-PIPELINE-STEP-6-VARIANT-RETURNS.md). Each program is compiled cold
# both ways: the check mode must pass with nothing emitted directly, the
# ordinary mode must emit some functions directly, and the assembly of the two
# must be the same.
H = use "helpers".
programs = ["examples/logbook.fpr", "tests/pipeline/typed_lower_s1.fpr", "tests/bench/apps/csv_hashmap.fpr"].
label mode i = "{mode}-{i}".
job root work mode extra (i, file) = (label mode i, ["{root}/fpr","compile","--system=posix","{root}/{file}","{work}/{label mode i}/out.s"], root,
  List.append extra [("FPR_HOME",root),("FPR_PATH",root),("GHCRTS","")], 600000).
room work i mode = ProcessResult code _ _ = H.call ["mkdir","-p","{work}/{label mode i}"] [] 5000; code.
rooms work (i, file) = List.map (room work i) ["check","plain"].
reports out = List.filter (fn l -> Str.startsWith "# typed lowering:" l) (Str.split 10 out).
direct l = not (Str.contains " direct=0 " l).
find name results = case List.filter (fn r -> case r of (n, _, _, _) -> n == name) results of [r] -> r | _ -> error "no result for {name}".
verdict root work results (i, file) =
  (_, checkCode, checkOut, checkErr) = find (label "check" i) results;
  (_, plainCode, plainOut, plainErr) = find (label "plain" i) results;
  ProcessResult same _ _ = H.call ["cmp","-s","{work}/{label "check" i}/out.s","{work}/{label "plain" i}/out.s"] [] 60000;
  problems = List.concat [
    if checkCode == 0 then [] else ["the check mode failed (exit {checkCode}): {checkErr}"],
    if plainCode == 0 then [] else ["the ordinary compile failed (exit {plainCode}): {plainErr}"],
    if reports checkOut == [] then ["the check mode printed no typed lowering report"] else [],
    if List.any direct (reports checkOut) then ["the check mode emitted a function without comparing it"] else [],
    if List.any direct (reports plainOut) then [] else ["the ordinary compile emitted no function directly"],
    if same == 0 then [] else ["the two modes emitted different assembly"]];
  if problems == [] then _ = print "PASS {file}"; [] else _ = print "FAIL {file}: {problems}"; [file].
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-typed-lowering";
  numbered = List.zip [1, 2, 3] programs;
  _ = List.map (rooms work) numbered;
  jobs = List.append (List.map (job root work "check" [("FPR_TYPED_LOWER_CHECK","1")]) numbered) (List.map (job root work "plain" []) numbered);
  results = H.parallel (H.cpus Unit) jobs;
  failed = List.concat (List.map (verdict root work results) numbered);
  if failed == [] then Unit else error "typed lowering agreement failed: {failed}".
>! main Unit.
