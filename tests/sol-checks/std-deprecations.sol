# D11: renames happen in one change, with no aliases.  An unpinned use of a
# std module removed in the v0.15.0 consolidation (merged, moved to examples/,
# or retired) is a compile error that names the replacement and the renamed
# exports; nothing loads in its place, and no deprecated copy is left in std/.
#
# The same holds for a MEMBER removed from a std module that stays: the twins
# that stopped the caller where another function answers a Result (the std
# error policy, 25 December 2026). Each old name is an error that says what to
# write, natively and in Sol, and what it says to write compiles.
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
# (old name, what its error must say to write)
twins = [
  ("T.callOrDie", "Result.unwrap (T.callSure me actor request)"),
  ("T.tellOrDie", "Result.unwrap (T.tell actor message)"),
  ("A.sendOrDie", "Result.unwrap (send who message)"),
  ("Store.put", "write Store.tryPut key value db"),
  ("Store.sync", "write Store.trySync db"),
  ("P.await", "write P.awaitResult fd poller"),
  ("MV.svcCall", "Result.unwrap (MV.svcCallRes me actor request)")].
solTwins = List.take 2 twins.
# Names std gave up on 30 December 2026 (inconsistency audit, items 6 and 16):
# (old name, what its error must say to write). No alias is left for any.
renames = [
  ("Map.update", "write Map.alter key f m"),
  ("SM.update", "write SM.alter key f m"),
  ("Map.toMap", "write Map.toSortedMap cmp m"),
  ("Int.foldRange", "write Int.foldUntil f z lo hi"),
  ("Int.forRange", "write Int.forUntil lo hi f")].
renamed text pair = (old, write) = pair;
  List.any (fn line -> String.contains "unbound name: {old} (" line and String.contains "30 December 2026" line and String.contains write line) (String.lines text).
expectRenames root work env =
  ProcessResult code stdout stderr = H.call ["{root}/fpr","check","{root}/tests/reliability/std-deprecations/renames-old.fpr"] env 180000;
  text = stdout + stderr;
  missing = List.filter (fn pair -> not (renamed text pair)) renames;
  if code == 0 then _ = print "FAIL renames-old: accepted; a renamed member must be an error\n{text}"; ["renames-old:accepted"]
  else if missing == [] then _ = print "PASS renames-old"; []
  else _ = print "FAIL renames-old: no advice for {List.map (fn pair -> (old, _) = pair; old) missing}\n{text}"; ["renames-old:message"].
advised text pair = (old, write) = pair;
  List.any (fn line -> String.contains "unbound name: {old} (removed from std on 25 December 2026" line and String.contains write line) (String.lines text).
# `fpr check FILE` must fail, and name each replacement on the line of its old name
expectAdvice root work env label file wanted =
  ProcessResult code stdout stderr = H.call ["{root}/fpr","check","{root}/tests/reliability/std-deprecations/{file}"] env 180000;
  text = stdout + stderr;
  missing = List.filter (fn pair -> not (advised text pair)) wanted;
  if code == 0 then _ = print "FAIL {label}: accepted; a removed twin must be an error\n{text}"; ["{label}:accepted"]
  else if missing == [] then _ = print "PASS {label}"; []
  else _ = print "FAIL {label}: no advice for {List.map (fn pair -> (old, _) = pair; old) missing}\n{text}"; ["{label}:message"].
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
  # removed members: the advice, on both hosts, and the advice compiles
  failed = List.append failed (expectAdvice root work e "twins-old (native)" "twins-old.fpr" twins);
  failed = List.append failed (expectAdvice root work e "twins-old (sol)" "twins-old.sol" solTwins);
  (cTwins, tTwins, _) = compile root work e "twins-new";
  failed = List.append failed (if cTwins == 0 then _ = print "PASS twins-new"; [] else _ = print "FAIL twins-new: compile exit {cTwins}\n{tTwins}"; ["twins-new:compile"]);
  failed = List.append failed (expectRenames root work e);
  (cRen, tRen, _) = compile root work e "renames-new";
  failed = List.append failed (if cRen == 0 then _ = print "PASS renames-new"; [] else _ = print "FAIL renames-new: compile exit {cRen}\n{tRen}"; ["renames-new:compile"]);
  # no deprecated copy is left in std/
  left = List.filter (fn m -> isOk (readBytes "{root}/std/{m}.fpr")) moved;
  failed = List.append failed (if left == [] then _ = print "PASS no deprecated copies in std"; [] else _ = print "FAIL deprecated copies left: {left}"; left);
  print "std-deprecations: {List.len failed} failures" >>
  H.settle "std-deprecations" root failed.
