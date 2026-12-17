# A module hash does not depend on where the code sits: comment and blank lines
# added to a file keep it, for the compiler's hash (Modules.hashAST) and for
# Sol's (Sol.Mod.hashAST). Up to 0.23 the parser's offset names (`fn _`, pattern
# parameters, `case` with guards or `as`) and the marks inside contracts leaked
# into both (docs/2026-12-12-POSITION-FREE-MODULE-HASH.md).
H = use "helpers".
text s = unwrap (Utf8.encode s).
replace path s = ProcessResult c _ e = unwrap (Proc.runNow (ProcessSpec ["rm","-f",path] "" [] "" 5000));
  if c == 0 then H.writeFile path (text s) else error "rm {path}: {e}".
# the hash after the first `marker` in an output: b3: and 32 hex digits
after marker out = case List.filter (fn l -> String.contains marker l) (String.lines out) of
    l :: _ -> (case List.rev (String.split 35 l) of h :: _ -> String.slice h 0 35 | [] -> error "no hash in {l}")
  | [] -> error "module-hash-positions: no `{marker}` in:\n{out}".
fpr root work argv =
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult _ o e = unwrap (Proc.runNow (ProcessSpec (List.append ["{root}/fpr"] argv) work env "" 300000)); o + e.
# a file as it is now: readPath would give the transaction's first reading
cat path = ProcessResult _ o _ = unwrap (Proc.runNow (ProcessSpec ["cat",path] "" [] "" 5000)); o.
# the compiler's hash of a module source: what `fpr pin` writes for a use of it
compilerHash root work src =
  _ = replace "{work}/m.fpr" src;
  _ = replace "{work}/user.fpr" "M = use \"m\".\nmain = 0.\n";
  out = fpr root work ["pin","user.fpr"];
  case String.split 35 (cat "{work}/user.fpr") of _ :: h :: _ -> String.slice h 0 35 | _ -> error "module-hash-positions: not pinned:\n{out}".
# Sol's: what a mismatched pin reports
solHash root work src =
  _ = replace "{work}/s.sol" src;
  _ = replace "{work}/user.sol" "S = use \"s.sol#b3:00000000000000000000000000000000\".\n> print 1.\n";
  after "on disk #" (fpr root work ["sol","user.sol"]).
# (name, the source in pieces that a comment line may go between)
cases = [
  ("wildcard parameter", ["f x = Sys.loop 0 (fn _ -> (False, x)).\n"]),
  ("two wildcards, and one inside", ["f x = (fn _ _ ->\n", "  (fn _ -> x) 1) 2 3.\n"]),
  ("tuple parameter", ["f ps = List.map (fn (a, b) -> a + b) ps.\n"]),
  ("record parameter", ["f ps = List.map (fn \{x, y} -> x + y) ps.\n"]),
  ("case guard", ["f n = case n of x when x > 3 -> 1\n", "  | _ -> 0.\n"]),
  ("as-pattern", ["f xs = case xs of (h :: _) as all -> (h, all)\n", "  | [] -> (0, []).\n"]),
  ("interpolation", ["f x = \"\{(fn _ -> x) 1} \{(fn _ -> x) 2}\".\n"]),
  ("if in a contract", ["f : (n : Int | if n > 0 then True else False) -> Int .\n", "f n = n.\n"]),
  ("lambda in a contract", ["f : (n : Int | (fn _ -> n > 0) 1) -> Int .\n", "f n = n.\n"]),
  ("if in a Refine", ["P = Refine (n : Int | if n > 0 then True else False).\n", "f : P -> Int .\n", "f n = n.\n"]),
  ("several definitions", ["f xs = List.map (fn _ -> 1) xs.\n", "g xs = List.map (fn (a, _) -> a) xs.\n"])].
plain pieces = String.join "" pieces.
commented pieces = "# a comment\n\n" + String.join "  # another, of some length\n" pieces + "# the end\n".
problems hash kind (name, pieces) = a = hash (plain pieces); b = hash (commented pieces);
  if a == b then [] else ["{kind}, {name}: {a} became {b}"].
>! root = H.root Unit; work = tempDir "fpr-hash-positions";
  bad = List.concat (List.map (fn c -> List.append (problems (compilerHash root work) "fpr" c) (problems (solHash root work) "sol" c)) cases);
  # a change of code is still a change of hash, and so is which parameter is unused
  differ = List.map (compilerHash root work) ["f = fn _ y -> y.\n", "f = fn y _ -> y.\n", "f = fn _ _ -> 1.\n", "f = fn _ _ -> 2.\n", "f = fn (a, b) (c, d) -> a.\n", "f = fn (c, d) (a, b) -> a.\n"];
  distinct = List.fold (fn acc h -> if List.has h acc then acc else h :: acc) [] differ;
  _ = List.map print bad;
  if bad == [] and List.len distinct == List.len differ then print "module-hash-positions: {List.len cases} forms keep their hash under comments, for fpr and Sol: PASS"
  else error "module-hash-positions: {List.len bad} hashes moved with a comment; {List.len distinct} of {List.len differ} different modules told apart".
