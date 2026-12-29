# The decline census: stage F0 of docs/2026-12-01-FACTS-TO-THE-OPTIMIZER.md.
# Compiles the corpus (tests/bench/clbg, tests/bench/apps, examples/logbook)
# cold with --remarks=json and the precondition and region notes, and writes
# one table of what the compiler applied, declined and left to the runtime:
#
#   remarks      distinct remark lines: inlining, callback specialization,
#                fusion, regions; with the count inside a recursive group and
#                inside a receive loop
#   regions      distinct declined region notes, by reason
#   precond      precondition obligations, a plain sum over the programs
#   typed        typed lowering classes, each unit once and every root
#   runtime      static call sites of runtime entries left in the assembly,
#                each unit once and every root
#
# std is compiled into every program, so everything but `precond` is counted
# once per distinct site. The table is compared with bench/decline-census.tsv
# when that was recorded on this platform; a difference is printed, never
# failed on. FPR_CENSUS_RECORD=1 writes the table there.
# FPR_CENSUS_WORK=DIR reads the compiles of an earlier run from DIR.
H = use "helpers".
shell script args = ProcessResult code out err = H.call (List.append ["sh","-c",script] args) [] 600000;
  if code == 0 or code == 1 then out else error "census: {script}: exit {code}: {err}".
rows out = List.filter (fn l -> String.trim l != "") (String.split 10 out).
programs root = List.append (List.filter (fn f -> String.endsWith ".fpr" f) (List.append
    (List.map (fn n -> "tests/bench/clbg/{n}") (ls "{root}/tests/bench/clbg"))
    (List.map (fn n -> "tests/bench/apps/{n}") (ls "{root}/tests/bench/apps"))))
  ["examples/logbook.fpr"].
slug file = String.replace "/" "-" (String.replace ".fpr" "" file).
job root work file = (slug file,
  ["sh","-c","mkdir -p \"$3\" && \"$0\" compile --system=posix --remarks=json \"$1/$2\" \"$3/out.s\" > \"$3/out\" 2> \"$3/err\"", "{root}/fpr", root, file, "{work}/{slug file}"],
  root, [("FPR_HOME",root),("FPR_PATH",root),("GHCRTS",""),("FPR_RECEIVE_NOTES","1"),("FPR_PRECOND_NOTES","1")], 900000).

# a row of the table: section, item, reason, sites, in a recursive group, in a receive loop
line section item reason n rec recv = "{section}\t{item}\t{reason}\t{n}\t{rec}\t{recv}".
plain section item n = line section item "" n "" "".
num s = parseInt (String.trim s).
sum xs = List.fold (fn a x -> a + x) 0 xs.
first p = case p of (a, _) -> a.
second p = case p of (_, b) -> b.
exitOf r = case r of (_, code, _, _) -> code.
nameOf r = case r of (name, _, _, _) -> name.

# remarks: `count kind outcome tag heat`, sorted, grouped over heat
remarkRows work = rows (shell "cat \"$0\"/*/err | grep '^\{\"remarkVersion\"' | sort -u | sed -E 's/.*\"kind\":\"([^\"]*)\",\"outcome\":\"([^\"]*)\",\"reason\":(\\\{\"tag\":\"([^\"]*)\"|\"([^\"]*)\").*\"heat\":\"([^\"]*)\".*/\\1 \\2 \\4\\5 \\6/' | sort | uniq -c" [work]).
remarkKey l = case String.words l of [_, kind, outcome, tag, _] -> "{kind} {outcome}\t{tag}" | _ -> error "census: remark row: {l}".
remarkAt heat key ls = sum (List.map (fn l -> case String.words l of [n, _, _, _, h] -> if remarkKey l == key and (heat == "" or h == heat) then num n else 0 | _ -> 0) ls).
distinct : unsafe List String -> List String.
distinct xs = case xs of [] -> [] | x :: rest -> x :: distinct (List.filter (fn y -> y != x) rest).
remarks : unsafe String -> List String.
remarks work = ls = remarkRows work;
  List.map (fn key -> "remarks\t{key}\t{remarkAt "" key ls}\t{remarkAt "RecursiveGroup" key ls}\t{remarkAt "ReceiveLoop" key ls}") (distinct (List.map remarkKey ls)).

# regions: the declined notes, by the reason they give
reasons = [("private list builder state", "list builder state cannot cross a region"),
  ("state is unbounded, polymorphic or lacks type evidence", "state unbounded, polymorphic or untyped"),
  ("a TRMC builder's entry", "a TRMC builder's entry"),
  ("non-tail, partial or escaping recursive call", "non-tail, partial or escaping recursion")].
reasonOf l = case List.filter (fn r -> String.contains (first r) l) reasons of (_, name) :: _ -> name | [] -> "other".
regions work = ls = rows (shell "cat \"$0\"/*/err \"$0\"/*/out | grep '^turn-regions (declined)' | sort -u" [work]);
  names = List.append (List.map second reasons) ["other"];
  List.map (fn name -> line "regions" "declined" name (sum (List.map (fn l -> if reasonOf l == name then 1 else 0) ls)) "" "") names.

# preconditions: "precond: N obligations: N discharged, N runtime-checked, N builtin traps"
precond work = ls = rows (shell "cat \"$0\"/*/err \"$0\"/*/out | grep '^precond: [0-9]* obligations'" [work]);
  at k = sum (List.map (fn l -> case List.drop k (String.words l) of n :: _ -> num n | [] -> 0) ls);
  [plain "precond" "obligations" (at 1), plain "precond" "discharged" (at 3), plain "precond" "runtime-checked" (at 5), plain "precond" "builtin traps" (at 7)].

