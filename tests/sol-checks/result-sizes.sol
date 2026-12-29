# Result-size facts before composing source resource equations (port of the
# retired tests/check_result_sizes.py, without its --baseline/--record modes).
# A forged size annotation and a false recursive size invariant are refused;
# substring bounds compose from the actual code, not the annotation text; the
# std list size lemmas prove; byte-string lengths and the minimum-range overflow
# trap are preserved; a body with 2^40 paths compiles in bounded memory. Every
# build uses --cost --harts 4 with regions off.
H = use "helpers".
J = use "std/jsondoc".
strings size bound = "make : Int -> String | size make <= {size}.\nmake n = String.sub \"abcdefgh\" 0 n.\ncombine : Int -> String{bound}.\ncombine n = String.cat (make n) (make n).\nmain = print (String.len (combine 8)).\n".
duplicate = "duplicate : (xs : List Int | measure xs) -> List Int | size duplicate <= len xs.\nduplicate xs = case xs of [] -> [] | x :: r -> x :: x :: duplicate r.\ncopy : (xs : List Int | measure xs) -> List Int.\ncopy xs = case xs of [] -> [] | x :: r -> x :: copy r.\ncombine : (xs : List Int) -> List Int | alloc combine <= 72 * len xs + 72.\ncombine xs = copy (duplicate xs).\nmain = combine [1,2,3].\n".
library = "L = use \"std/list\".\nmain =\n  _ = print (L.length (L.repeat (-3) 7));\n  _ = print (L.length (L.range 4 2));\n  _ = print (L.length (L.range 4611686018427387903 4611686018427387903));\n  _ = print (L.length (L.map (fn x -> x + 1) [1,2,3]));\n  _ = print (L.length (L.zip [1,2,3] [4,5]));\n  _ = print (L.length (L.unique [1,2,1,3,2]));\n  print (L.length (L.append [1,2] [3,4,5])).\n".
byteString = "literal = \"éλ🙂\\x00\\xff\".\nmain = print (String.len literal).\n".
# The range ends at the smallest tagged Int: exact Int (v1.0) must answer 1, where
# it used to overflow; a size lemma must not turn that into a trap or a wrong count.
minTrap = "L = use \"std/list\".\nmain = _ = print \"before\"; print (L.length (L.range (0 - 4611686018427387903 - 1) (0 - 4611686018427387903 - 1))).\n".
# A String result after 40 two-way branches in sequence: 2^40 paths. The size
# analysis follows paths one by one, so it must give up on this function (its
# size is unknown) instead of following them; it once ran a compile past 40 GiB.
branchy = steps = List.map (fn i -> "  c{i} = (if n > {i} then 1 else 2);\n") (List.range 1 40);
  total = String.join " + " (List.map (fn i -> "c{i}") (List.range 1 40));
  "report : Int -> String.\nreport n =\n" + String.join "" steps + "  if {total} > 0 then \"branchy: HOLDS\" else \"branchy: FAILED\".\nmain = print (report (String.len \"abcdef\")).\n".
