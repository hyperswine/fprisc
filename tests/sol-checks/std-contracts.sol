# std work/alloc contracts stay in sync with the costs the compiler derives
# (port of the retired tests/reliability/std_contracts.py). Every std module that
# declares `| work f <= ...` or `| alloc f <= ...` is imported into one generated
# program built with `fpr build --cost` (compiler/Cost.hs). A declared bound that
# is not PROVEN fails, naming the function, declared and derived values. The
# functions below compute on Ints of any size, so theirs hold only while those
# stay small (CONDITIONAL); any other bound that comes to need that fails too.
# Declarations looser than a constant derived bound are counted as slack.
# (The Python --fix rewrite mode is not ported.)
H = use "helpers".
upperWord w = w != "" and List.all (fn c -> c >= 65 and c <= 90) (String.codes w).
firstUpper : (ws : List String | measure ws) -> String.
firstUpper ws = case ws of [] -> "" | w :: rest -> if upperWord w then w else firstUpper rest.
digits s = s != "" and List.all (fn c -> c >= 48 and c <= 57) (String.codes s).
# "  name@hash: declared work <= D   derived E   STATUS ..." -> [(name, kind, D, E, STATUS)]
bound line = t = String.trim line; at = String.find 64 t;
  kinds = List.filter (fn k -> String.contains ": declared {k} <= " t) ["work","alloc"];
  case kinds of
    [kind] -> lead = ": declared {kind} <= "; i = String.indexOf lead t; rest = String.slice t (i + String.len lead) (String.len t);
      j = String.indexOf " derived " rest;
      if at < 0 or j < 0 or String.contains " " (String.slice t 0 at) then [] else
        declared = String.trim (String.slice rest 0 j); tail = String.slice rest (j + 9) (String.len rest);
        status = firstUpper (String.words tail);
        k = String.indexOf " {status}" tail;
        derived = if status == "" or k < 0 then String.trim tail else String.trim (String.slice tail 0 k);
        [(String.slice t 0 at, kind, declared, derived, status)]
  | _ -> [].
dedup : (rows : List (String, String, String, String, String) | measure rows) -> List (String, String) -> List (String, String, String, String, String).
dedup rows seen = case rows of
  [] -> []
| (name, kind, d, e, s) :: rest -> if List.has (name, kind) seen then dedup rest seen else (name, kind, d, e, s) :: dedup rest ((name, kind) :: seen).
stem p = String.slice p 4 (String.len p - 4).
importLine (i, p) = "M{i} = use \"std/{stem p}\".\n".
topLevel p = p != "" and not (String.contains "/" (String.slice p 4 (String.len p))).
onInts = ["abs","clamp","clampInt","int","isEven","max","min","mod","quot","rem","_remNeg"].
conditional (n, k, d, e, s) = s == "CONDITIONAL" and List.has n onInts.
drifted row = (n, k, d, e, s) = row; s != "PROVEN" and not (conditional row).
loose row = (n, k, d, e, s) = row; not (drifted row) and digits d and digits e and parseInt d > parseInt e.
describe (n, k, d, e, s) = print "DRIFT {k} {n}: declared <= {d}, derived {e} ({s})".
>! work = tempDir "fpr-contracts"; root = H.root Unit;
  ProcessResult gcode listing gerr = H.call ["grep","-l","-E","\\|[[:space:]]*(work|alloc) ","-r","--include=*.fpr","std"] [] 30000;
  mods = List.filter topLevel (String.lines listing);
  _ = (if mods == [] then error "std contracts: no std module declares a bound ({gerr})" else Unit);
  imports = List.map importLine (List.zip (List.range 0 (List.len mods)) mods);
  src = "{work}/contracts.fpr";
  _ = H.writeFile src (unwrap (Utf8.encode (String.join "" imports + "main = print 0.\n")));
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  ProcessResult code out err = H.call ["{root}/fpr","build","--cost",src,"-o","{work}/contracts"] env 900000;
  report = out + err;
  seen = dedup (List.concat (List.map bound (String.lines report))) [];
  _ = (if seen == [] then _ = print report; error "std contracts: no declared bounds found in the --cost report" else Unit);
  bad = List.filter drifted seen;
  slack = List.len (List.filter loose seen);
  _ = List.map describe bad;
  nb = List.len seen; nm = List.len mods; nd = List.len bad; ni = List.len (List.filter conditional seen);
  _ = print "std contracts: {nb} declared bounds in {nm} modules, {nd} drifted, {ni} while Ints stay small, {slack} with slack";
  if bad != [] then error "std contracts drifted"
  else if code != 0 then _ = print report; error "std contracts: build failed (exit {code}) without a contract drift"
  else Unit.
