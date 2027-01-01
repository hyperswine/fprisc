# No hidden unsafety in sol/lib (decision 3c; v1.0 goal amendment §1.6):
# with the trust list switched off (FPR_SAFETY_NO_TRUST=1) each sol/lib
# module is compiled through its qualified import and checked without running.
# A recursive function carries a measure or `: unsafe`, a function that
# leans on one carries the marker too, and a marker the analysis finds
# stale is gone. Known safety findings and explicit no-trust blockers are
# tracked in tests/sol-checks-known-failures.tsv.
# Also check the entire embedded prelude once: successful incremental
# checks can omit helpers that none of the scripts refer to.
H = use "helpers".
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("SOL_CACHE","0"),("SOL_NO_SAFETY","0"),("SOL_NOTYPES","0")].
checkPrelude root work e =
  probe = "{work}/prelude.sol";
  _ = H.writeFile probe (unwrap (Utf8.encode "> 1.\n"));
  # Rule 1 checks prelude recursion with normal trust; keep caller taint unchanged.
  preludeEnv = List.append e [("FPR_SAFETY_NO_TRUST","0"),("SOL_INCREMENTAL","0")];
  ProcessResult code out err = H.call ["{root}/fpr","sol","--check",probe] preludeEnv 300000;
  if code == 0 then print "PASS Sol prelude (full, uncached)"
  else error "Sol prelude check failed (exit {code}):\n{out}\n{err}".
# Keep an anchored source line when present. Qualified imports can report
# only a function name; don't treat the colon in an unsafe signature as a line.
finding name line =
  moduleName = String.slice name 0 (String.len name - 4);
  body = String.slice line 4 (String.len line);
  fnName = (case String.split 32 body of first :: _ -> first | [] -> body);
  at = (case String.split 58 body of
      path :: location :: _ -> if String.endsWith ".sol" path or String.endsWith ".fpr" path then String.trim location else fnName
    | _ -> fnName);
  "{moduleName}:{at}".
# These four modules import std/list transitively. The no-trust switch
# rejects all four of its trusted-pure contracts before running safety.
# Recognize only that set, not arbitrary effects errors or compiler failures.
effectsTrustBlocked name code said =
  qualifier = (case name of "apihttp.sol" -> "Audit.C.L" | "config.sol" -> "Audit.J.L" | "live.sol" -> "Audit.Core.L" | "project.sol" -> "Audit.J.L" | _ -> "");
  detail = ": '| trusted pure' is allowed only in modules on the trust list; use '| pure', which is checked";
  errors = List.filter (String.startsWith "  * ") said;
  code == 1 and qualifier != "" and List.has "=== EFFECTS: ERRORS ===" said
    and List.len errors == 4 and List.has "  * in {qualifier}.parMap{detail}" errors
    and List.has "  * in {qualifier}.parMapReduce{detail}" errors
    and List.has "  * in {qualifier}.parMapGrain{detail}" errors
    and List.has "  * in {qualifier}.parMapReduceGrain{detail}" errors.

check root work e name =
  # Import under an alias so exports such as unix.run and fifo.write don't
  # collide with the prelude. Auth needs the documented caller model shape.
  moduleName = String.slice name 0 (String.len name - 4);
  probe = (if name == "auth.sol" then "{root}/tests/sol-checks/fixtures/sol-auth-model.sol"
    else path = "{work}/audit-{name}";
      _ = H.writeFile path (unwrap (Utf8.encode "Audit = use \"sol/lib/{moduleName}\".\n> 1.\n"));
      path);
  argv = ["{root}/fpr","sol","--check",probe];
  # Check every imported definition, not only the ones the probe calls.
  moduleEnv = List.append e [("SOL_LIB_INCREMENTAL","0")];
  ProcessResult code out err = H.call argv (List.append moduleEnv [("FPR_SAFETY_NO_TRUST","1")]) 300000;
  said = String.lines (out + "\n" + err);
  safety = List.filter (fn l -> String.startsWith "  * " l and (String.contains " is unsafe " l or String.contains " is declared unsafe " l)) said;
  (if code == 0 and safety == [] then _ = print "PASS sol/lib/{name}"; []
   else if effectsTrustBlocked name code said then
     ProcessResult normalCode normalOut normalErr = H.call argv (List.append moduleEnv [("FPR_SAFETY_NO_TRUST","0")]) 300000;
     if normalCode == 0 then
       _ = print "BLOCKED sol/lib/{name}: trusted-pure dependency prevents the no-trust check; normal check passed";
       ["{moduleName}:effects-trust"]
     else error "sol/lib/{name} also failed with normal trust (exit {normalCode}):\n{normalOut}\n{normalErr}"
   else if code == 1 and List.has "=== SAFETY: the safe/unsafe line ===" said and safety != [] then
     _ = print "FAIL sol/lib/{name}:\n{String.join "\n" safety}"; List.map (finding name) safety
   else error "sol/lib/{name} failed to compile (exit {code}):\n{out}\n{err}").

>! root = H.root Unit; work = tempDir "fpr-sol-lib-hidden-unsafe"; e = env root work;
  _ = checkPrelude root work e;
  names = List.filter (fn n -> String.endsWith ".sol" n) (ls "{root}/sol/lib");
  failed = List.concat (List.map (check root work e) names);
  print "sol/lib hidden unsafety: {List.len names} modules, {List.len failed} findings" >>
  H.settle "sol-lib-hidden-unsafe" root failed.