must what ok detail = if ok then Unit else error "{what}\n{detail}".
envFor root work probe = List.append [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache"),("FPR_NO_CALL_REGIONS","1"),("FPR_NO_LOOP_REGIONS","1")]
  (if probe then [("FPR_COST_PROBE","1"),("FPR_COST_REPORT","1")] else []).
build root work name source probe = src = "{work}/{name}.fpr"; exe = "{work}/{name}";
  _ = H.writeFile src (unwrap (Utf8.encode source));
  ProcessResult code out err = H.call ["{root}/fpr","build","--cost",src,"--harts","4","-o",exe] (envFor root work probe) 240000;
  (code, out, err, exe).
costProbe err = case List.filter (fn l -> String.contains "[fpr cost] " l) (String.lines err) of
  l :: _ -> i = String.indexOf "[fpr cost] " l; obj = unwrap (J.parse (String.slice l (i + 11) (String.len l)));
    (unwrap (J.get "alloc_requests" obj |>? J.num), unwrap (J.get "alloc_bytes" obj |>? J.num))
| [] -> (0 - 1, 0 - 1).
# Returns the failed item "allocation-counters" when the probe counters differ.
execute root work name exe probe expected = List.concat (List.map (fn h ->
  ProcessResult code out err = H.call [exe] (("FPR_HARTS",h) :: envFor root work probe) 30000;
  must "{name} on {h} harts: exit {code}, stdout {out}" (code == 0 and out == expected) err >>
  counters probe name h err) ["1","4"]).
counters probe name h err = if not probe then [] else
  (r, b) = costProbe err;
  if r == 1 and b == 48 then [] else
    _ = print "FAIL allocation-counters: {name} on {h} harts: {r} requests / {b} bytes, want 1 / 48"; ["allocation-counters"].
# "  name@...: declared size ... PROVEN"
sizeProven out name = List.any (fn l -> String.startsWith "  {name}@" l and String.contains ": declared size" l and String.endsWith "PROVEN" l) (String.lines out).
# "combine: declared alloc <= 80   derived 80   PROVEN", whitespace-insensitive
squash l = String.join " " (String.words l).
main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-result-sizes";
  _ = List.map (fn c -> (name, source) = c; (code, out, err, exe) = build root work name source False;
      must "{name} must be refused with COST: ERRORS (exit {code})" (code != 0 and String.contains "COST: ERRORS" err) (out + err))
    [("forged-string-size", strings 0 " | alloc combine <= 64"), ("false-recursive-invariant", duplicate)];
  _ = print "Forged size annotation and false recursive size invariant refused PASS";
  failed = List.concat (List.map (fn c -> (label, size) = c; (code, out, err, exe) = build root work label (strings size " | alloc combine <= 80") True;
      _ = must "{label}: build exit {code}" (code == 0) (out + err);
      lines = List.map squash (String.lines out);
      # each `make n` is a substring: no longer than n, nor than the 8 bytes it reads
      _ = must "{label}: combine alloc <= 80 not PROVEN from the substrings" (List.any (fn l -> String.contains "combine: declared alloc <= 80 derived 2·min(8, max(0, n)) + 64 PROVEN" l) lines) out >>
          must "{label}: make size <= {size} not verified size <= 8" (List.any (fn l -> String.contains "make: declared size <= {size} verified size <= 8" l) lines) out;
      execute root work label exe True "16\n") [("false-annotation", 0), ("correct-annotation", 8)]);
  _ = print "Actual substring upper bounds compose independently of annotation text on 1/4 harts{if failed == [] then " PASS" else " (allocation counters differ)"}";
  (lc, lout, lerr, lexe) = build root work "library" library False;
  _ = must "library build exit {lc}" (lc == 0) (lout + lerr);
  missing = List.filter (fn n -> not (sizeProven lout n)) ["range","repeat","reverse","append","map","indexedMap","filter","filterMap","take","drop","zip","zipWith","unique","sortWith","sortBy"];
  _ = must "std/list size lemmas not PROVEN: {missing}" (missing == []) lout >>
      execute root work "library" lexe False "0\n0\n1\n3\n2\n3\n5\n" >>
      print "Standard list size proofs, including unique and sorting, and signed endpoints PASS";
  (bc, bout, berr, bexe) = build root work "byte-string" byteString False;
  _ = must "byte-string build exit {bc}" (bc == 0) (bout + berr) >>
      execute root work "byte-string" bexe False "10\n" >>
      print "UTF-8 and raw byte payload lengths preserve native outputs PASS";
  (tc, tout, terr, texe) = build root work "minimum-trap" minTrap False;
  _ = must "minimum-trap build exit {tc}" (tc == 0) (tout + terr) >>
      List.map (fn h -> ProcessResult rc ro re = H.call [texe] (("FPR_HARTS",h) :: envFor root work False) 30000;
      must "minimum-trap on {h} harts: want exit 0 and stdout 'before' then the exact length 1, got exit {rc}" (rc == 0 and ro == "before\n1\n") (ro + re)) ["1","4"];
  _ = print "Size lemmas at the Int endpoint keep the exact answer and its effect prefix PASS";
  # A 2 GiB heap cap turns a path blow-up into a failed build, not a stuck
  # machine. GHCRTS, not +RTS: `fpr build` runs the compile as a child process.
  src = "{work}/branchy.fpr"; bexe2 = "{work}/branchy";
  _ = H.writeFile src (unwrap (Utf8.encode branchy));
  ProcessResult pc pout perr = H.call ["{root}/fpr","build","--cost",src,"--harts","4","-o",bexe2] (("GHCRTS","-M2g") :: envFor root work False) 120000;
  _ = must "branchy: build exit {pc} (want 0 within a 2 GiB heap)" (pc == 0) (pout + perr) >>
      execute root work "branchy" bexe2 False "branchy: HOLDS\n" >>
      print "A body with 2^40 paths gets no size lemma and compiles in bounded memory PASS";
  H.settle "result-sizes" root (List.fold (fn acc i -> if List.has i acc then acc else List.append acc [i]) [] failed).
>! main Unit.
