# Intent: hold the Builtin profile to v1.0 semantics §7 rule 3
# (docs/2026-11-26-V1-SEMANTICS.md): it has no run-time check to fall back on,
# so a precondition, a divisor, a shift count or a bit number that is not
# proved is refused, with the file and line. The accepted programs are the ways
# to prove one. Without the refusals a kernel or a driver would stop at a trap
# that no report had mentioned.
H = use "helpers".
need = "need : (n : Int | n > 0) -> Int .\nneed n = n.\n".
sum = "f : (n : Int | n >= 0 and n <= 50) -> (acc : Int | acc >= 0 and acc <= 100000) -> Int .\nf n acc = if n <= 0 then acc else g (if acc > 90000 then 0 else acc + n).\n".
# name, program, and what the refusal must say ("" when it must compile)
cases : List (String, String, String) .
cases =
  [("call",need + "wrap x = need x.\nmain = wrap 3.\n","call.fpr:4: in wrap: need requires (n > 0), which is not proved here (profile builtin has no run-time check: guard the call, or state it as a precondition of wrap)"),
   ("call-guarded",need + "wrap x = if x > 0 then need x else 1.\nmain = wrap 3.\n",""),
   ("as-a-value",need + "apply : (Int -> Int) -> Int -> Int .\napply f x = f x.\nmain = apply need 3.\n","in main: need requires (n > 0)"),
   ("require","wrap : Int -> Int .\nwrap x = _ = require (x > 0) \"positive\"; x.\nmain = wrap 3.\n","in wrap: require (x > 0) is not proved here"),
   ("result","Pos = Refine (n : Int | n > 0).\nwrap : Int -> Pos .\nwrap x = x.\nmain = wrap 3.\n","in wrap: the result type ensures (result > 0), which is not proved at this return"),
   ("divide","quot : Int -> Int -> Int .\nquot a b = a / b.\nmain = quot 3 4.\n","divide.fpr:2: in quot: (/) requires (divisor != 0)"),
   ("divide-stated","quot : Int -> (b : Int | b != 0) -> Int .\nquot a b = a / b.\nmain = quot 3 4.\n",""),
   ("remainder","left : Int -> Int -> Int .\nleft a b = a % b.\nmain = left 3 4.\n","in left: (%) requires (divisor != 0)"),
   # a float divided by 0 is an infinity: it never stops the program
   ("divide-floats","half : F64 -> F64 -> F64 .\nhalf a b = a / b.\nmain = half 3.0 4.0.\n",""),
   ("divide-i32","q : I32 -> I32 -> I32 .\nq a b = a / b.\nmain = I32.toInt (q (I32.truncN 3) (I32.truncN 4)).\n","in q: (/) requires (divisor != 0)"),
   ("divide-unsigned","q : I32 -> I32 -> I32 .\nq a b = I32.divU a b.\nmain = I32.toInt (q (I32.truncN 3) (I32.truncN 4)).\n","in q: I32.divU requires (b != 0)"),
   ("remainder-as-a-value","apply : (Int -> Int -> Int) -> Int -> Int .\napply f x = f x 2.\nmain = apply Int.mod 3.\n","in main: Int.mod requires (b != 0"),
   ("literal-zero","main = 1 / 0.\n","in main: `(/)` requires `divisor != 0`, which is false here."),
   # a branch that a constant switches off asks for nothing
   ("switched-off","chunk = 0.\nq : Int -> Int .\nq a = if chunk > 0 then a / chunk else a.\nmain = q 3.\n",""),
   ("shift","q : Int -> Int -> Int .\nq a b = BITSHIFTL a b.\nmain = q 3 4.\n","in q: BITSHIFTL requires (k >= 0)"),
   ("shift-guarded","q : Int -> Int -> Int .\nq a b = if b < 0 or b > 29 then 0 else BITSHIFTL a b.\nmain = q 3 4.\n",""),
   ("bit","q : I32 -> Int -> I32 .\nq a b = I32.setBit a b.\nmain = I32.toInt (q (I32.truncN 3) 4).\n","in q: I32.setBit requires (i >= 0 and i < 32)"),
   ("bit-guarded","q : I32 -> Int -> I32 .\nq a b = if b >= 0 and b < 32 then I32.setBit a b else a.\nmain = I32.toInt (q (I32.truncN 3) 4).\n",""),
   ("chosen","q : Int -> Int -> Int .\nq a e = s = if e == 1 then 4 else if e == 2 then 8 else 16; a / s.\nmain = q 3 4.\n",""),
   ("chosen-zero","q : Int -> Int -> Int .\nq a e = s = if e == 1 then 4 else if e == 2 then 0 else 16; a / s.\nmain = q 3 4.\n","in q: (/) requires (divisor != 0)"),
   ("named-constant","limit = BITSHIFTL 1 12.\nq : Int -> Int .\nq a = a / limit + a % (limit - 1).\nmain = q 3.\n",""),
   ("bounded-sum",sum + "g : (x : Int | x >= 0 and x <= 90050) -> Int .\ng x = x.\nmain = f 3 4.\n",""),
   ("bounded-sum-by-one",sum + "g : (x : Int | x >= 0 and x <= 90049) -> Int .\ng x = x.\nmain = f 3 4.\n","in f: g requires (x >= 0 and x <= 90049)")].

job root work c = (name, body, _) = c;
  path = "{work}/{name}.fpr";
  _ = H.writeFile path (unwrap (Utf8.encode ("profile builtin.\n" + body)));
  (name, ["{root}/fpr","compile","--system=bare-metal","--check-only",path,"/dev/null"], work, [("FPR_HOME",root),("XDG_CACHE_HOME","{work}/cache")], 120000).
verdict p = ((name, _, want), (_, code, out, err)) = p;
  ok = if want == "" then code == 0 else code == 1 and String.contains "=== PRECONDITION: ERRORS ===" err and String.contains want err;
  if ok then [] else _ = print "FAIL {name}: exit {code}, wanted {if want == "" then "it to compile" else want}\n{out}{err}"; [name].
check : unsafe Unit -> Unit.
check u = root = H.root Unit; work = tempDir "fpr-builtin-preconds";
  failed = List.concat (List.map verdict (List.zip cases (H.parallel (H.cpus Unit) (List.map (job root work) cases))));
  if failed == [] then print "builtin preconditions: {List.len cases} programs: PASS" else error "builtin-preconds: {failed}".
>! check Unit.
