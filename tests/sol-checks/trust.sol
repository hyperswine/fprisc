# Intent: the trust list (compiler/Safety.hs approvedLibraries) and what it
# vouches for (v1.0 goal amendment §1.6; docs/2026-12-25-TRUST-LIST-TARGET.md).
#
# Trust has two effects. A safe program may call an `unsafe` function of a
# trusted file without being marked itself, and only a trusted file may declare
# `| trusted pure`. Three doors open it: an entry of approvedLibraries, the
# prelude (always), and a platform's core/trusted-modules.txt (not in this
# repository). std/trust.tsv says, a row a file, what comes through the first
# two; this check holds that file to the source. It fails on:
#   * a std module that is not on the list (port of the retired
#     tests/check_trust.py), or an entry with no file;
#   * a listed or prelude file whose marked functions or contracts no row
#     counts, or counts differently: the row says what is vouched for and why;
#   * a row with nothing behind it, so an entry leaves the ledger by itself;
#   * a blanket `unsafe module.` in a trusted file, which would mark everything;
#   * more behind the list than the ceilings below. They are today's state, not
#     a target: the target and the owner of entry and exit are the owner's to
#     publish, and until then the numbers may only go down.
# It catches the case the list alone cannot show: every std module is on the
# list, so a new `unsafe` function in any of them is vouched for the day it is
# written, with no change to the list.
#
# The scan reads source text, as the compiler's mark is text: a signature
# `name : unsafe ...` at the start of a line, and `| trusted pure` in code
# (not in a string or a comment). Known gaps of the old rule are
# rows "trust:std/<module>.fpr" in tests/sol-checks-known-failures.tsv.
H = use "helpers".
doors = ["list", "caller", "prelude"].
preludeFiles = ["core/prelude.fpr", "core/builtin.fpr", "sol-vm/Sol/Preamble.hs"].
# What the list vouches for today. Lower a number when it goes down; raising
# one is the list owner's decision.
vouchingCeiling = 5.
markedCeiling = 108.
contractsCeiling = 4.

