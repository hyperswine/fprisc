# Differential harness for Sol lowering (T0): compares baseline (`SOL_TYPED_CORE=0`)
# against candidate (`SOL_TYPED_CORE=1`) in isolated fresh directories.
# Starts as a same-lowering control before T4 switches lowering under the flag.
#
# Checks per fixture:
#   1. Exact stdout bytes
#   2. Exit status
#   3. Diagnostic category (from stderr banners / SOL PANIC)
#   4. Resulting files in the fresh working directory (sorted names + exact bytes)
#   5. Order of effects and deferred jobs (local fixtures only; never publishes externally)
#   6. Normalized bytecode (`--asm`), ignoring generated type IDs and lifted counters
#
# Self-tests verify that a deliberately changed output, refusal category, and
# effect/deferred-job order each fail the comparison.
H = use "helpers".

tail n s = if String.len s > n then String.slice s (String.len s - n) (String.len s) else s.
isDigit c = c >= 48 and c <= 57.

# Extract diagnostic category from stderr so comparison catches category drift
# even when line/path wording varies across runs.
diagCategory err =
  if String.contains "=== TYPE ERRORS ===" err then "type-error"
  else if String.contains "=== SAFETY:" err then "safety"
  else if String.contains "=== LINEARITY: ERRORS ===" err then "linearity"
  else if String.contains "=== EFFECTS: ERRORS ===" err then "effects"
  else if String.contains "=== PRECONDITION: ERRORS ===" err then "precondition"
  else if String.contains "=== SIG/STRUCT: ERRORS ===" err then "sig-struct"
  else if String.contains "=== STATEMENTS: ERRORS ===" err then "statements"
  else if String.contains "=== PATH LITERALS: ERRORS ===" err then "path-literal"
  else if String.contains "=== NAMES: ERRORS ===" err then "prelude-name"
  else if String.contains "=== TYPED HOLES ===" err then "typed-hole"
  else if String.contains "*** SOL PANIC" err then "panic"
  else if String.contains "parse error" err or String.contains "unexpected" err then "parse"
  else if String.trim err == "" then "none"
  else "other".

# Normalize generated numeric IDs in `--asm` lines:
#   - `Mk r <tid> <var> ...` -> `Mk r <TID> <var> ...`
#   - `TagEq r <tid> <var> ...` -> `TagEq r <TID> <var> ...`
#   - `lifted_<digits>` -> `lifted_<ID>`
stripLeadingDigits : unsafe String -> String.
stripLeadingDigits s =
  if String.len s > 0 and isDigit (String.at s 0)
  then stripLeadingDigits (String.slice s 1 (String.len s))
  else s.

normLifted : unsafe String -> String.
normLifted s =
  idx = String.indexOf "lifted_" s;
  if idx < 0 then s
  else
    before = String.slice s 0 idx;
    after = stripLeadingDigits (String.slice s (idx + 7) (String.len s));
    "{before}lifted_<ID>{normLifted after}".

normWords ws = case ws of
    "Mk" :: r :: _ :: rest -> String.join " " ("Mk" :: r :: "<TID>" :: rest)
  | "TagEq" :: r :: _ :: rest -> String.join " " ("TagEq" :: r :: "<TID>" :: rest)
  | _ -> String.join " " ws.

normAsmLine : unsafe String -> String.
normAsmLine line =
  trimmed = String.trim line;
  if trimmed == "" then ""
  else
    ws = List.filter (fn w -> w != "") (String.split 32 (normLifted trimmed));
    case ws of
        pc :: op :: rest ->
          if String.len pc > 0 and isDigit (String.at pc 0)
          then "{pc} {normWords (op :: rest)}"
          else normLifted trimmed
      | _ -> normLifted trimmed.

normAsm : unsafe String -> String.
normAsm txt = String.join "\n" (List.map normAsmLine (String.lines txt)).

# Snapshot every regular file created inside a fresh run directory (ignoring
# cache/state subdirectories), sorted by relative path.
snapshotFiles : String -> List (String, Bytes).
snapshotFiles dir =
  ProcessResult code out _ = H.call ["find", dir, "-maxdepth", "3", "-type", "f"] [] 10000;
  if code != 0 then []
  else
    prefix = "{dir}/";
    raw = List.concat (List.map (fn p ->
      if p == "" then []
      else if String.startsWith prefix p then
        rel = String.slice p (String.len prefix) (String.len p);
        if String.startsWith ".sol" rel then [] else [rel]
      else []) (String.lines out));
    rels = sortListWith String.cmp raw;
    List.map (fn rel -> (rel, unwrap (readBytes "{dir}/{rel}"))) rels.

