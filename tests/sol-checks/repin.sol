# The 1.0 module hash (compiler/Blake3.hs): a pin is #b3: and 32 hex digits, a
# pre-1.0 16-hex pin is refused with the re-pin command, and `fpr repin`
# (compiler/Repin.hs) moves a tree's pins, .fpr/store and .fpr/versions.db over.
H = use "helpers".
text s = unwrap (Utf8.encode s).
fpr root work env argv = ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr"] argv) work env "" 300000)); (c, o + e).
expect what ok out = if ok then Unit else error "repin: {what}:\n{out}".
inDir work argv = ProcessResult c _ e = unwrap (Proc.runNow (ProcessSpec argv work [] "" 5000));
  if c == 0 then Unit else error "repin: {argv}: {e}".
has needle file work = ProcessResult c _ _ = unwrap (Proc.runNow (ProcessSpec ["grep","-qF",needle,file] work [] "" 5000)); c == 0.
present file work = ProcessResult c _ _ = unwrap (Proc.runNow (ProcessSpec ["test","-e",file] work [] "" 5000)); c == 0.
>! root = H.root Unit; work = tempDir "fpr-repin";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  lib = "f : Int -> Int .\nf x = x + 1.\n";
  _ = H.writeFile "{work}/a.fpr" (text lib);
  # a tree from before 1.0: a 16-hex pin to a committed blob (no scratch file
  # at gone/a), its versions.db line, and a version whose blob is long gone
  _ = inDir work ["mkdir","-p",".fpr/store"];
  _ = H.writeFile "{work}/.fpr/store/00000000000000aa.fpr" (text lib);
  _ = H.writeFile "{work}/.fpr/versions.db" (text "z v1.0 00000000000000bb\na v1.0 00000000000000aa\n");
  _ = H.writeFile "{work}/main.fpr" (text "# main\nA = use \"gone/a#00000000000000aa\".\nmain = print (A.f 41).\n");
  # 1. the old pin is refused, and the refusal prints the re-pin command
  (c1, o1) = fpr root work env ["run","main.fpr"];
  _ = expect "a 16-hex pin is refused with the command" (c1 != 0 and Str.contains "pre-1.0 module hash" o1 and Str.contains "fpr repin" o1) o1;
  # so is anything else after # that is not b3: and 32 hex digits
  _ = H.writeFile "{work}/bad.fpr" (text "A = use \"gone/a#b3:abc\".\nmain = print (A.f 1).\n");
  (c2, o2) = fpr root work env ["run","bad.fpr"];
  _ = expect "a malformed pin is refused" (c2 != 0 and Str.contains "is not a module hash" o2) o2;
  _ = inDir work ["rm","bad.fpr"];
  # 2. fpr repin: the pin, the blob and the db move to b3; the blob-less
  #    version is retired, not dropped
  (c3, o3) = fpr root work env ["repin"];
  _ = expect "repin" (c3 == 0 and Str.contains "1 module hash(es) re-pinned as #b3:" o3) o3;
  _ = expect "the pin is #b3:, the comment kept" (has "A = use \"gone/a#b3:" "main.fpr" work and has "# main" "main.fpr" work) o3;
  _ = expect "the 16-hex blob is gone" (not (present ".fpr/store/00000000000000aa.fpr" work)) o3;
  _ = expect "versions.db is b3" (has "a v1.0 b3:" ".fpr/versions.db" work and not (has "00000000000000" ".fpr/versions.db" work)) o3;
  _ = expect "the blob-less version is retired" (has "z v1.0 00000000000000bb" ".fpr/versions.retired" work) o3;
  # 3. the re-pinned tree runs from the b3 blob, and its hash is the one
  #    fpr commit computes for the same code
  (c4, o4) = fpr root work env ["run","main.fpr"];
  _ = expect "the re-pinned tree runs" (c4 == 0 and Str.contains "42" o4) o4;
  (c5, o5) = fpr root work env ["commit","a.fpr"];
  _ = expect "commit agrees with the re-pinned hash" (c5 == 0 and Str.contains "already this exact content" o5) o5;
  # 4. a version repin retired keeps its number: z's next commit is past v1.0
  _ = H.writeFile "{work}/z.fpr" (text "z : Int -> Int .\nz x = x.\n");
  (c6, o6) = fpr root work env ["commit","z.fpr"];
  _ = expect "a retired version keeps its number" (c6 == 0 and Str.contains "committed z.v2.0" o6) o6;
  # 5. repin on a tree with nothing old is a no-op
  (c7, o7) = fpr root work env ["repin"];
  _ = expect "a second repin changes nothing" (c7 == 0 and Str.contains "0 module hash(es)" o7 and Str.contains "0 file(s) rewritten" o7) o7;
  print "repin: 16-hex and malformed pins refused, repin of pins/store/versions.db, retired versions, commit agreement: PASS".