# typed lowering: "# typed lowering: s1=N typed=N variant=N ... unit=NAME"
typedFields = ["s1", "typed", "variant", "core", "refused"].
fieldOf name l = case List.filter (fn w -> String.startsWith "{name}=" w) (String.words l) of w :: _ -> num (String.slice w (String.len name + 1) (String.len w)) | [] -> 0.
typed work = ls = rows (shell "grep -h '^# typed lowering:' \"$0\"/*/out | grep -v 'unit=root' | sort -u; grep -h '^# typed lowering:.*unit=root' \"$0\"/*/out" [work]);
  List.map (fn name -> plain "typed" name (sum (List.map (fieldOf name) ls))) typedFields.

# runtime: `count symbol` of every branch to an fpr_ runtime entry
classes = [("generic apply", ["fpr_apply"]),
  ("Int arithmetic out of line", ["fpr_prim_fn__x2b", "fpr_prim_fn__x2d", "fpr_prim_fn__x2a", "fpr_prim_fn__x2f", "fpr_prim_fn__x25"]),
  ("comparison out of line", ["fpr_prim_fn__x3d_x3d", "fpr_prim_fn__x21_x3d", "fpr_prim_fn__x3c", "fpr_prim_fn__x3e"]),
  ("vector element out of line", ["fpr_g__x24vec_"]),
  ("string concatenation and str", ["fpr_prim_fn_strcat", "fpr_prim_fn__x24strcat", "fpr_prim_fn_str"]),
  ("stack growth", ["fpr_stack_grow"]),
  ("fuel exhausted", ["fpr_fuel_exhausted"]),
  ("allocation slow path", ["fpr_alloc"]),
  ("panic", ["fpr_panic"])].
exact = ["fpr_prim_fn__x2b", "fpr_prim_fn__x2d", "fpr_prim_fn__x2a", "fpr_prim_fn__x2f", "fpr_prim_fn__x25", "fpr_prim_fn__x3c", "fpr_prim_fn__x3e", "fpr_prim_fn_str", "fpr_alloc", "fpr_panic", "fpr_stack_grow", "fpr_fuel_exhausted"].
matches symbol prefix = if List.any (fn e -> e == prefix) exact then symbol == prefix or symbol == "{prefix}_x3d" and String.startsWith "fpr_prim_fn__x3" prefix else String.startsWith prefix symbol.
runtime work = _ = shell "rm -rf \"$0/all-units\" && mkdir -p \"$0/all-units\" && for d in \"$0\"/*/units; do cp -n \"$d\"/*.s \"$0/all-units/\" 2>/dev/null; done; true" [work];
  ls = rows (shell "cat \"$0\"/all-units/*.s \"$0\"/*/out.s | grep -oE '[[:space:]](bl|b|b\\.[a-z]+|call|jal|jmp)[[:space:]]+_?fpr_[A-Za-z0-9_]+' | sed -E 's/.*[[:space:]]_?(fpr_)/\\1/' | sort | uniq -c" [work]);
  count prefixes = sum (List.map (fn l -> case String.words l of [n, symbol] -> if List.any (matches symbol) prefixes then num n else 0 | _ -> 0) ls);
  List.map (fn c -> plain "runtime" (first c) (count (second c))) classes.

header = "section\titem\treason\tsites\tin recursive group\tin receive loop".
platform u = String.trim (shell "uname -sm" []).
table : unsafe String -> String.
table work = String.join "\n" (List.concat [[header], remarks work, regions work, precond work, typed work, runtime work]) + "\n".
recorded root = path = "{root}/bench/decline-census.tsv"; if H.isFile path then shell "cat \"$0\"" [path] else "".
compare old new = was = rows old; now = rows new;
  gone = List.filter (fn l -> not (List.any (fn m -> m == l) now)) was;
  come = List.filter (fn l -> not (List.any (fn m -> m == l) was)) now;
  if gone == [] and come == [] then print "decline census: as recorded" else
    _ = print "decline census: differs from bench/decline-census.tsv (FPR_CENSUS_RECORD=1 records it)" >>
        List.map (fn l -> print "  - {l}") gone;
    _ = List.map (fn l -> print "  + {l}") come; Unit.
main : unsafe Unit -> Unit.
main u = root = H.root Unit; given = H.envOr "FPR_CENSUS_WORK" "";
  work = (if given == "" then tempDir "fpr-decline-census" else given);
  files = programs root;
  results = (if given == "" then H.parallel (H.cpus Unit) (List.map (job root work) files) else []);
  failed = List.filter (fn r -> exitOf r != 0) results;
  _ = (if failed == [] then Unit else error "decline census: these did not compile: {List.map nameOf failed}");
  mark = "# platform: {platform Unit}; programs: {List.fold (fn a x -> a + 1) 0 files}\n";
  new = mark + table work;
  _ = print new;
  old = recorded root;
  if H.envOr "FPR_CENSUS_RECORD" "0" == "1" then _ = shell "rm -f \"$0\"" ["{root}/bench/decline-census.tsv"]; _ = H.writeFile "{root}/bench/decline-census.tsv" (unwrap (Utf8.encode new)); print "decline census: recorded"
  else if old == "" then print "decline census: nothing recorded"
  else if not (String.startsWith mark old) then print "decline census: recorded on another platform or corpus, not compared"
  else compare old new.
>! main Unit.
