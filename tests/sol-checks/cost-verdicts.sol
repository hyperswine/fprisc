# Intent: a cost verdict says what it rests on, and no more. `PROVEN` once
# covered `fact`, whose products outgrow a machine word, and `==` on two lists,
# counted as one step (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G1 to G5).
#   - a bound that computes on Ints of any size holds while they stay small, and
#     names the operations; a stated range or a fixed width proves it outright;
#   - a bound is for a run that returns, and the report names where one can stop;
#   - a function with a time budget may not reach a check nobody proved;
#   - every time from a manifest's ns_per_op is an estimate;
#   - Sol says which bounds it does not check.
H = use "helpers".
must what ok detail = if ok then Unit else error "cost-verdicts: {what}\n{detail}".
squash l = String.join " " (String.words l).
small ops = "CONDITIONAL (holds while every Int stays small; unbounded Int: {ops})".
# one line of the report holds every piece, whitespace aside
has out pieces = must "no line with {pieces}" (List.any (fn l -> List.all (fn p -> String.contains p l) pieces) (List.map squash (String.lines out))) out.
# the lines of the report under one function's name
under name out = String.join "\n" (taken (dropped name (String.lines out))).
dropped : String -> (ls : List String | measure ls) -> List String.
dropped name ls = case ls of [] -> [] | l :: rest -> if String.startsWith "  {name} " l then String.trim l :: rest else dropped name rest.
taken ls = case ls of l :: rest -> l :: more rest | [] -> [].
more : (ls : List String | measure ls) -> List String.
more ls = case ls of l :: rest -> if String.startsWith "            " l then String.trim l :: more rest else [] | [] -> [].

