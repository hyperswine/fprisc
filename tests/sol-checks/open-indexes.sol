# Intent: hold the number of unproved indexes in what Builtin compiles
# (docs/2026-12-25-INDEXING-DECISION.md, decided 25 Dec 2026).
# An index nothing proves is a failed precondition when it misses, and Builtin
# is to refuse one as it refuses every other unproved precondition. It cannot
# yet: the prelude and the std modules a Builtin program may import held 139
# of them when the rule was decided. Until they are gone this check holds them
# to std/open-indexes.tsv: a new one fails the check, and one that was proved
# fails it too until its row is lowered, so the file never overstates what is
# left. It catches a new string loop written without its bounds, which would
# otherwise only show the day the refusal is switched on.
H = use "helpers".
rowOf line = case String.split 9 line of n :: k :: _ -> [(n, parseInt k)] | _ -> [].
ledger root = List.concat (List.map rowOf (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath "{root}/std/open-indexes.tsv")))).
lowModules root = List.concat (List.map (fn line -> case String.split 9 line of
    n :: l :: _ -> if l == "core" or l == "builtin" then [n] else []
  | _ -> []) (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath "{root}/std/layers.tsv")))).
# "open index: NAME -> OP (...)": the NAME of each such line
opened out = List.concat (List.map (fn line -> case String.split 32 line of
    "open" :: "index:" :: name :: _ -> [name]
  | _ -> []) (String.lines out)).
count name names = List.len (List.filter (fn n -> n == name) names).
uniq names = List.fold (fn acc n -> if List.has n acc then acc else List.append acc [n]) [] names.
env root work = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_OPEN_INDEXES","1")].
probe root work name flags body =
  path = "{work}/{name}.fpr";
  _ = H.writeFile path (unwrap (Utf8.encode body));
  ProcessResult code out err = H.call (List.append ["{root}/fpr","compile"] (List.append flags ["--check-only",path,"/dev/null"])) (env root work) 600000;
  if code == 0 then opened "{out}{err}" else error "open-indexes: {name} does not compile\n{out}{err}".
check : Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-open-indexes";
  imports = String.join "" (List.map (fn m -> "M{String.replace "/" "x" m} = use \"std/{m}\".\n") (lowModules root));
  found = probe root work "std" [] "{imports}main = print 1.\n";
  # the prelude alone, as Builtin compiles it: nothing there that the first list lacks
  builtin = probe root work "prelude-builtin" ["--system=bare-metal"] "profile builtin.\nmain = print 1.\n";
  rows = ledger root;
  apart = List.map (fn n -> _ = print "FAIL {n}: Builtin's prelude has an unproved index that the Base one lacks"; "builtin:{n}") (List.filter (fn n -> not (List.has n found)) (uniq builtin));
  grown = List.concat (List.map (fn n -> have = count n found; (case List.filter (fn r -> (name, _) = r; name == n) rows of
        (_, allowed) :: _ -> if have > allowed then _ = print "FAIL {n}: {have} unproved indexes, std/open-indexes.tsv has {allowed}: state where the new index may be, or test it"; ["grown:{n}"] else []
      | [] -> _ = print "FAIL {n}: {have} unproved indexes in a function std/open-indexes.tsv does not list: state where the index may be, or test it"; ["new:{n}"])) (uniq found));
  stale = List.concat (List.map (fn r -> (n, allowed) = r; have = count n found;
      if have < allowed then _ = print "FAIL {n}: {have} unproved indexes now, std/open-indexes.tsv still says {allowed}: lower the row{if have == 0 then " (remove it)" else ""}"; ["stale:{n}"] else []) rows);
  failed = List.append apart (List.append grown stale);
  if failed == [] then print "open indexes: {List.len found} in {List.len rows} functions of the prelude and the low-layer std modules, as listed: PASS" else error "open-indexes: {failed}".
>! check Unit.
