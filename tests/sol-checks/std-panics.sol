# Intent: the std error policy (docs/2026-12-25-STD-ERROR-POLICY.md, 25 Dec 2026).
# A std function that can fail for a reason outside the program answers a
# Result, and has no twin that stops instead; what still stops the caller is
# listed, one row a definition, in std/panics.tsv. This check holds that file to
# std: every call of the prelude's `error` and of std/result's `unwrap` in
# std/**/*.fpr must be counted by a row, and every row must have its calls.
# It catches a new stop that nobody wrote down, a twin that comes back under
# another name, and a row left behind when its stop was removed. The `world`
# rows are owed (no Result form yet): their number may only go down.
#
# The scan reads source text. A line starts in code (no string of std's spans
# lines), `#` starts a comment, and a string's {braces} hold code. A name at
# the start of a line is a definition; `error :` and `error =` are a record's
# field, not a call. A module that defines its own `error` (std/log) calls that
# one, so it is not scanned and is named in `ownError` below.
H = use "helpers".
kinds = ["argument", "invariant", "insist", "runner", "escalation", "world"].
# the only definition that may insist, and the modules whose `error` is their own
insists = ["result.unwrap"].
ownError = ["log"].
# OWED rows: lower this when one goes. Raising it is a decision for the owner
# of the policy, not for a change that happens to need a new stop.
worldCeiling = 8.

isName c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c == 39.
byteAt line n i = if i >= 0 and i < n then String.at line i else 32.
# the first byte at or after i that is not a space, and the one after it
afterSpaces line n i = rest = String.trim (String.slice line i n); m = String.len rest; (byteAt rest m 0, byteAt rest m 1).
# 1 when a call of `error`, or of some module's `unwrap`, starts at byte i
callAt line n i =
  if i > 0 and i + 5 <= n and String.slice line i (i + 5) == "error"
      and not (isName (byteAt line n (i - 1))) and byteAt line n (i - 1) != 46 and not (isName (byteAt line n (i + 5)))
    then ((c, d) = afterSpaces line n (i + 5);
          if c == 58 or (c == 61 and d != 61) then 0 else 1)
  else if i > 0 and i + 7 <= n and String.slice line i (i + 7) == ".unwrap"
      and isName (byteAt line n (i - 1)) and not (isName (byteAt line n (i + 7)))
    then 1
  else 0.
# One byte of a line. `at` is 0 in code, 1 in string text, 2 after a backslash
# in string text, 3 in a comment; `depths` holds, for each string whose braces
# we are inside, how many braces of code are open.
step line n state i =
  (at, depths, calls) = state;
  c = String.at line i;
  if at == 3 then state
  else if at == 2 then (1, depths, calls)
  else if at == 1 then
    (if c == 92 then (2, depths, calls)
     else if c == 34 then (0, depths, calls)
     else if c == 123 then (0, 0 :: depths, calls)
     else state)
  else if c == 35 then (3, depths, calls)
  else if c == 34 then (1, depths, calls)
  else if c == 123 then (case depths of d :: rest -> (0, (d + 1) :: rest, calls) | [] -> state)
  else if c == 125 then (case depths of
      d :: rest -> if d == 0 then (1, rest, calls) else (0, (d - 1) :: rest, calls)
    | [] -> state)
  else (0, depths, calls + callAt line n i).
callsIn line =
  n = String.len line;
  if n == 0 or not (String.contains "error" line or String.contains ".unwrap" line) then 0
  else ((_, _, calls) = List.fold (step line n) (0, [], 0) (List.range 0 (n - 1)); calls).

