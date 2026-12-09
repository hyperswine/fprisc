# No hidden unsafety in sol/lib (decision 3c; v1.0 goal amendment §1.6):
# with the trust list switched off (FPR_SAFETY_NO_TRUST=1) each sol/lib
# module is compiled as a Sol script and the safety pass refuses nothing.
# A recursive function carries a measure or `: unsafe`, a function that
# leans on one carries the marker too, and a marker the analysis finds
# stale is gone. Known gaps are rows "sol-lib-hidden-unsafe:<module>:<line>"
# in tests/sol-checks-known-failures.tsv.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_SAFETY_NO_TRUST","1")].
# "  * /abs/sol/lib/csv.sol:42: records@... is unsafe ..." -> "csv:42"
finding name line =
  body = Str.slice line 4 (Str.len line);
  (case Str.split 58 body of
      _ :: at :: _ -> "{Str.slice name 0 (Str.len name - 4)}:{Str.trim at}"
    | _ -> "{name}:{body}").
check root work e name =
  ProcessResult code out err = H.call ["{root}/fpr","sol","--asm","{root}/sol/lib/{name}"] e 300000;
  safety = List.filter (fn l -> Str.startsWith "  * " l and (Str.contains " is unsafe " l or Str.contains " is declared unsafe " l)) (Str.lines (out + err));
  (if safety == [] then _ = print "PASS sol/lib/{name}"; []
   else _ = print "FAIL sol/lib/{name}:\n{Str.join "\n" safety}"; List.map (finding name) safety).
>! root = H.root Unit; work = tempDir "fpr-sol-lib-hidden-unsafe"; e = env root work;
  names = List.filter (fn n -> Str.endsWith ".sol" n) (ls "{root}/sol/lib");
  failed = List.concat (List.map (check root work e) names);
  _ = print "sol/lib hidden unsafety: {List.len names} modules, {List.len failed} findings";
  H.settle "sol-lib-hidden-unsafe" root failed.