runOne : unsafe String -> String -> String -> String -> (Int, Bytes, String, String, List (String, Bytes)).
runOne root work scriptPath flag =
  runDir = "{work}/run";
  _ = H.call ["mkdir", "-p", runDir, "{work}/cache", "{work}/state"] [] 5000;
  env = [("FPR_HOME", root), ("FPR_PATH", root), ("XDG_CACHE_HOME", "{work}/cache"),
         ("SOL_STATE_DIR", "{work}/state"), ("SOL_GPU", "0"), ("SOL_TYPED_CORE", flag)];
  res = H.parallelBytes 1 [("run", ["{root}/fpr", "sol", scriptPath], runDir, env, 30000)];
  (_, code, out, err) = case res of r :: _ -> r | [] -> ("run", -1, Bytes.empty Unit, "no result");
  files = snapshotFiles runDir;
  (code, out, diagCategory err, err, files).

asmOne : unsafe String -> String -> String -> String -> (Int, String, String).
asmOne root work scriptPath flag =
  _ = H.call ["mkdir", "-p", "{work}/asm-cache", "{work}/asm-state"] [] 5000;
  env = [("FPR_HOME", root), ("FPR_PATH", root), ("XDG_CACHE_HOME", "{work}/asm-cache"),
         ("SOL_STATE_DIR", "{work}/asm-state"), ("SOL_GPU", "0"), ("SOL_TYPED_CORE", flag)];
  res = H.parallel 1 [("asm", ["{root}/fpr", "sol", "--asm", scriptPath], work, env, 30000)];
  (_, code, out, err) = case res of r :: _ -> r | [] -> ("asm", -1, "", "no result");
  (code, normAsm out, err).

compareRuns label a b =
  (c1, o1, d1, e1, f1) = a;
  (c2, o2, d2, e2, f2) = b;
  if c1 != c2 then ["{label}: exit {c1} vs {c2}\n--- a err\n{tail 400 e1}\n--- b err\n{tail 400 e2}"]
  else if d1 != d2 then ["{label}: diagnostic category {d1} vs {d2}\n--- a err\n{tail 400 e1}\n--- b err\n{tail 400 e2}"]
  else if o1 != o2 then ["{label}: stdout bytes differ\n--- a\n{tail 400 (H.text o1)}\n--- b\n{tail 400 (H.text o2)}"]
  else if f1 != f2 then ["{label}: resulting files differ ({List.len f1} vs {List.len f2} files)"]
  else [].

compareAsm label a b =
  (c1, asm1, _) = a;
  (c2, asm2, _) = b;
  if c1 != c2 then ["{label}: --asm exit {c1} vs {c2}"]
  else if c1 == 0 and (String.trim asm1 == "" or String.trim asm2 == "") then ["{label}: --asm output empty"]
  else [].

checkPair : unsafe String -> String -> String -> String -> String -> List String.
checkPair root work name pathA pathB =
  wA = "{work}/{name}-a";
  wB = "{work}/{name}-b";
  rA = runOne root wA pathA "0";
  rB = runOne root wB pathB "1";
  runDiffs = compareRuns name rA rB;
  aA = asmOne root wA pathA "0";
  aB = asmOne root wB pathB "1";
  asmDiffs = compareAsm name aA aB;
  diffs = List.append runDiffs asmDiffs;
  if diffs == [] then (_ = print "PASS {name}"; [])
  else (_ = print "FAIL {name}: {String.join "; " diffs}"; [name]).

