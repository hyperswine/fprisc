# D11: renames happen in one change, with no aliases.  An unpinned use of a
# std module removed in the v0.15.0 consolidation (merged, moved to examples/,
# or retired) is a compile error that names the replacement and the renamed
# exports; nothing loads in its place, and no deprecated copy is left in std/.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")].
fx root name = "{root}/tests/reliability/std-deprecations/{name}.fpr".
compile root work env name =
  src = fx root name; out = "{work}/{name}.s";
  ProcessResult code stdout stderr = H.call ["{root}/fpr","compile",src,out] env 180000;
  (code, stdout + stderr, out).
expectRefused root work env name needle =
  (code, text, _) = compile root work env name;
  if code == 0 then _ = print "FAIL {name}: compiled; D11 wants an error\n{text}"; ["{name}:compiled"]
  else if not (String.contains needle text) then _ = print "FAIL {name}: the error does not name the replacement\n{text}"; ["{name}:message"]
  else _ = print "PASS {name}"; [].
moved = ["appearance","checkdemo","gitrevision","mjpeg","money","pagination","printeralertcodes","printeralerts","printertelemetry","sessionauth"].
>! root = H.root Unit; work = tempDir "fpr-std-deprecations"; e = env root work;
  failed = [];
  failed = List.append failed (expectRefused root work e "bytes-old" "\"std/bytes\" was removed in v0.17.0; use \"std/binary\" instead");
  failed = List.append failed (expectRefused root work e "viewcache-old" "use \"std/view\" instead (renamed exports: Output -> CacheOutput");
  failed = List.append failed (expectRefused root work e "osnet-old" "\"std/osnet\" was removed in v0.17.0; use \"std/os\" instead");
  failed = List.append failed (expectRefused root work e "browser-old" "was removed in v0.17.0; use \"std/browser\" instead");
  failed = List.append failed (expectRefused root work e "appearance-old" "\"std/appearance\" left std in v0.15.0 and its copy was removed in v1.0; it is \"examples/lib/appearance\"");
  failed = List.append failed (expectRefused root work e "pagination-old" "it is \"examples/lib/pagination\"");
  failed = List.append failed (expectRefused root work e "set-old" "\"std/set\" was removed in v0.15.0");
  # the direct import still compiles
  (cNew, tNew, _) = compile root work e "bytes-new";
  failed = List.append failed (if cNew == 0 then _ = print "PASS bytes-new"; [] else _ = print "FAIL bytes-new: compile exit {cNew}\n{tNew}"; ["bytes-new:compile"]);
  # no deprecated copy is left in std/
  left = List.filter (fn m -> isOk (readBytes "{root}/std/{m}.fpr")) moved;
  failed = List.append failed (if left == [] then _ = print "PASS no deprecated copies in std"; [] else _ = print "FAIL deprecated copies left: {left}"; left);
  _ = print "std-deprecations: {List.len failed} failures";
  H.settle "std-deprecations" root failed.
