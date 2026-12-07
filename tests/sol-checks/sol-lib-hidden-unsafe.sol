# Hidden unsafety in sol/lib, warning-only until the 1.0 freeze (decision
# 3c; v1.0 goal amendment §1.6). With the trust list switched off
# (FPR_SAFETY_NO_TRUST=1) each sol/lib module is compiled as a Sol script
# and every safety finding is printed: a recursion or a caller of a marked
# function without `: unsafe`, or a stale marker. The check always passes;
# at the freeze it becomes a refusing check like std-hidden-unsafe.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_SAFETY_NO_TRUST","1")].
check root work e name =
  ProcessResult code out err = H.call ["{root}/fpr","sol","--asm","{root}/sol/lib/{name}"] e 300000;
  safety = List.filter (fn l -> Str.startsWith "  * " l and (Str.contains " is unsafe " l or Str.contains " is declared unsafe " l)) (Str.lines (out + err));
  _ = (if safety == [] then print "ok   sol/lib/{name}" else print "WARN sol/lib/{name}: {List.len safety} finding(s)\n{Str.join "\n" safety}");
  List.len safety.
>! root = H.root Unit; work = tempDir "fpr-sol-lib-hidden-unsafe"; e = env root work;
  names = List.filter (fn n -> Str.endsWith ".sol" n) (ls "{root}/sol/lib");
  counts = List.map (check root work e) names;
  total = List.sum counts;
  _ = print "sol/lib hidden unsafety (warning-only): {List.len names} modules, {total} findings";
  H.settle "sol-lib-hidden-unsafe" root [].
