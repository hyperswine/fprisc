# Compile a map with an observable callback. Inspect only main, since the
# module table keeps unused range workers alive as well.
H = use "helpers".
probe root work label lib fused =
  src = "{work}/{label}.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode ("L = use \"{lib}\".\n" +
    "logIt i = _ = print i; i.\nmain = print (L.map logIt (L.range 1 3)).\n")));
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix",src,"{work}/{label}.s"]
    (("FPR_TYPED_IR","dump") :: env) 120000;
  dump = out + err;
  at = String.indexOf "typed-ir: | fn main " dump;
  _ = (if code != 0 or at < 0 then error "{label}: no main in dump {dump}" else Unit);
  rest = String.slice dump (at + 16) (String.len dump);
  next = String.indexOf "typed-ir: | fn " rest;
  body = if next < 0 then rest else String.slice rest 0 next;
  _ = (if String.contains "call _rangeGo@" body == fused then error "{label}: unexpected range materialization {body}" else Unit);
  ProcessResult status stdout stderr = H.call ["{root}/fpr","run",src] env 120000;
  if status == 0 and stdout == "1\n2\n3\n[1, 2, 3]\n" then Unit else error "{label}: {stdout}{stderr}".
# Verify takeWhile / concatMap / zipWith / zip fusion rules eliminate
# intermediate list workers while preserving strict trap safety when an
# overflowing map callback could be skipped by takeWhile or zipWith.
checkChain root work =
  src = "{work}/chains.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode (
    "L = use \"std/list\".\n" +
    "first (a, _) = a.\n" +
    "f_fold_tw xs = L.fold (fn a x -> a + x) 0 (L.takeWhile (fn x -> x < 5) xs).\n" +
    "f_len_tw xs = L.length (L.takeWhile (fn x -> x < 5) xs).\n" +
    "f_tw_tw xs = L.takeWhile (fn x -> x != 3) (L.takeWhile (fn x -> x < 5) xs).\n" +
    "f_map_tw xs = L.map (fn x -> x * 10) (L.takeWhile (fn x -> x < 4) xs).\n" +
    "f_tw_map_safe xs = L.takeWhile (fn p -> first p < 4) (L.map (fn x -> (x, x)) xs).\n" +
    "f_tw_map_unsafe xs = L.takeWhile (fn y -> y < 8) (L.map (fn x -> x * 2) xs).\n" +
    "f_fold_cm xs = L.fold (fn a x -> a + x) 0 (L.concatMap (fn x -> [x, x + 1]) xs).\n" +
    "f_len_cm xs = L.length (L.concatMap (fn x -> [x, x + 1]) xs).\n" +
    "f_cm_map xs = L.concatMap (fn x -> [x, x]) (L.map (fn x -> x + 1) xs).\n" +
    "f_cm_filt xs = L.concatMap (fn x -> [x, x * 2]) (L.filter (fn x -> x > 1) xs).\n" +
    "f_map_cm xs = L.map (fn x -> x * 3) (L.concatMap (fn x -> [x, x + 1]) xs).\n" +
    "f_filt_cm xs = L.filter (fn x -> x > 2) (L.concatMap (fn x -> [x, x + 1]) xs).\n" +
    "f_fold_zw xs ys = L.fold (fn a x -> a + x) 0 (L.zipWith (fn x y -> x * y) xs ys).\n" +
    "f_len_zw_safe xs ys = L.length (L.zipWith (fn x y -> x == y) xs ys).\n" +
    "f_len_zip xs ys = L.length (L.zip xs ys).\n" +
    "f_map_zw xs ys = L.map (fn x -> x + 1) (L.zipWith (fn x y -> x * y) xs ys).\n" +
    "f_zw_mapl_safe xs ys = L.zipWith (fn p y -> first p + y) (L.map (fn x -> (x, x)) xs) ys.\n" +
    "f_zw_mapr_safe xs ys = L.zipWith (fn x p -> x + first p) xs (L.map (fn y -> (y, y)) ys).\n" +
    "f_zip_map_safe xs ys = L.zip (L.map (fn x -> (x, x)) xs) ys.\n" +
    "main =\n" +
    "  xs = [1, 2, 3, 4, 5, 6]; ys = [10, 20, 30];\n" +
    "  _ = print (f_fold_tw xs);\n" +
    "  _ = print (f_len_tw xs);\n" +
    "  _ = print (f_tw_tw xs);\n" +
    "  _ = print (f_map_tw xs);\n" +
    "  _ = print (f_tw_map_safe [1, 2, 3, 4, 5]);\n" +
    "  _ = print (f_tw_map_unsafe xs);\n" +
    "  _ = print (f_fold_cm [1, 2, 3]);\n" +
    "  _ = print (f_len_cm [1, 2, 3]);\n" +
    "  _ = print (f_cm_map [1, 2]);\n" +
    "  _ = print (f_cm_filt [1, 2, 3]);\n" +
    "  _ = print (f_map_cm [1, 2]);\n" +
    "  _ = print (f_filt_cm [1, 2, 3]);\n" +
    "  _ = print (f_fold_zw xs ys);\n" +
    "  _ = print (f_len_zw_safe [1, 2, 3, 4, 5] [10, 20]);\n" +
    "  _ = print (f_len_zip xs ys);\n" +
    "  _ = print (f_map_zw xs ys);\n" +
    "  _ = print (f_zw_mapl_safe [1, 2, 3, 4, 5] [10, 20]);\n" +
    "  _ = print (f_zw_mapr_safe [1, 2, 3, 4, 5] [10, 20]);\n" +
    "  print (f_zip_map_safe [1, 2, 3] [10, 20]).\n")));
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix",src,"{work}/chains.s"]
    (("FPR_TYPED_IR","dump") :: env) 120000;
  dump = out + err;
  _ = (if code != 0 then error "chains compile failed: {dump}" else Unit);
  fnBody = fn name -> (
    at = String.indexOf "typed-ir: | fn {name} " dump;
    _ = (if at < 0 then error "missing {name} in dump" else Unit);
    rest = String.slice dump (at + 16) (String.len dump);
    next = String.indexOf "typed-ir: | fn " rest;
    if next < 0 then rest else String.slice rest 0 next
  );
  checkSingle = fn name -> (
    b = fnBody name;
    if String.contains "$typed.mono.{name}.3" b then error "{name} did not fuse: {b}" else Unit
  );
  checkTwo = fn name -> (
    b = fnBody name;
    if not (String.contains "$typed.mono.{name}.3" b) then error "{name} should have refused unsafe fusion: {b}" else Unit
  );
  checkSingle "f_fold_tw";
  checkSingle "f_len_tw";
  checkSingle "f_tw_tw";
  checkSingle "f_map_tw";
  checkSingle "f_tw_map_safe";
  checkTwo "f_tw_map_unsafe";
  checkSingle "f_fold_cm";
  checkSingle "f_len_cm";
  checkSingle "f_cm_map";
  checkSingle "f_cm_filt";
  checkSingle "f_fold_zw";
  checkSingle "f_map_zw";
  checkSingle "f_zw_mapl_safe";
  checkSingle "f_zw_mapr_safe";
  checkSingle "f_zip_map_safe";
  _ = (if not (String.contains "_lengthZipWithGo@" (fnBody "f_len_zw_safe")) then error "f_len_zw_safe did not fuse" else Unit);
  _ = (if not (String.contains "_lengthZipWithGo@" (fnBody "f_len_zip")) then error "f_len_zip did not fuse" else Unit);
  ProcessResult status stdout stderr = H.call ["{root}/fpr","run",src] env 120000;
  expected = "10\n4\n[1, 2]\n[10, 20, 30]\n[(1, 1), (2, 2), (3, 3)]\n[2, 4, 6]\n15\n6\n[2, 2, 3, 3]\n[2, 4, 3, 6]\n[3, 6, 6, 9]\n[3, 3, 4]\n140\n2\n3\n[11, 41, 91]\n[11, 22]\n[11, 22]\n[((1, 1), 10), ((2, 2), 20)]\n";
  if status == 0 and stdout == expected then Unit else error "chains runtime mismatch: {stdout}{stderr}".

