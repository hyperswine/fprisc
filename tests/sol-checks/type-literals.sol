# Intent: the literals that stand for something the compiler knows, `@T.codec` (a
# type described as data) and `@f.cost` (what a function costs), say what it knows
# and are refused where it knows nothing. Fails when
# - `@f.cost` is not the bound `fpr compile --cost` reports, for any of the kinds
#   in tests/cases/published_costs.fpr, or a literal inside a module names another
#   function than its own
# - a function whose cost is part of its own text gets one, or one that does not
#   exist does
# - Sol or `fpr check`, which derive no costs, claim a bound or refuse the program
# - a type nothing can describe or read back gets a codec, or the refusal does not
#   say which part of it is at fault
# What a described type holds is in tests/shared/describe.fpr. docs/2026-12-24-TYPED-WRITE-APIS.md
H = use "helpers".
squash l = String.join " " (String.words l).
# (label, source, the refusal's title, what it says)
refusals = [
  ("cost-of-itself", "f : String -> String .\nf s = s + @f.cost.work.\nmain = print (f \"a\").\n", "COST: ERRORS", "f: its cost depends on the text of a cost it reads"),
  ("cost-of-nothing", "main = print @absent.cost.work.\n", "PATH LITERALS: ERRORS", "cost literal @absent.cost.work: this program has no top-level function absent"),
  ("cost-field", "f x = x.\nmain = print @f.cost.time.\n", "PATH LITERALS: ERRORS", "cost literal @f.cost.time: the fields of a cost are function, work, alloc, status, assumes"),
  ("codec-field", "P = Record \{ name : String \}.\nmain = print (@P.nam.codec).tag.\n", "PATH LITERALS: ERRORS", "nam"),
  ("codec-recursive", "Tree = Type (Leaf | Node Tree Tree).\nmain = c = @Tree.codec; print 1.\n", "PATH LITERALS: ERRORS", "recursive"),
  ("codec-function", "Act = Type (Go (Int -> Int)).\nmain = c = @Act.codec; print 1.\n", "PATH LITERALS: ERRORS", "Act"),
  ("codec-rule", "Even = Refine (n : Int | n % 2 == 0).\nmain = c = @Even.codec; print 1.\n", "PATH LITERALS: ERRORS", "Even")].
refused ((label, _, title, why), (_, code, out, err)) =
  if code == 1 and out == "" and String.contains title err and String.contains why err then []
  else _ = print "FAIL {label}: exit {code}, want a refusal by {title} that says \"{why}\"\n{out}{err}"; [label].

# what the report says of a function: its lines, the first with its name
from : String -> (ls : List String | measure ls) -> List String.
from start ls = case ls of [] -> [] | l :: rest -> if String.startsWith start l then ls else from start rest.
upTo : (String -> Bool) -> (ls : List String | measure ls) -> List String.
upTo stop ls = case ls of [] -> [] | l :: rest -> if stop l then [] else l :: upTo stop rest.
entry report name = case from "{name} work <= " report of
    first :: rest -> first :: upTo (String.contains " work <= ") rest
  | [] -> error "type-literals: the report has no {name}".
# one row the program printed, function|work|alloc|status|assumes|end, as the report has it
agrees report row = case String.split 124 row of
    [name, work, alloc, status, assumes, "end"] ->
      said = entry report name;
      notes = String.join "; " (List.filter (fn l -> String.startsWith "while " l or String.startsWith "not for " l) said);
      same = if List.any (String.startsWith "opaque: ") said then work == "" and alloc == "" and status == "unknown" and String.startsWith "nothing bounds " assumes
        else List.take 2 said == ["{name} work <= {work}", "alloc <= {alloc} bytes"] and assumes == notes
          and status == (if String.contains "while " notes then "conditional" else "proved");
      if same then [] else _ = print "FAIL {name}: the program says {row}\nand the report {said}"; [name]
  | _ -> _ = print "FAIL a row of the program: {row}"; ["row"].

main : unsafe Unit -> Unit.
main u = root = H.root Unit; work = tempDir "fpr-type-literals"; fpr = "{root}/fpr";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  run = fn label argv -> (label, argv, work, env, 240000);
  write = fn name text -> (path = "{work}/{name}"; _ = H.writeFile path (unwrap (Utf8.encode text)); path);
  published = "{root}/tests/cases/published_costs.fpr"; lib = "{root}/tests/cases/published_costs_lib.fpr";
  reportOf = fn file -> run file [fpr,"compile","--check-only","--system=posix","--cost",file,"/dev/null"];
  ran = H.parallel (H.cpus Unit) (List.append
    [run "build" [fpr,"build",published,"-o","{work}/published"], reportOf published, reportOf lib, run "sol" [fpr,"sol",published], run "check" [fpr,"check",published,lib]]
    (List.map (fn r -> (label, source, _, _) = r; run label [fpr,"compile","--system=posix",write "{label}.fpr" source,"{work}/{label}.s"]) refusals));
  _ = List.map (fn r -> (label, code, out, err) = r; if code == 0 then Unit else error "type-literals: {label}: exit {code}\n{out}{err}") (List.take 5 ran);
  report = List.map squash (List.concat (List.map (fn r -> (_, _, out, _) = r; String.lines out) (List.take 2 (List.drop 1 ran))));
  ProcessResult code out err = H.call ["{work}/published"] [] 60000;
  _ = (if code == 0 then Unit else error "type-literals: the program ends with {code}: {err}");
  rows = List.filter (String.contains "|") (String.lines out);
  solSaid = List.concat (List.map (fn r -> (_, _, text, _) = r; List.filter (String.contains "|") (String.lines text)) (List.take 1 (List.drop 3 ran)));
  _ = (if List.len rows == 8 and List.len solSaid == 8 then Unit else error "type-literals: 8 rows, not {out}");
  failed = List.concat [
    List.concat (List.map (agrees report) rows),
    List.concat (List.map (fn row -> case String.split 124 row of
        [_, "", "", "not analysed", "", "end"] -> []
      | _ -> _ = print "FAIL Sol derives no cost, and says {row}"; ["sol"]) solSaid),
    List.concat (List.map refused (List.zip refusals (List.drop 5 ran)))];
  _ = print "type-literals: {List.len rows} costs as reported, {List.len refusals} refusals, {List.len failed} failed";
  H.settle "type-literals" root failed.
>! main Unit.
