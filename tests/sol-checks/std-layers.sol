# Std layers (v1.0 core spec Q7 and §2.2; goal amendment 8 Dec 2026 §1): every
# std module declares its layer in std/layers.tsv, and imports only go down
# core < builtin < base < extbase. `app` modules are application-specific and
# leave std (Q7); nothing outside `app` may import one. A finding is
# "std-layers:<module>" (a module without one row, a row without a module, or
# a module importing above its layer), or "std-layers:identities" when
# std/layer-identities.tsv (the release-owned hash-to-layer rows the gate
# classifies pinned store blobs by) fails `sol tools/std-identities.sol check`;
# known gaps are rows in tests/sol-checks-known-failures.tsv.
H = use "helpers".
rank layer = case layer of
    "core" -> 0
  | "builtin" -> 1
  | "base" -> 2
  | "extbase" -> 3
  | "app" -> 4
  | _ -> -1.
fprStem n = if Str.endsWith ".fpr" n then [Str.slice n 0 (Str.len n - 4)] else [].
dropPrefix pre s = if Str.startsWith pre s then Str.slice s (Str.len pre) (Str.len s) else s.
# `X = use "PATH".` outside a comment: PATH without a pin, `std/`, `../std/` or `.fpr`
importOf line = if Str.startsWith "#" (Str.trim line) then [] else
  (case Str.split 34 line of
      before :: path :: _ -> if Str.endsWith "use " before then
          (case Str.split 35 path of p :: _ -> [dropPrefix "./" (dropPrefix "std/" (dropPrefix "../std/" (if Str.endsWith ".fpr" p then Str.slice p 0 (Str.len p - 4) else p)))] | [] -> [])
        else []
    | _ -> []).
dirOf m = case Str.split 47 m of d :: _ :: _ -> d | _ -> "".
layerOf table m = case List.filter (fn r -> (n, l) = r; n == m) table of (n, l) :: _ -> l | [] -> "".
resolve table m p = if Str.startsWith "../" p then dropPrefix "../" p else if layerOf table p != "" then p
  else if dirOf m != "" and layerOf table "{dirOf m}/{p}" != "" then "{dirOf m}/{p}" else "".
importFindings root table m =
  deps = List.filter (fn p -> p != "" and p != m) (List.map (resolve table m) (List.concat (List.map importOf (Str.lines (readPath "{root}/std/{m}.fpr")))));
  mine = layerOf table m;
  bad = List.filter (fn p -> (rank (layerOf table p) > rank mine) or (layerOf table p == "app" and mine != "app")) deps;
  _ = List.map (fn p -> print "{m} ({mine}) imports {p} ({layerOf table p})") bad;
  if bad == [] then [] else ["std-layers:{m}"].
rowOf line = case Str.split 9 line of n :: l :: _ -> [(n, l)] | _ -> [].
>! root = H.root Unit;
  table = List.concat (List.map rowOf (List.filter (fn l -> l != "" and not (Str.startsWith "#" l)) (Str.lines (readPath "{root}/std/layers.tsv"))));
  entries = ls "{root}/std";
  dirs = List.filter (fn d -> isDir "{root}/std/{d}") entries;
  nested = List.map (fn d -> List.map (fn n -> "{d}/{n}") (List.concat (List.map fprStem (ls "{root}/std/{d}")))) dirs;
  modules = List.append (List.concat (List.map fprStem entries)) (List.concat nested);
  names = List.map (fn r -> (n, l) = r; n) table;
  unrowed = List.filter (fn m -> List.len (List.filter (fn n -> n == m) names) != 1) modules;
  _ = List.map (fn m -> print "{m}: needs exactly one row in std/layers.tsv") unrowed;
  stale = List.filter (fn n -> not (List.has n modules)) names;
  _ = List.map (fn n -> print "{n}: a row in std/layers.tsv but no std/{n}.fpr") stale;
  badLayer = List.filter (fn r -> (n, l) = r; rank l < 0) table;
  _ = List.map (fn r -> (n, l) = r; print "{n}: unknown layer {l}") badLayer;
  upward = List.concat (List.map (importFindings root table) (List.filter (fn m -> List.has m names) modules));
  ProcessResult icode iout ierr = H.call ["{root}/fpr","sol","{root}/tools/std-identities.sol","check"] [("FPR_HOME",root),("FPR_PATH",root)] 600000;
  _ = print (Str.trim (iout + ierr));
  identity = if icode == 0 then [] else ["std-layers:identities"];
  findings = List.concat [List.map (fn m -> "std-layers:{m}") unrowed, List.map (fn n -> "std-layers:{n}") stale, List.map (fn r -> (n, l) = r; "std-layers:{n}") badLayer, upward, identity];
  _ = print "std layers: {List.len modules} modules, {List.len table} rows, {List.len findings} findings";
  H.settle "std-layers" root findings.
