# `fpr pin` writes the pins `fpr commit` asks for, and `fpr commit` compares a
# new version with the prior one without re-running today's safe/unsafe lint on
# the immutable prior blob (compiler/Commit.hs; docs/2026-11-25-FPR-COMMIT-REPIN.md).
H = use "helpers".
text s = unwrap (Utf8.encode s).
# H.writeFile creates; replacing a file removes it first
replace path s = ProcessResult c _ e = unwrap (Proc.runNow (ProcessSpec ["rm","-f",path] "" [] "" 5000));
  if c == 0 then H.writeFile path (text s) else error "rm {path}: {e}".
# fpr in the work directory: (exit, stdout + stderr)
fpr root work env argv = ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr"] argv) work env "" 300000)); (c, o + e).
expect what ok out = if ok then Unit else error "commit-pin: {what}:\n{out}".
inDir work argv = ProcessResult c _ e = unwrap (Proc.runNow (ProcessSpec argv work [] "" 5000));
  if c == 0 then Unit else error "commit-pin: {argv}: {e}".
has needle file work = ProcessResult c _ _ = unwrap (Proc.runNow (ProcessSpec ["grep","-qF",needle,file] work [] "" 5000)); c == 0.
# the pin hash the compiler prints for an unpinned module: b3: and 32 hex
pinOf out = case List.filter (fn l -> String.contains "use: Lib resolves to" l) (String.lines out) of
    l :: _ -> (case String.split 35 l of _ :: rest :: _ -> String.slice rest 0 35 | _ -> error "commit-pin: no pin in {l}")
  | [] -> error "commit-pin: no pin line in:\n{out}".