# The prelude's List.map and List.fold in a std/list pipeline. The pass knew std/list's
# names only, so `L.range 1 n |> List.map f |> L.sum` built both lists (229 instructions a
# step on RV64 where the all-std/list spelling took 23). Each function here must lose its
# range worker, and the callback must still see the elements in order, each once.
checkMixed root work =
  src = "{work}/mixed.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode (
    "L = use \"std/list\".\n" +
    "logIt i = _ = print i; i.\n" +
    "m_piped n = L.range 1 n |> List.map (fn v -> v + 1) |> L.sum.\n" +
    "m_fold n = List.fold (fn a v -> a + v) 0 (L.map (fn v -> v * 2) (L.range 1 n)).\n" +
    "m_both n = List.fold (fn a v -> a + v) 0 (List.map (fn v -> v * 2) (L.range 1 n)).\n" +
    "m_alone n = List.map (fn v -> v + 1) (L.range 1 n).\n" +
    "m_seen n = List.fold (fn a v -> a + v) 0 (List.map logIt (L.range 1 n)).\n" +
    "main = _ = print (m_piped 100); _ = print (m_fold 100); _ = print (m_both 100);\n" +
    "  _ = print (m_alone 3); _ = print (m_seen 3); print (List.map logIt [7, 8], List.fold (fn a v -> a - v) 0 [1, 2]).\n")));
  env = [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","compile","--system=posix",src,"{work}/mixed.s"]
    (("FPR_TYPED_IR","dump") :: env) 120000;
  dump = out + err;
  _ = (if code != 0 then error "mixed: compile failed {dump}" else Unit);
  fnBody name = (
    at = String.indexOf "typed-ir: | fn {name} " dump;
    _ = (if at < 0 then error "mixed: no {name} in dump" else Unit);
    rest = String.slice dump (at + 16) (String.len dump);
    next = String.indexOf "typed-ir: | fn " rest;
    if next < 0 then rest else String.slice rest 0 next);
  fused name = if String.contains "_rangeGo@" (fnBody name) then error "mixed: {name} still builds its range" else Unit;
  _ = List.map fused ["m_piped", "m_fold", "m_both", "m_alone", "m_seen"];
  ProcessResult status stdout stderr = H.call ["{root}/fpr","run",src] env 120000;
  expected = "5150\n10100\n10100\n[2, 3, 4]\n1\n2\n3\n6\n7\n8\n([7, 8], -3)\n";
  if status == 0 and stdout == expected then Unit else error "mixed runtime mismatch: {stdout}{stderr}".

>! root = H.root Unit;
  work = tempDir "traversal-fusion";
  text = readPath "{root}/std/list.fpr";
  prefix = String.slice text 0 (String.indexOf "# `map (fn x -> if p x" text);
  source = String.replace " = use \"" " = use \"std/" prefix;
  fake = String.replace "f i :: acc" "f (i + 1) :: acc" source;
  _ = (if source == fake then error "missing forward worker" else Unit);
  H.writeFile "{work}/copy.fpr" (unwrap (Utf8.encode source)) >>
  H.writeFile "{work}/fake.fpr" (unwrap (Utf8.encode fake)) >>
  probe root work "forward" "std/list" True >>
  probe root work "equivalent" "copy" True >>
  probe root work "lookalike" "fake" False >>
  checkChain root work >>
  checkMixed root work >>
  print "forward range, takeWhile, concatMap, zipWith, prelude map and fold fusion and lookalike refusal PASS".