# Synthetic local fixtures:
#  1. effect-order: local transactional + deferred-job ordering (never publishes externally)
#  2. file-output: writes deterministic files in the fresh working directory
#  3. refusal-type: compile-time type error
writeFixtures work =
  fdir = "{work}/fixtures";
  _ = H.call ["mkdir", "-p", fdir] [] 5000;
  effSrc = String.join "\n" [
    "profile sol, effects.",
    "Job = Effect \{ emitLater : String -> Deferred String | deferred \}.",
    "runJob : String -> Deferred String | effect Job, IO.",
    "runJob tag = _ = print \"stage:\{tag\}\"; perform Job.emitLater tag.",
    "onLocal : (Unit -> a | effect Job) -> a | effect IO.",
    "onLocal k = handle Job.emitLater tag -> Defer.run \"job:\{tag\}\" (fn _ -> (_ = print \"deferred:\{tag\}\"; \"ok:\{tag\}\")) in \{ k Unit \}.",
    "r1 = > onLocal (fn _ -> runJob \"first\").",
    "r2 = > onLocal (fn _ -> runJob \"second\").",
    "> print \"\{Defer.value r1\},\{Defer.value r2\}\"."
  ];
  effBadOrderSrc = String.join "\n" [
    "profile sol, effects.",
    "Job = Effect \{ emitLater : String -> Deferred String | deferred \}.",
    "runJob : String -> Deferred String | effect Job, IO.",
    "runJob tag = _ = print \"stage:\{tag\}\"; perform Job.emitLater tag.",
    "onLocal : (Unit -> a | effect Job) -> a | effect IO.",
    "onLocal k = handle Job.emitLater tag -> Defer.run \"job:\{tag\}\" (fn _ -> (_ = print \"deferred:\{tag\}\"; \"ok:\{tag\}\")) in \{ k Unit \}.",
    "r1 = > onLocal (fn _ -> runJob \"second\").",
    "r2 = > onLocal (fn _ -> runJob \"first\").",
    "> print \"\{Defer.value r1\},\{Defer.value r2\}\"."
  ];
  fileOutSrc = String.join "\n" [
    "> writePath \"out-a.txt\" \"alpha\\n\"; writePath \"out-b.txt\" \"beta\\n\"; print \"wrote\"."
  ];
  fileOutMutatedSrc = String.join "\n" [
    "> writePath \"out-a.txt\" \"alpha\\n\"; writePath \"out-b.txt\" \"beta\\n\"; print \"changed\"."
  ];
  refTypeSrc = "bad : Int -> Int.\nbad x = \"nope\".\n> bad 1.\n";
  refSafetySrc = "loop n = loop (n + 1).\n> loop 0.\n";
  _ = H.writeFile "{fdir}/effect-order.sol" (unwrap (Utf8.encode effSrc));
  _ = H.writeFile "{fdir}/effect-order-swapped.sol" (unwrap (Utf8.encode effBadOrderSrc));
  _ = H.writeFile "{fdir}/file-output.sol" (unwrap (Utf8.encode fileOutSrc));
  _ = H.writeFile "{fdir}/file-output-mutated.sol" (unwrap (Utf8.encode fileOutMutatedSrc));
  _ = H.writeFile "{fdir}/refusal-type.sol" (unwrap (Utf8.encode refTypeSrc));
  _ = H.writeFile "{fdir}/refusal-safety.sol" (unwrap (Utf8.encode refSafetySrc));
  fdir.

# Negative self-checks: a deliberately changed output, refusal category, and
# effect/deferred-job order must each fail compareRuns.
checkMustFail : unsafe String -> String -> String -> String -> String -> List String.
checkMustFail root work label pathA pathB =
  rA = runOne root "{work}/neg-{label}-a" pathA "0";
  rB = runOne root "{work}/neg-{label}-b" pathB "1";
  diffs = compareRuns label rA rB;
  if diffs == [] then (_ = print "FAIL self-check:{label}: expected mismatch was not detected"; ["self-check:{label}"])
  else (_ = print "PASS self-check:{label} (detected diff)"; []).

exampleCorpus u = [
  "hello", "deferred_publish", "algebra", "bstr", "dispatch", "dtree",
  "fileops", "handint", "jit", "linreg", "mandel", "modules", "operators",
  "physics", "prolog", "railway", "strings", "structs", "svm", "tabling",
  "txn_iso", "vec", "bad_double", "bad_leak"
].

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-sol-diff";
  fdir = writeFixtures work;
  exFailed = List.concat (List.map (fn n ->
    p = "{root}/sol/examples/{n}.sol";
    checkPair root work "example:{n}" p p) (exampleCorpus Unit));
  fixFailed = List.concat [
    checkPair root work "fixture:effect-order" "{fdir}/effect-order.sol" "{fdir}/effect-order.sol",
    checkPair root work "fixture:file-output" "{fdir}/file-output.sol" "{fdir}/file-output.sol",
    checkPair root work "fixture:refusal-type" "{fdir}/refusal-type.sol" "{fdir}/refusal-type.sol",
    checkPair root work "fixture:refusal-safety" "{fdir}/refusal-safety.sol" "{fdir}/refusal-safety.sol"
  ];
  negFailed = List.concat [
    checkMustFail root work "changed-output" "{fdir}/file-output.sol" "{fdir}/file-output-mutated.sol",
    checkMustFail root work "changed-refusal" "{fdir}/refusal-type.sol" "{fdir}/refusal-safety.sol",
    checkMustFail root work "changed-effect-order" "{fdir}/effect-order.sol" "{fdir}/effect-order-swapped.sol"
  ];
  failed = List.concat [exFailed, fixFailed, negFailed];
  total = List.len (exampleCorpus Unit) + 4;
  _ = print "sol-lowering-differential: {total} fixtures + 3 negative self-checks, {List.len failed} failed";
  H.settle "sol-lowering-differential" root failed.
>! main Unit.
