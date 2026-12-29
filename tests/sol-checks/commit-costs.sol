# Intent: a bound `fpr commit` admits holds for every Int, and says which cost
# model proved it. A pin may not carry an older proof past a new model: the
# version is checked again, and refused if its bounds no longer hold
# (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G1 and D7).
H = use "helpers".
text s = unwrap (Utf8.encode s).
expect what ok out = if ok then Unit else error "commit-costs: {what}:\n{out}".
count needle s = List.len (List.filter (fn l -> String.contains needle l) (String.lines s)).

# the bounds 0.24 proved for any Int; each product may be as long as it likes
fact = "fact : (n : Int | measure n) -> Int\n  | work fact <= 6 * max n 0 + 6 | alloc fact <= 0 .\nfact n = if n <= 0 then 1 else n * fact (n - 1).\n".
# a length is always small, so these hold under any model
cells = "cells : (xs : List a | measure xs) -> I32\n  | work cells <= 8 * len xs + 8 | alloc cells <= 0 .\ncells xs = case xs of Nil -> I32.truncN 0 | _ :: r -> cells r.\n".

>! root = H.root Unit; work = tempDir "fpr-commit-costs";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  run dir argv = (ProcessResult c o e = unwrap (Proc.runNow (ProcessSpec argv dir env "" 300000)); (c, o + e));
  commit dir file = run dir ["{root}/fpr","commit",file];
  put path s = (_ = run "" ["rm","-f",path]; H.writeFile path (text s));
  # through a process: a block reads a file once, and these change under it
  read path = ((_, o) = run "" ["cat",path]; o);
  # 1. a bound that holds only for small Ints is refused, with ways out
  _ = put "{work}/f.fpr" fact;
  (c1, o1) = commit work "f.fpr";
  _ = expect "a conditional bound is refused" (c1 != 0 and String.contains "CONDITIONAL" o1 and String.contains "a committed bound must hold for every Int" o1) o1 >>
      expect "nothing was written" (not (H.isFile "{work}/.fpr/versions.db")) o1;
  # 2. one that holds is recorded with this compiler's cost model
  _ = put "{work}/a.fpr" cells;
  (c2, o2) = commit work "a.fpr";
  _ = expect "a bound that always holds" (c2 == 0 and String.contains "first version" o2) o2;
  record = read "{work}/.fpr/attested.db";
  _ = expect "its cost model is recorded" (count " cost-model " record == 1 and String.startsWith "b3:" record) record;
  model = (case List.rev (String.split 32 (String.trim record)) of n :: _ -> parseInt n | _ -> 0);
  hash = String.slice record 0 35;
  # 3. committing the same content under a newer model proves it again
  _ = put "{work}/.fpr/attested.db" "{hash} cost-model {model - 1}\n";
  (c3, o3) = commit work "a.fpr";
  _ = expect "the same content is proved again" (c3 == 0 and String.contains "committed under cost model {model - 1}, and its bounds hold under cost model {model} too" o3) o3 >>
      expect "and recorded once more" (count "cost-model {model}" (read "{work}/.fpr/attested.db") == 1) o3;
  (c4, o4) = commit work "a.fpr";
  _ = expect "a current record is left alone" (c4 == 0 and not (String.contains "cost model" o4)) o4;
  # 4. a new version composes on an older proof only after it holds again
  _ = put "{work}/.fpr/attested.db" "# as a tree from before the record\n";
  _ = put "{work}/b.fpr" "A = use \"a\".\ntwice : (xs : List a) -> I32\n  | work twice <= 16 * len xs + 20 .\ntwice xs = A.cells xs + A.cells xs.\n" >>
      run work ["{root}/fpr","pin","b.fpr"];
  (c5, o5) = commit work "b.fpr";
  _ = expect "the pinned version is proved again" (c5 == 0 and String.contains "a.v1.0 was committed before cost models were recorded; its bounds hold under cost model {model} too" o5) o5;
  _ = expect "both are on record" (count "cost-model {model}" (read "{work}/.fpr/attested.db") == 2) o5;
  # 5. a version 0.24 committed whose proof was wrong stops here, by name
  old = tempDir "fpr-commit-old";
  _ = put "{old}/f.fpr" fact;
  (_, resolved) = run old ["{root}/fpr","compile","--check-only","--lib","f.fpr","/dev/null"];
  pin = (case List.filter (fn l -> String.contains "use: Lib resolves to" l) (String.lines resolved) of
      l :: _ -> (case String.split 35 l of _ :: rest :: _ -> String.slice rest 0 35 | _ -> error "commit-costs: no pin in {l}")
    | [] -> error "commit-costs: no pin line in:\n{resolved}");
  _ = put "{old}/g.fpr" "F = use \"f\".\ng : (n : Int) -> Int\n  | work g <= 3 .\ng n = n.\nh n = F.fact n.\n" >>
      run old ["mkdir","-p",".fpr/store"] >>
      run old ["cp","f.fpr",".fpr/store/b3-{String.slice pin 3 35}.fpr"] >>
      put "{old}/.fpr/versions.db" "f v1.0 {pin}\n" >>
      run old ["{root}/fpr","pin","g.fpr"];
  (c6, o6) = commit old "g.fpr";
  expect "an older proof does not survive a pin" (c6 != 0 and String.contains "commit refused: f.v1.0 was committed before cost models were recorded, and its bounds do not hold under cost model {model}" o6 and String.contains "fpr pin g.fpr --update=f" o6) o6 >>
  expect "g was not written" (count "g v1.0" (read "{old}/.fpr/versions.db") == 0) o6 >>
  print "commit-costs: conditional bounds refused, cost model recorded, older proofs checked again or refused: PASS".