>! root = H.root Unit; work = tempDir "fpr-commit-pin";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  _ = H.writeFile "{work}/a.fpr" (text "f : Int -> Int .\nf x = x + 1.\n");
  _ = H.writeFile "{work}/b.fpr" (text "# b uses a\nA = use \"a\".\ng : Int -> Int .\ng x = A.f x.\n");
  # 1. an unpinned use is refused, and the refusal names the fix
  (c1, o1) = fpr root work env ["commit","b.fpr"];
  _ = expect "unpinned use refused with a fix" (c1 != 0 and String.contains "fix: fpr pin b.fpr --deps" o1) o1;
  # 2. fpr pin writes the pin, keeps the comment, and commit then succeeds
  (c2, o2) = fpr root work env ["pin","b.fpr","--deps"];
  _ = expect "pin --deps" (c2 == 0 and has "A = use \"a#" "b.fpr" work and has "# b uses a" "b.fpr" work) o2;
  (c3, o3) = fpr root work env ["commit","a.fpr"];
  (c4, o4) = fpr root work env ["commit","b.fpr"];
  _ = expect "first versions" (c3 == 0 and c4 == 0 and String.contains "first version" o4) (o3 + o4);
  # 3. a moved dependency keeps resolving from the store until --update re-pins it
  _ = replace "{work}/a.fpr" ("f : Int -> Int .\nf x = x + 2.\nf2 : Int -> Int .\nf2 x = x.\n");
  (c5, o5) = fpr root work env ["pin","b.fpr"];
  _ = expect "plain pin leaves a pinned use alone" (c5 == 0 and String.contains "nothing to change" o5) o5;
  (c6, o6) = fpr root work env ["pin","b.fpr","--update=a"];
  (c7, o7) = fpr root work env ["commit","a.fpr"];
  (c8, o8) = fpr root work env ["commit","b.fpr"];
  _ = expect "update re-pins, then patch commits" (c6 == 0 and String.contains "rewrote 1 file" o6 and c7 == 0 and String.contains "patch" o7 and c8 == 0 and String.contains "patch" o8) (o6 + o7 + o8);
  # 4. a prior version that today's safe/unsafe lint flags (a recursion with no
  #    declared `unsafe` signature) still serves as the comparison baseline
  w4 = tempDir "fpr-commit-prior";
  _ = H.writeFile "{w4}/c.fpr" (text "h n = if n <= 0 then 0 else h (n - 1).\n");
  (c9, o9) = fpr root w4 env ["commit","c.fpr"];
  _ = expect "the lint refuses the current file, naming it" (c9 != 0 and String.contains "commit refused: c.fpr does not pass the checker" o9) o9;
  old = pinOf o9;
  _ = inDir w4 ["mkdir","-p",".fpr/store"] >>
      inDir w4 ["cp","c.fpr",".fpr/store/b3-{String.slice old 3 35}.fpr"] >>
      H.writeFile "{w4}/.fpr/versions.db" (text "c v1.0 {old}\n") >>
      replace "{w4}/c.fpr" ("h : unsafe Int -> Int .\nh n = if n <= 0 then 0 else h (n - 1).\nk : Int -> Int .\nk x = x.\n");
  (c10, o10) = fpr root w4 env ["commit","c.fpr"];
  _ = expect "patch over a lint-flagged prior" (c10 == 0 and String.contains "committed c.v1.1" o10) o10;
  # 5. a prior blob that cannot reload (an unpinned use from before the closure
  #    rule) is refused with the reason, and --major mints past it
  w5 = tempDir "fpr-commit-stale";
  _ = inDir w5 ["mkdir","-p",".fpr/store"] >>
      H.writeFile "{w5}/.fpr/store/b3-00000000000000000000000000000001.fpr" (text "Z = use \"zzz-missing\".\nz x = x.\n") >>
      H.writeFile "{w5}/.fpr/versions.db" (text "d v1.0 b3:00000000000000000000000000000001\n") >>
      H.writeFile "{w5}/d.fpr" (text "z : Int -> Int .\nz x = x.\n");
  (c11, o11) = fpr root w5 env ["commit","d.fpr"];
  _ = expect "unreproducible prior refused" (c11 != 0 and String.contains "cannot be re-checked" o11 and String.contains "--major" o11) o11;
  (c12, o12) = fpr root w5 env ["commit","d.fpr","--major"];
  _ = expect "--major past an unreproducible prior" (c12 == 0 and String.contains "committed d.v2.0" o12) o12;
  # 6. a renamed builtin's old alias (sendArc, now sendFrozen) is gone: the
  #    checker refuses it, so no version can commit it
  w6 = tempDir "fpr-commit-renamed";
  _ = H.writeFile "{w6}/e.fpr" (text "share : Int -> Int -> Result Unit String .\nshare a x = sendArc a x.\n");
  (c13, o13) = fpr root w6 env ["commit","e.fpr"];
  _ = expect "a removed builtin alias is refused, naming the new one" (c13 != 0 and String.contains "unbound name: sendArc" o13 and String.contains "write sendFrozen" o13) o13 >>
      replace "{w6}/e.fpr" "share : Actor Int -> Int -> Result Unit String .\nshare a x = sendFrozen a x.\n";
  (c14, o14) = fpr root w6 env ["commit","e.fpr"];
  _ = expect "the new name commits" (c14 == 0 and String.contains "first version" o14) o14;
  # 6b. a debug-only builtin (Debug.arcLive, ARC amendment A4) reports
  #     runtime internals: no committed module may use it
  w6b = tempDir "fpr-commit-debug";
  _ = H.writeFile "{w6b}/g.fpr" (text "live : Int -> Int .\nlive n = n + Debug.arcLive 0.\n");
  (c15, o15) = fpr root w6b env ["commit","g.fpr"];
  _ = expect "a debug-only builtin is refused" (c15 != 0 and String.contains "debug-only builtins Debug.arcLive" o15) o15;
  # wherever the module uses it, and a statement with no name is no obstacle
  _ = H.writeFile "{w6b}/h.fpr" (text "live : Int -> Int .\nlive n = -(Debug.arcLive n).\n");
  (c15h, o15h) = fpr root w6b env ["commit","h.fpr"];
  _ = expect "a debug-only builtin under a minus is refused" (c15h != 0 and String.contains "debug-only builtins Debug.arcLive" o15h) o15h;
  _ = H.writeFile "{w6b}/i.fpr" (text "loud : Int -> Int .\nloud n =\n  print \"loud\";\n  -n.\n");
  (c15i, o15i) = fpr root w6b env ["commit","i.fpr"];
  _ = expect "a module with a bare statement commits" (c15i == 0 and String.contains "first version" o15i) o15i;
  # 7. one committed content reached by two paths is one unit: main's pinned
  #    use resolves from the store (there is no ./a.fpr), lib/b's finds the
  #    same content in lib/a.fpr. Loaded twice, every definition of it had two
  #    clauses, and a specialised copy named a lambda no unit imported.
  w7 = tempDir "fpr-commit-twopaths";
  _ = inDir w7 ["mkdir","-p","lib"];
  _ = H.writeFile "{w7}/lib/a.fpr" (text "f : (Int -> Int) -> Int -> Int .\nf k n =\n  (_, r) = Sys.loop (n, 0) (fn st -> (a, acc) = st; if a <= 0 then (False, (a, acc)) else (True, (a - 1, k acc)));\n  r.\n");
  (c15, o15) = fpr root w7 env ["commit","lib/a.fpr"];
  _ = expect "the shared module commits" (c15 == 0 and String.contains "first version" o15) o15;
  pinA = case List.filter (fn l -> String.contains "committed a.v1.0#" l) (String.lines o15) of
      l :: _ -> (case String.split 35 l of _ :: rest :: _ -> String.slice rest 0 35 | _ -> error "commit-pin: no hash in {l}")
    | [] -> error "commit-pin: no commit line in:\n{o15}";
  _ = H.writeFile "{w7}/lib/b.fpr" (text "A = use \"a#{pinA}\".\ng : Int -> Int .\ng x = A.f (fn v -> v + 2) x.\n");
  _ = H.writeFile "{w7}/main.fpr" (text "B = use \"lib/b\".\nA = use \"a#{pinA}\".\nmain = print \"two paths: \{A.f (fn v -> v + 5) 3} \{B.g 4}\".\n");
  (c16, o16) = fpr root w7 env ["run","main.fpr"];
  _ = expect "store and working file of one content load once" (c16 == 0 and String.contains "two paths: 15 8" o16) o16;
  # 8. a toolchain std module with unpinned uses of its own (std/typedactor
  #    uses std/actor and std/list): nobody can pin the toolchain's file, so the
  #    stored copy is written with the pins, under the hash it already has
  w8 = tempDir "fpr-commit-std";
  _ = H.writeFile "{w8}/h.fpr" (text "T = use \"std/typedactor\".\nshow : Me -> Int .\nshow me = Handle.ofAny (T.anyMe me).\n");
  (c17, o17) = fpr root w8 env ["pin","h.fpr","--deps"];
  (c18, o18) = fpr root w8 env ["commit","h.fpr"];
  _ = expect "a module over std/typedactor commits" (c17 == 0 and c18 == 0 and String.contains "committed h.v1.0" o18) (o17 + o18);
  ProcessResult _ unpinned _ = unwrap (Proc.runNow (ProcessSpec ["grep","-rnE","^[A-Za-z]+ = use \"[^#]*\"",".fpr/store"] w8 [] "" 5000));
  _ = expect "no stored copy has an unpinned use" (unpinned == "") unpinned;
  # and each is stored under the hash it now has
  names = List.filter (fn n -> n != "") (String.lines (case unwrap (Proc.runNow (ProcessSpec ["ls",".fpr/store"] w8 [] "" 5000)) of ProcessResult _ listing _ -> listing));
  _ = List.map (fn n ->
        hash = String.slice n 3 35;
        _ = H.writeFile "{w8}/use-{hash}.fpr" (text "X = use \".fpr/store/b3-{hash}#b3:{hash}\".\nn : Int .\nn = 1.\n");
        (c, o) = fpr root w8 env ["pin","use-{hash}.fpr"];
        expect "the stored {n} has its own hash" (c == 0 and not (String.contains "mismatch" o)) o) names;
  print "commit-pin: pin/--deps/--update, lint-flagged and unreproducible priors, renamed builtins, one content by two paths, std modules over std modules: PASS".