moduleChar c = (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95.
quotedModule s = String.startsWith "std/" s and String.endsWith ".fpr" s and String.len s > 8
  and List.all moduleChar (String.codes (String.slice s 4 (String.len s - 4))).
quotedSolLib s = String.startsWith "sol/lib/" s and String.endsWith ".sol" s.
# The entries of the list: the quoted paths from the line `approvedLibraries =`
# to the bracket that closes it. `at` is 0 before the list, 1 in it, 2 after.
isPath s = String.contains "/" s and not (String.contains " " s).
entryLine state line =
  (at, acc) = state;
  if at == 0 then (if String.startsWith "approvedLibraries =" line then (1, acc) else state)
  else if at == 1 then (found = List.filter isPath (String.split 34 line);
                        (if String.contains "]" line then 2 else 1, List.append acc found))
  else state.
listEntries lines = (_, acc) = List.fold entryLine (0, []) lines; acc.
isName c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c == 39.
nameOf line =
  (end, _) = List.fold (fn st i -> (e, going) = st; if going and isName (String.at line i) then (i + 1, True) else (e, False))
    (0, True) (List.range 0 (String.len line - 1));
  String.slice line 0 end.
isHead line = String.len line > 0 and (c = String.at line 0; (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95).
# the name a line declares unsafe, or ""
markedIn line =
  name = if isHead line then nameOf line else "";
  rest = String.trim (String.slice line (String.len name) (String.len line));
  after = if String.startsWith ":" rest then String.trim (String.slice rest 1 (String.len rest)) else "";
  if name != "" and name != "unsafe" and (after == "unsafe" or String.startsWith "unsafe " after) then name else "".
isComment line = String.startsWith "#" (String.trim line).
isBlanket line = String.startsWith "unsafe module" line or String.startsWith "unsafe program" line.
# A line's code: what is outside its strings and before its comment. `at` is 0
# in code, 1 in a string, 2 after a backslash in one, 3 in a comment.
codeStep line state i =
  (at, kept) = state;
  c = String.at line i;
  if at == 3 then state
  else if at == 2 then (1, kept)
  else if at == 1 then (if c == 92 then (2, kept) else if c == 34 then (0, kept) else state)
  else if c == 35 then (3, kept)
  else if c == 34 then (1, kept)
  else (0, c :: kept).
codeOf line = (_, kept) = List.fold (codeStep line) (0, []) (List.range 0 (String.len line - 1)); String.join "" (List.map String.fromCode (List.rev kept)).
# a contract is code: the words in a string or a comment are not one
hasContract line = String.contains "trusted pure" line and (code = codeOf line; String.contains "| trusted pure" code or String.contains "|trusted pure" code).
# Sol's prelude is Haskell strings, a source line each: `      "name : unsafe T .",`
unquoted line = t = String.trim line; if String.startsWith "\"" t then String.slice t 1 (String.len t) else "".
sourceLines path text = if String.endsWith ".hs" path then List.map unquoted (String.lines text) else String.lines text.
# One line of a file. `cur` is the marked definition we are inside ("" for
# none), `body` its clauses so far, `done` the marked definitions that ended,
# each with whether its clauses reach an asserted inverse.
reaches inverses body = List.any (fn inv -> String.contains inv body) inverses.
scanLine inverses state line =
  (cur, body, done, contracts, blanket) = state;
  m = markedIn line;
  ends = cur != "" and (m != "" or (isHead line and nameOf line != cur));
  done2 = if ends then (cur, reaches inverses body) :: done else done;
  cur2 = if m != "" then m else if ends then "" else cur;
  body2 = if m != "" or ends then "" else if cur != "" and not (isComment line) then "{body}\n{line}" else body;
  (cur2, body2, done2, contracts + (if hasContract line then 1 else 0), blanket or isBlanket line).
# (marked functions, how many of them take the caller's word, contracts, blanket marker)
holds root inverses path =
  (cur, body, done, contracts, blanket) = List.fold (scanLine inverses) ("", "", [], 0, False) (sourceLines path (readPath "{root}/{path}"));
  all = if cur != "" then (cur, reaches inverses body) :: done else done;
  (List.len all, List.len (List.filter (fn p -> (_, r) = p; r) all), contracts, blanket).
# a row of the ledger: (door, path, marked, contracts, reason)
rowOf line = case String.split 9 line of
    door :: path :: m :: c :: reason :: _ -> [(door, path, parseInt m, parseInt c, reason)]
  | _ -> [("?", line, 0, 0, "")].
unique xs = List.rev (List.fold (fn acc x -> if List.has x acc then acc else x :: acc) [] xs).
>! root = H.root Unit;
  safety = readPath "{root}/compiler/Safety.hs";
  entries = listEntries (String.lines safety);
  listedStd = List.filter quotedModule entries;
  listedSol = List.filter quotedSolLib entries;
  modules = List.map (fn n -> "std/{n}") (List.filter (fn n -> String.endsWith ".fpr" n) (ls "{root}/std"));
  missing = List.filter (fn m -> not (List.has m listedStd)) modules;
  stale = List.filter (fn m -> not (H.isFile "{root}/{m}")) entries;
  _ = List.map (fn m -> print "{m}: not on the safety allow-list (compiler/Safety.hs approvedLibraries)") missing;
  _ = List.map (fn m -> print "{m}: on the allow-list but no such file") stale;
  _ = print "Safety allow-list: {List.len modules} std modules, {List.len missing} not listed, {List.len stale} stale";
  # the names whose callers must be marked whatever the list says
  inverseLine = List.filter (String.startsWith "assertedInverses = ") (String.lines safety);
  inverses = (case inverseLine of l :: _ -> List.filter (fn s -> String.contains "." s and not (String.contains " " s)) (String.split 34 l) | [] -> []);
  noInverses = if List.len inverses > 0 then [] else (_ = print "compiler/Safety.hs: no `assertedInverses = [...]` line found; this check reads the names from it"; ["inverses"]);
  present = List.filter (fn p -> H.isFile "{root}/{p}") (List.append entries preludeFiles);
  found = List.map (fn p -> (p, holds root inverses p)) present;
  rows = List.concat (List.map rowOf (List.filter (fn l -> l != "" and not (String.startsWith "#" l)) (String.lines (readPath "{root}/std/trust.tsv"))));
  rowFor path = List.filter (fn r -> (_, p, _, _, _) = r; p == path) rows;
  # a trusted file that holds something no row counts, or counts differently
  uncounted = List.filter (fn f -> (p, (m, _, c, _)) = f; (m > 0 or c > 0) and (case rowFor p of (_, _, rm, rc, _) :: _ -> rm != m or rc != c | [] -> True)) found;
  _ = List.map (fn f -> (p, (m, _, c, _)) = f; print (case rowFor p of
      (_, _, rm, rc, _) :: _ -> "{p}: std/trust.tsv says {rm} marked and {rc} contract(s), the file has {m} and {c}"
    | [] -> "{p}: {m} `unsafe` function(s) and {c} `| trusted pure` contract(s) that trust vouches for, and no row in std/trust.tsv. Give the functions a measure, or add the row with the reason")) uncounted;
  # a row with nothing behind it, or about a file that no door trusts
  heldBy path = case List.filter (fn f -> (p, _) = f; p == path) found of (_, h) :: _ -> h | [] -> (0, 0, 0, False);
  empty = List.filter (fn r -> (_, p, _, _, _) = r; (m, _, c, _) = heldBy p; m == 0 and c == 0) rows;
  _ = List.map (fn r -> (_, p, _, _, _) = r; print "{p}: a row in std/trust.tsv, but the file is not trusted or holds nothing that trust vouches for: remove the row") empty;
  twice = List.filter (fn r -> (_, p, _, _, _) = r; List.len (rowFor p) != 1) rows;
  _ = List.map (fn r -> (_, p, _, _, _) = r; print "{p}: more than one row in std/trust.tsv") twice;
  # the door a file's row must name
  doorOf path = ((m, own, c, _) = heldBy path;
    if List.has path preludeFiles then "prelude" else if m > 0 and own == m and c == 0 then "caller" else "list");
  wrongDoor = List.filter (fn r -> (door, p, _, _, reason) = r; not (List.has door doors) or door != doorOf p or String.trim reason == "") rows;
  _ = List.map (fn r -> (door, p, _, _, _) = r; print "{p}: door \"{door}\" in std/trust.tsv; it is \"{doorOf p}\" (one of {doors}), and a row needs a reason") wrongDoor;
  blanket = List.filter (fn f -> (_, (_, _, _, b)) = f; b) found;
  _ = List.map (fn f -> (p, _) = f; print "{p}: a blanket `unsafe module.` or `unsafe program.` in a trusted file marks every function at once: mark the functions that need it") blanket;
  # today's totals, per door
  through door = List.filter (fn r -> (d, _, _, _, _) = r; d == door) rows;
  marked rs = List.sum (List.map (fn r -> (_, _, m, _, _) = r; m) rs);
  contracts rs = List.sum (List.map (fn r -> (_, _, _, c, _) = r; c) rs);
  vouching = List.len (through "list");
  over = List.concat [
    (if vouching > vouchingCeiling then ["{vouching} entries vouch for something, over the ceiling of {vouchingCeiling}"] else []),
    (if marked (through "list") > markedCeiling then ["the list vouches for {marked (through "list")} marked functions, over the ceiling of {markedCeiling}"] else []),
    (if contracts (through "list") > contractsCeiling then ["the list vouches for {contracts (through "list")} trusted pure contracts, over the ceiling of {contractsCeiling}"] else [])];
  _ = List.map (fn s -> print "trust list: {s}. Adding to what the list vouches for is its owner's decision (docs/2026-12-25-TRUST-LIST-TARGET.md)") over;
  under = List.concat [
    (if vouching < vouchingCeiling then ["vouchingCeiling to {vouching}"] else []),
    (if marked (through "list") < markedCeiling then ["markedCeiling to {marked (through "list")}"] else []),
    (if contracts (through "list") < contractsCeiling then ["contractsCeiling to {contracts (through "list")}"] else [])];
  _ = List.map (fn s -> print "trust list: it vouches for less than the ceiling says: lower {s} in this check") under;
  _ = print "Trust list: {List.len entries} entries ({List.len entries - List.len listedSol} std, {List.len listedSol} sol/lib); {vouching} vouch for something ({marked (through "list")} marked functions, {contracts (through "list")} trusted pure contracts), {List.len entries - vouching} for nothing";
  _ = print "Prelude, always trusted: {marked (through "prelude")} marked functions in {List.len (through "prelude")} files. Marked, but on the caller's word: {marked (through "caller")}";
  pathsOf rs = List.map (fn r -> (_, p, _, _, _) = r; p) rs;
  findings = unique (List.concat [missing, stale, noInverses, List.map (fn f -> (p, _) = f; p) uncounted, pathsOf empty, pathsOf twice,
    pathsOf wrongDoor, List.map (fn f -> (p, _) = f; p) blanket, over, under]);
  H.settle "trust" root findings.
