# The v1.0 conformance suite, stage 0 of the core spec (§5.5): one program per
# clause of the v1.0 semantics and core spec, in tests/conformance/.
#
#   NAME.fpr        the program; its first line names the clause it tests
#   NAME.expected   the exact standard output bytes of a run
#   NAME.exit       optional: the expected exit code of the run (default 0)
#   NAME.refused    instead of .expected: the program must NOT compile, the
#                   compiler's standard error must contain this file's text and
#                   its standard output must be empty (semantics §7)
#   NAME.warned     optional: the compile must warn with this file's text; a
#                   case without one must compile with no refutable-binding warning
#
# Enumerates the same cases once for native POSIX and Sol (T1). Each refusal
# requires a compile-time failure (`fpr build` / `fpr sol --check`), never a
# runtime failure. Recorded mismatches live in tests/sol-checks-known-failures.tsv
# as `conformance:native:NAME` or `conformance:sol:NAME`; the check fails on any
# new difference or stale exception.
H = use "helpers".
stemOf suffix p = if String.endsWith suffix p then [String.slice p 0 (String.len p - String.len suffix)] else [].
conformanceCases dir = List.concat (List.map (stemOf ".fpr") (ls dir)).
tail n s = if String.len s > n then String.slice s (String.len s - n) (String.len s) else s.
fail key why = _ = print "FAIL {key}: {why}"; [key].
pass key = _ = print "PASS {key}"; [].
lookupResult name rows = case List.filter (fn r -> (n, _, _, _) = r; n == name) rows of
    r :: _ -> r
  | [] -> (name, -1, "", "no result").
lookupBytes name rows = case List.filter (fn r -> (n, _, _, _) = r; n == name) rows of
    r :: _ -> r
  | [] -> (name, -1, Bytes.empty Unit, "no result").

refusedCase key want code out err =
  if code == 0 then fail key "compiled, but the clause says it must be refused"
  else if out != "" then fail key "refused, but on standard output:\n{tail 1500 out}"
  else if String.contains want err then pass key
  else fail key "refused, but the diagnostic lacks \"{want}\":\n{tail 1500 err}".

checkWarnings key dir name bout berr =
  all = "{bout}{berr}";
  if H.isFile "{dir}/{name}.warned" then
    wantWarn = String.trim (readPath "{dir}/{name}.warned");
    if String.contains wantWarn all then []
    else fail key "compiled, but without the warning \"{wantWarn}\"\n{tail 1500 berr}"
  else if String.contains "refutable pattern in a binding" all then
    fail key "unexpected refutable-binding warning\n{tail 1500 berr}"
  else [].

checkRunOutput key dir name code out err =
  wantExit = if H.isFile "{dir}/{name}.exit" then parseInt (String.trim (readPath "{dir}/{name}.exit")) else 0;
  want = unwrap (readBytes "{dir}/{name}.expected");
  if code != wantExit then fail key "exit {code}, want {wantExit}\n--- stdout\n{tail 1500 (H.text out)}\n--- stderr\n{tail 1500 err}"
  else if out != want then fail key "stdout bytes differ\n--- want\n{tail 800 (H.text want)}\n--- got\n{tail 800 (H.text out)}"
  else pass key.

# GHCRTS: a compile that runs away ends with a reason instead of filling the machine
nativeBuildJob root dir work name =
  (name, ["{root}/fpr","build","{dir}/{name}.fpr","-o","{work}/{name}"], root,
   [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache-native"),("GHCRTS","-M4g")], 900000).

solCheckJob root dir work name =
  (name, ["{root}/fpr","sol","--check","{dir}/{name}.fpr"], work,
   [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache-sol"),("SOL_STATE_DIR","{work}/state-check")], 120000).

solRunJob root dir work name =
  (name, ["{root}/fpr","sol","{dir}/{name}.fpr"], work,
   [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache-sol"),("SOL_STATE_DIR","{work}/state-{name}")], 120000).

runNativeCase : unsafe String -> String -> String -> List (String, Int, String, String) -> String -> List String.
runNativeCase root dir work builds name =
  key = "native:{name}";
  (_, bcode, bout, berr) = lookupResult name builds;
  refusal = "{dir}/{name}.refused";
  if H.isFile refusal then refusedCase key (String.trim (readPath refusal)) bcode bout berr
  else if bcode != 0 then fail key "build failed: exit {bcode}\n{tail 1500 bout}{tail 1500 berr}"
  else
    warnFail = checkWarnings key dir name bout berr;
    if warnFail != [] then warnFail
    else
      results = H.parallelBytes 1 [(name, ["{work}/{name}"], work, [("FPR_HOME",root)], 120000)];
      (_, code, out, err) = lookupBytes name results;
      checkRunOutput key dir name code out err.

shouldRunSol dir checks name =
  if H.isFile "{dir}/{name}.refused" then False
  else
    (_, ccode, cout, cerr) = lookupResult name checks;
    if ccode != 0 then False
    else if H.isFile "{dir}/{name}.warned" then String.contains (String.trim (readPath "{dir}/{name}.warned")) "{cout}{cerr}"
    else not (String.contains "refutable pattern in a binding" "{cout}{cerr}").

runSolCase : String -> String -> List (String, Int, String, String) -> List (String, Int, Bytes, String) -> String -> List String.
runSolCase dir work checks runs name =
  key = "sol:{name}";
  (_, ccode, cout, cerr) = lookupResult name checks;
  refusal = "{dir}/{name}.refused";
  if H.isFile refusal then refusedCase key (String.trim (readPath refusal)) ccode cout cerr
  else if ccode != 0 then fail key "sol --check failed: exit {ccode}\n{tail 1500 cout}{tail 1500 cerr}"
  else
    warnFail = checkWarnings key dir name cout cerr;
    if warnFail != [] then warnFail
    else
      (_, code, out, err) = lookupBytes name runs;
      checkRunOutput key dir name code out err.

# Intent: replay a reduced assurance fixture without copying it over the
# permanent corpus. Only a full run can detect stale known failures.
main : unsafe List String -> Unit.
main argv = root = H.root Unit; work = tempDir "fpr-conformance";
  dir = (case argv of
      [] -> "{root}/tests/conformance"
    | ["--fixtures", path] -> if String.startsWith "/" path then path else "{root}/{path}"
    | _ -> error "usage: sol tests/sol-checks/conformance.sol [--fixtures DIR]");
  names = conformanceCases dir;
  _ = (if names == [] then error "no conformance fixtures in {dir}" else Unit);
  cpus = H.cpus Unit;
  nativeBuilds = H.parallel cpus (List.map (nativeBuildJob root dir work) names);
  nativeFailed = List.concat (List.map (runNativeCase root dir work nativeBuilds) names);
  solChecks = H.parallel cpus (List.map (solCheckJob root dir work) names);
  solRunnable = List.filter (shouldRunSol dir solChecks) names;
  solRuns = H.parallelBytes cpus (List.map (solRunJob root dir work) solRunnable);
  solFailed = List.concat (List.map (runSolCase dir work solChecks solRuns) names);
  failed = List.append nativeFailed solFailed;
  _ = print "conformance: {List.len names} cases; native failed {List.len nativeFailed}, sol failed {List.len solFailed}";
  if argv == [] then H.settle "conformance" root failed
  else if failed == [] then Unit else error "failed regression fixtures: {failed}".
>! main (args Unit).
