# std/layer-identities.tsv: the std module, and its layer, that a pinned hash
# is (docs/2026-12-09-STD-LAYER-GATE.md, "Pinned std modules").
#
# A pin outlives the std it was made against: once std/actor changes,
# `use "std/actor#b3:…"` resolves from the project's .fpr store, a file named
# by its hash with no layers.tsv beside it. The gate (compiler/Layers.hs)
# classifies such a blob by its hash's row: `b3:HASH<TAB>MODULE<TAB>LAYER<TAB>VERSION`.
# The file is release-owned: rows are added here when a version is cut, and
# never edited or removed. Where one hash has more than one row, the last is
# its layer (a module reclassified without changing). A hash with no row
# stays unclassified.
#
#   sol tools/std-identities.sol write VERSION     add a row for each std module of this
#                                                  tree whose hash's last row is not its
#                                                  module and layer already
#   sol tools/std-identities.sol check             every row is well formed, no hash names
#                                                  two modules, and a hash this tree has
#                                                  ends in its module and layer
#   sol tools/std-identities.sol check --release   also: every std module of this tree has
#                                                  its row (the version commit of a release)
#
# Run it from the tree's root after `make fpr`: a hash is what `fpr pin`
# writes. The std-layers check runs `check` in CI.
B = use "../sol/lib/base".
layers = ["core", "builtin", "base", "extbase", "app"].
identityFile root = "{root}/std/layer-identities.tsv".
here u = ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["pwd", "-P"] "" [] "" 5000));
  if code != 0 then error err
  else if not (exists "{String.trim out}/std/layers.tsv") then error "std-identities: run it from the fprisc tree's root"
  else String.trim out.
rowsIn text = List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines text).
# std/layers.tsv: (module, layer), in its order
catalogue root = List.concat (List.map (fn l -> case String.split 9 l of m :: layer :: _ -> [(m, layer)] | _ -> []) (rowsIn (readPath "{root}/std/layers.tsv"))).
# std/layer-identities.tsv: (line, its fields)
identities root = List.map (fn l -> (l, String.split 9 l)) (rowsIn (readPath (identityFile root))).
# the hash `fpr pin` writes for each module, in order
hashes root mods =
  work = tempDir "std-identities";
  src = "{work}/all.fpr";
  numbered = List.zip (List.range 0 (List.len mods - 1)) mods;
  _ = B.writeTextNow src (String.join "" (List.map (fn p -> (i, m) = p; "M{i} = use \"{root}/std/{m}\".\n") numbered) + "main = 0.\n");
  ProcessResult code out err = unwrap (Proc.runNow (ProcessSpec ["{root}/fpr", "pin", src] work [("FPR_HOME", root), ("FPR_PATH", root)] "" 600000));
  if code != 0 then error "std-identities: fpr pin failed:\n{out}{err}"
  else List.map hashOf (List.take (List.len mods) (String.lines (readPath src))).
hashOf line = case String.split 35 line of _ :: pin :: _ -> String.slice pin 3 35 | _ -> error "std-identities: no pin in `{line}`".
hexDigit c = (c >= 48 and c <= 57) or (c >= 97 and c <= 102).
wellFormed fields = case fields of
    [h, m, l, v] -> String.startsWith "b3:" h and String.len h == 35 and List.all hexDigit (String.codes (String.slice h 3 35)) and m != "" and List.has l layers and v != ""
  | _ -> False.
hashIs h fields = case fields of x :: _ -> x == "b3:{h}" | [] -> False.
# the (module, layer) of the last row for a hash, if any
lastFor rows h = case List.filter (fn r -> (_, fs) = r; hashIs h fs) rows of
    [] -> []
  | some -> (_, fs) = List.last some; (case fs of _ :: m :: l :: _ -> [(m, l)] | _ -> []).
# this tree's std: ((module, layer), hash)
thisTree root = cat = catalogue root; List.zip cat (hashes root (List.map (fn r -> (m, _) = r; m) cat)).
addRows root version =
  rows = identities root;
  fresh = List.filter (fn t -> ((m, l), h) = t; lastFor rows h != [(m, l)]) (thisTree root);
  old = readPath (identityFile root);
  text = (if String.endsWith "\n" old then old else old + "\n") + String.join "" (List.map (fn t -> ((m, l), h) = t; "b3:{h}\t{m}\t{l}\t{version}\n") fresh);
  _ = writePath (identityFile root) text;
  print "std/layer-identities.tsv: {List.len fresh} rows added as {version}, {List.len rows + List.len fresh} in all".
moduleOf fields = case fields of _ :: m :: _ -> m | _ -> "".
checkRows root release =
  rows = identities root;
  malformed = List.filter (fn r -> (_, fs) = r; not (wellFormed fs)) rows;
  _ = List.map (fn r -> (line, _) = r; print "malformed row (b3:HASH, module, layer, version): {line}") malformed;
  good = List.filter (fn r -> (_, fs) = r; wellFormed fs) rows;
  listed = List.fold (fn acc r -> (_, fs) = r; h = (case fs of x :: _ -> String.slice x 3 35 | [] -> ""); if List.has h acc then acc else List.append acc [h]) [] good;
  clashes = List.filter (fn h -> names = List.fold (fn acc r -> (_, fs) = r; if hashIs h fs and not (List.has (moduleOf fs) acc) then moduleOf fs :: acc else acc) [] good; List.len names > 1) listed;
  _ = List.map (fn h -> print "b3:{h} names more than one module") clashes;
  tree = thisTree root;
  disagree = List.filter (fn t -> ((m, l), h) = t; case lastFor good h of [] -> False | x :: _ -> x != (m, l)) tree;
  _ = List.map (fn t -> ((m, l), h) = t; print "{m} (b3:{h}) is {l} in std/layers.tsv, but its last row says otherwise: add a row with `write`") disagree;
  missing = if release then List.filter (fn t -> ((m, l), h) = t; lastFor good h == []) tree else [];
  _ = List.map (fn t -> ((m, l), h) = t; print "{m} (b3:{h}) has no row: a release writes one with `write VERSION`") missing;
  problems = List.len malformed + List.len clashes + List.len disagree + List.len missing;
  _ = print "std/layer-identities.tsv: {List.len rows} rows, {List.len listed} hashes, {List.len tree} std modules, {problems} problems";
  if problems == 0 then Unit else error "std-identities: {problems} problems".
>! root = here Unit;
  case args Unit of
    ["write", version] -> addRows root version
  | ["check"] -> checkRows root False
  | ["check", "--release"] -> checkRows root True
  | _ -> error "usage: sol tools/std-identities.sol write VERSION | check [--release]".