holds = "Small = Refine (n : Int | n >= 0 and n <= 1000).
grow : (n : Int | measure n) -> Int -> Int | work grow <= 6 * max 0 n + 6 | alloc grow <= 0 .
grow n acc = if n <= 0 then acc else grow (n - 1) (acc * n).
area : Small -> Small -> Int | work area <= 1 | alloc area <= 0 .
area w h = w * h.
fixed : I32 -> I32 -> I32 | work fixed <= 2 | alloc fixed <= 0 .
fixed a b = a * b + a.
wide : I64 -> Int | work wide <= 1 | alloc wide <= 0 .
wide x = I64.toInt x.
same : String -> String -> Bool | work same <= len a + 1 .
same a b = a == b.
pairs : (I32, Bool) -> (I32, Bool) -> Bool | work pairs <= 3 .
pairs a b = a == b.
Slots = Type (Slots Small Small Int).
spread : Slots -> Int | work spread <= 6 | alloc spread <= 0 .
spread m = case m of Slots a b _ -> a * 3 + b.
loose : Slots -> Int | alloc loose <= 0 .
loose m = case m of Slots _ _ c -> c + 1.
main = print (grow 5 1, area 3 4, same \"a\" \"b\", spread (Slots 1 2 3), loose (Slots 1 2 3)).
".
lists = "eql : List Int -> List Int -> Bool | work eql <= 9 .\neql a b = a == b.\nmain = print (eql [1] [2]).\n".
stops = "L = use \"std/list\".
quot : Int -> Int -> Int.
quot a b = a / b.
half : F64 -> F64 -> F64.
half a b = a / b.
safe : Int -> (b : Int | b != 0) -> Int.
safe a b = a / b.
pick : List Int -> Int -> Int.
pick xs i = xs ! i.
stop : Int -> Int.
stop n = if n > 3 then error \"too big\" else quot n (n - 1).
calls : Int -> Int.
calls n = safe n (n - 4) + L.length [n].
main = print (stop 3 + calls 7 + pick [1,2] 1).
".
manifest budgets = "name probe\ncompiler -\nruntime -\nhardware \"none\"\nns_per_op 1.0\nprimitive print 2000 0\n{budgets}".
bounded = "inc : Int -> Int | work inc <= 1 .\ninc x = x + 1 + 1.\nmain = print (inc 1).\n".

check : unsafe Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-cost-verdicts"; fpr = "{root}/fpr";
  env = [("FPR_HOME",root),("FPR_PATH",root),("XDG_CACHE_HOME","{work}/cache")];
  put name s = (path = "{work}/{name}"; _ = H.writeFile path (unwrap (Utf8.encode s)); path);
  report flags path = List.append [fpr,"compile","--check-only","--system=posix","--cost"] (List.append flags [path,"/dev/null"]);
  f1 = put "holds.fpr" holds; f2 = put "lists.fpr" lists; f3 = put "stops.fpr" stops;
  f4 = put "within.fprt" (manifest "budget safe 5us\n"); f5 = put "stops.fprt" (manifest "budget stop 5us\n");
  f6 = put "inc.sol" bounded; f7 = put "inc.fpr" bounded;
  runs = H.parallel (H.cpus Unit) (List.map (fn (n, argv) -> (n, argv, work, env, 120000))
    [("holds", report [] f1), ("lists", report [] f2), ("stops", report [] f3), ("within", report ["--manifest={f4}"] f3),
     ("budget", report ["--manifest={f5}"] f3), ("board", report ["--manifest={root}/machine/tangnano20k/fprisc-48.fprt"] f1),
     ("sol", [fpr,"sol",f6]), ("check-sol", [fpr,"check",f6]), ("check-fpr", [fpr,"check",f7])]);
  got name = (case List.filter (fn (n, _, _, _) -> n == name) runs of (_, c, o, e) :: _ -> (c, o, e) | [] -> error name);

  (c, o, e) = got "holds"; _ = must "every bound that holds is accepted" (c == 0) (o + e);
  _ = has o ["grow: declared work <= 6·max(0, n) + 6 ", small "grow *, grow -"];
  _ = has o ["grow: declared alloc <= 0 derived 0 {small "grow *, grow -"}"];
  _ = List.map (fn l -> has o ["{l} PROVEN"]) ["area: declared work <= 1 derived 1", "area: declared alloc <= 0 derived 0", "fixed: declared work <= 2 derived 2",
    "fixed: declared alloc <= 0 derived 0", "wide: declared work <= 1 derived 1", "same: declared work <= len a + 1 derived len a + 1", "pairs: declared work <= 3 derived 3"];
  # a refined field is small when it is read back; a plain Int field may not be
  _ = has o ["spread: declared alloc <= 0 derived 0 PROVEN"]; _ = has o ["spread: declared work <= 6 derived 6 PROVEN"];
  _ = has o ["loose: declared alloc <= 0 derived 0 {small "loose +"}"];
  # an I64 past the tagged range needs a big Int, so only its allocation assumes
  _ = has o ["wide: declared alloc <= 0 derived 0 {small "wide I64.toInt"}"];
  _ = must "a note where a function computes on any Int, and only there" (String.contains "while every Int stays small (unbounded Int in work: grow *, grow -; alloc: grow *, grow -)" (under "grow" o)
    and not (String.contains "every Int" (under "area" o)) and not (String.contains "every Int" (under "fixed" o))) o;

  (c, o, e) = got "lists"; _ = must "== on lists is not one step" (c != 0 and String.contains "UNPROVED (opaque: == on List)" e) (o + e);

  (c, o, e) = got "stops"; _ = must "a report is no refusal" (c == 0) (o + e);
  stopped name = under name o;
  _ = must "stop reaches its own error and quot's division" (String.contains "not for a run that stops itself (quot (/), stop error)" (stopped "stop")) o;
  _ = must "an unproved argument stands under its caller" (String.contains "not for a run that stops itself (calls safe)" (stopped "calls")) o;
  _ = must "an index can miss" (String.contains "(pick (!))" (stopped "pick")) o;
  _ = must "a stated divisor and a float division cannot stop" (not (String.contains "stops itself" (stopped "safe")) and not (String.contains "stops itself" (stopped "half"))) o;

  (c, o, e) = got "within"; _ = must "a budget on a function that cannot stop" (c == 0) (o + e);
  _ = has o ["target probe:", "1.0 ns/op, a placeholder: times are estimates"];
  _ = has o ["safe work 1 ops → 1 ns ESTIMATE (placeholder ns_per_op) within budget 5 µs, while every Int stays small (unbounded Int: safe /)"];
  _ = must "no time from one price is PROVEN" (not (String.contains "PROVEN within budget" o)) o;
  (c, o, e) = got "budget";
  _ = must "a budget over an unproved divisor is refused" (c != 0 and String.contains "stops.fpr:2: in quot: (/) requires (divisor != 0), which is not proved here (stop has a time budget: guard the divisor, or state it as a precondition of quot)" e) (o + e);
  (c, o, e) = got "board"; _ = must "the board's manifest loads" (c == 0) (o + e);
  _ = has o ["target fprisc-48:", "1000.0 ns/op, a placeholder: times are estimates"];

  _ = List.map (fn n -> (c, o, e) = got n; must "{n}: a bound Sol does not check is named, not refused" (c == 0 and String.contains "bounds not checked by Sol: inc (work)" (o + e)) (o + e)) ["sol", "check-sol"];
  (c, o, e) = got "check-fpr"; _ = must "the native check refuses it" (c != 0 and String.contains "inc: declared work <= 1   derived 2   OVER" (o + e)) (o + e);
  print "cost-verdicts: small Ints, trap sites, budgets over unproved checks, estimates, Sol's unchecked bounds: PASS".
>! check Unit.