# A line that starts a definition: a name at its very start, and not one of the
# words that open a file. The name itself is read only where a stop is found.
notAName = ["profile ", "unsafe ", "deprecated ", "program ", "module "].
isHead line = String.len line > 0 and (c = String.at line 0; (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95)
  and not (List.any (fn w -> String.startsWith w line) notAName).
nameOf line =
  (end, _) = List.fold (fn st i -> (e, going) = st; if going and isName (String.at line i) then (i + 1, True) else (e, False))
    (0, True) (List.range 0 (String.len line - 1));
  String.slice line 0 end.
definesOwnError line = String.startsWith "error " line or String.startsWith "error:" line.
# (the line that started the definition we are in, [(definition, calls)] newest first)
scanLine state line =
  (owner, found) = state;
  here = if isHead line then line else owner;
  k = callsIn line;
  if k == 0 then (here, found) else (here, (nameOf here, k) :: found).
total name found = List.sum (List.map (fn p -> (f, k) = p; if f == name then k else 0) found).
unique xs = List.rev (List.fold (fn acc x -> if List.has x acc then acc else x :: acc) [] xs).
# [(module.definition, calls)] of one module, in source order
stopsOf root m =
  ls = String.lines (readPath "{root}/std/{m}.fpr");
  if List.any definesOwnError ls then [] else
    ((_, found) = List.fold scanLine ("?", []) ls;
     names = unique (List.rev (List.map (fn p -> (f, _) = p; f) found));
     List.map (fn f -> ("{m}.{f}", total f found)) names).
definesError root m = List.any definesOwnError (String.lines (readPath "{root}/std/{m}.fpr")).

fprStem n = if String.endsWith ".fpr" n then [String.slice n 0 (String.len n - 4)] else [].
# a row of the ledger: (module.definition, calls, kind, reason)
rowOf line = case String.split 9 line of
    m :: f :: n :: kind :: reason :: _ -> [("{m}.{f}", parseInt n, kind, reason)]
  | _ -> [("?.{line}", 0, "", "")].
callsOf key pairs = case List.filter (fn p -> (k, _) = p; k == key) pairs of (_, n) :: _ -> n | [] -> 0.
>! root = H.root Unit;
  entries = ls "{root}/std";
  dirs = List.filter (fn d -> isDir "{root}/std/{d}") entries;
  nested = List.concat (List.map (fn d -> List.map (fn n -> "{d}/{n}") (List.concat (List.map fprStem (ls "{root}/std/{d}")))) dirs);
  modules = List.append (List.concat (List.map fprStem entries)) nested;
  stops = List.concat (List.map (stopsOf root) modules);
  rows = List.concat (List.map rowOf (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath "{root}/std/panics.tsv"))));
  listed = List.map (fn r -> (k, n, _, _) = r; (k, n)) rows;
  # a stop in std that the ledger does not count, or counts differently
  unlisted = List.filter (fn p -> (k, n) = p; callsOf k listed != n) stops;
  _ = List.map (fn p -> (k, n) = p; print (if callsOf k listed == 0
      then "{k}: stops the caller {n} time(s) and has no row in std/panics.tsv. Answer a Result instead, or add the row with its kind and reason"
      else "{k}: std/panics.tsv says {callsOf k listed} call(s), std has {n}")) unlisted;
  # a row with no stop behind it
  stale = List.filter (fn p -> (k, _) = p; callsOf k stops == 0) listed;
  _ = List.map (fn p -> (k, _) = p; print "{k}: a row in std/panics.tsv, but std no longer stops there: remove the row") stale;
  twice = List.filter (fn p -> (k, _) = p; List.len (List.filter (fn q -> (j, _) = q; j == k) listed) != 1) listed;
  _ = List.map (fn p -> (k, _) = p; print "{k}: more than one row in std/panics.tsv") twice;
  badRows = List.filter (fn r -> (_, n, kind, reason) = r; n < 1 or not (List.has kind kinds) or String.trim reason == "") rows;
  _ = List.map (fn r -> (k, _, kind, _) = r; print "{k}: a row needs a count, a kind of {kinds} and a reason (kind: \"{kind}\")") badRows;
  # only Result.unwrap insists; every other stop has a kind that says why
  insisting = List.filter (fn r -> (k, _, kind, _) = r; (kind == "insist") != List.has k insists) rows;
  _ = List.map (fn r -> (k, _, kind, _) = r; print "{k}: kind {kind}; `insist` is for {insists} alone") insisting;
  own = List.filter (definesError root) modules;
  ownFindings = if own == ownError then [] else (_ = print "modules that define their own `error`: {own}, expected {ownError}"; ["own-error"]);
  count kind = List.sum (List.map (fn r -> (_, n, k, _) = r; if k == kind then n else 0) rows);
  world = count "world";
  worldFindings = if world <= worldCeiling then [] else (_ = print "world stops: {world}, over the ceiling of {worldCeiling}. They are owed a Result form; their number may only go down"; ["world-ceiling"]);
  lowered = if world < worldCeiling then (_ = print "world stops: {world}, under the ceiling of {worldCeiling}: lower worldCeiling in this check"; ["world-ceiling-stale"]) else [];
  named = List.map (fn p -> (k, _) = p; k);
  findings = unique (List.concat [named unlisted, named stale, named twice, List.map (fn r -> (k, _, _, _) = r; k) badRows,
    List.map (fn r -> (k, _, _, _) = r; k) insisting, ownFindings, worldFindings, lowered]);
  _ = print "std panics: {List.sum (List.map (fn p -> (_, n) = p; n) stops)} stops in {List.len stops} definitions of {List.len (unique (List.map (fn p -> (k, _) = p; case String.split 46 k of m :: _ -> m | [] -> k) stops))} modules ({String.join ", " (List.map (fn kind -> "{kind} {count kind}") kinds)}); {List.len findings} findings";
  H.settle "std-panics" root findings.
