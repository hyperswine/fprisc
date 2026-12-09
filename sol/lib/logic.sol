# logic.sol — a Prolog engine on Sol's linear mutable Vector.
#
# The WAM's state model maps directly onto linear types: ONE heap of tagged
# cells, destructively bound, threaded linearly through the whole search;
# a trail records bindings so backtracking = unwind trail + reset heap top.
# No copies, no persistent maps — the machine mutates in place and undoes.
#
# Heap cell {tag, val} (SoA, two unboxed i64 columns):
#   tag 0 REF  val = addr        (val == own addr  =>  unbound variable)
#   tag 1 CON  val = symbol id
#   tag 2 INT  val = integer
#   tag 3 STR  val = addr of FUN cell
#   tag 4 FUN  val = symId * 1024 + arity   (args in the next arity cells)
#
# Machine m = (hp, ht, hl, tr, tt, tl):
#   heap vec, heap top (next free addr), heap physical len,
#   trail vec, trail top, trail physical len.  Soft tops let backtracking
#   "truncate" by moving a counter; cells above are reused by later allocs.
#
# Declared simplifications vs a real WAM / full Prolog:
#   structure copying, not compiled instructions; no argument registers or
#   first-arg indexing; no occurs check (standard); `!=` decided at call
#   time (no constraint store); `is` on unbound = fail, not error; depth-
#   first with global fuel; no cut/not/floats/strings.

base = use "base".

# ---------- interned symbols: builtins get FIXED ids ----------
# 1 is  2 plus  3 minus  4 mul  5 div  6 mod  7 gt  8 lt  9 gte  10 lte
# 11 unify  12 neq  13 true  14 fail  15 write  16 nl
builtinSyms = ["is", "plus", "minus", "mul", "div", "mod", "gt", "lt",
               "gte", "lte", "unify", "neq", "true", "fail", "write", "nl"].

symsInit : unsafe List (String, Int) .
symsInit = mkSyms 1 builtinSyms.
mkSyms : unsafe Int -> List a -> List (a, Int) .
mkSyms _ [] = [].
mkSyms k (n :: r) = (n, k) :: mkSyms (k + 1) r.

Opt = Type (Nope | Got x).

lookupS : unsafe a -> List (a, b) -> Opt .
lookupS _ [] = Nope.
lookupS k ((k2, v) :: _) | k2 == k = Got v.
lookupS k (_ :: r) = lookupS k r.

symsLen ps = List.len ps.

# intern name -> (id, syms')
intern : unsafe a -> List (a, Int) -> (Int, List (a, Int)) .
intern nm syms = case lookupS nm syms of
  Got i -> (i, syms)
| Nope -> internNew nm syms.
internNew nm syms = i = symsLen syms + 1; (i, (nm, i) :: syms).

symName : unsafe a -> List (String, a) -> String .
symName i syms = case syms of [] -> "?sym{i}" | p :: r -> snStep i p r.
snStep : unsafe a -> (String, a) -> List (String, a) -> String .
snStep i p r = (nm, k) = p; if k == i then nm else symName i r.

# ---------- clause-store terms (pure data; copied to heap per try) ----------
# PT: PA symid | PV varIdx (0..nv-1) | PI int | PC symid [PT]
PT = Type (PA x | PV x | PI x | PC x y).

functorOf t = case t of
  PA s -> s
| PC s args -> s
| PV i -> 0
| PI n -> 0.

# ---------- machine primitives ----------
cellRec t v = {tag = t, val = v}.

# allocate a cell at the soft top (reuse or push); returns (m, addr)
halloc t v m =
  (hp, ht, hl, tr, tt, tl) = m;
  if ht < hl then hallocSet t v hp ht hl tr tt tl
  else hallocPush t v hp ht hl tr tt tl.
hallocSet t v hp ht hl tr tt tl =
  hp2 = Vector.Lin.set ht (cellRec t v) hp;
  ((hp2, ht + 1, hl, tr, tt, tl), ht).
hallocPush t v hp ht hl tr tt tl =
  hp2 = Vector.Lin.push (cellRec t v) hp;
  ((hp2, ht + 1, hl + 1, tr, tt, tl), ht).

freshVar m =
  (hp, ht, hl, tr, tt, tl) = m;
  halloc 0 ht (hp, ht, hl, tr, tt, tl).

cellAt a m =
  (hp, ht, hl, tr, tt, tl) = m;
  (c, hp2) = Vector.Lin.get a hp;
  ((hp2, ht, hl, tr, tt, tl), c.tag, c.val).

setCell a t v m =
  (hp, ht, hl, tr, tt, tl) = m;
  hp2 = Vector.Lin.set a (cellRec t v) hp;
  (hp2, ht, hl, tr, tt, tl).

# record a binding on the trail (soft top, reuse or push)
trailPush a m =
  (hp, ht, hl, tr, tt, tl) = m;
  if tt < tl then trSet a hp ht hl tr tt tl
  else trPush a hp ht hl tr tt tl.
trSet a hp ht hl tr tt tl = tr2 = Vector.Lin.set tt a tr; (hp, ht, hl, tr2, tt + 1, tl).
trPush a hp ht hl tr tt tl = tr2 = Vector.Lin.push a tr; (hp, ht, hl, tr2, tt + 1, tl + 1).

bind a t v m = trailPush a (setCell a t v m).

# Reading marks threads both owned vectors along with the counters.
marks : (Vector 1 a, Int, Int, Vector 1 b, Int, Int) -> (Int, Int, (Vector 1 a, Int, Int, Vector 1 b, Int, Int)).
marks m = (hp, ht, hl, tr, tt, tl) = m; (ht, tt, (hp, ht, hl, tr, tt, tl)).

# backtrack: unbind everything trailed since tmark, reset heap top
undoTo : unsafe a -> Int -> (Vector 1 _, b, c, Vector 1 Int, Int, d) -> (Vector 1 _, a, c, Vector 1 Int, Int, d) .
undoTo hmark tmark m =
  (hp, ht, hl, tr, tt, tl) = m;
  m2 = unwind tmark (hp, ht, hl, tr, tt, tl);
  resetTops hmark tmark m2.
unwind : unsafe Int -> (Vector 1 _, a, b, Vector 1 Int, Int, c) -> (Vector 1 _, a, b, Vector 1 Int, Int, c) .
unwind tmark m =
  (hp, ht, hl, tr, tt, tl) = m;
  if tt <= tmark then (hp, ht, hl, tr, tt, tl)
  else unwind1 tmark hp ht hl tr tt tl.
unwind1 : unsafe Int -> Vector 1 _ -> a -> b -> Vector 1 Int -> Int -> c -> (Vector 1 _, a, b, Vector 1 Int, Int, c) .
unwind1 tmark hp ht hl tr tt tl =
  (a, tr2) = Vector.Lin.get (tt - 1) tr;
  hp2 = Vector.Lin.set a (cellRec 0 a) hp;
  unwind tmark (hp2, ht, hl, tr2, tt - 1, tl).
resetTops hmark tmark m =
  (hp, ht, hl, tr, tt, tl) = m;
  (hp, hmark, hl, tr, tmark, tl).

# ---------- deref ----------
deref : unsafe Int -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), Int, Int, Int) .
deref a m =
  (m2, t, v) = cellAt a m;
  if t == 0 and v != a then deref v m2
  else (m2, a, t, v).

# ---------- unification ----------
unify : unsafe Int -> Int -> (Vector 1 _, a, b, Vector 1 Int, Int, Int) -> ((Vector 1 _, a, b, Vector 1 Int, Int, Int), Bool) .
unify a b m =
  (m1, a2, ta, va) = deref a m;
  (m2, b2, tb, vb) = deref b m1;
  if a2 == b2 then (m2, True)
  else unify2 a2 ta va b2 tb vb m2.

unify2 : unsafe Int -> Int -> Int -> Int -> Int -> Int -> (Vector 1 _, a, b, Vector 1 Int, Int, Int) -> ((Vector 1 _, a, b, Vector 1 Int, Int, Int), Bool) .
unify2 a ta va b tb vb m =
  if ta == 0 then (bind a 0 b m, True)
  else if tb == 0 then (bind b 0 a m, True)
  else unifyNV a ta va b tb vb m.

unifyNV : unsafe Int -> Int -> Int -> Int -> Int -> Int -> (Vector 1 _, a, b, Vector 1 Int, Int, Int) -> ((Vector 1 _, a, b, Vector 1 Int, Int, Int), Bool) .
unifyNV a ta va b tb vb m =
  if ta == tb and (ta == 1 or ta == 2) then (m, va == vb)
  else if ta == 3 and tb == 3 then unifyStr va vb m
  else (m, False).

unifyStr : unsafe Int -> Int -> (Vector 1 _, a, b, Vector 1 Int, Int, Int) -> ((Vector 1 _, a, b, Vector 1 Int, Int, Int), Bool) .
unifyStr fa fb m =
  (m1, tfa, va) = cellAt fa m;
  (m2, tfb, vb) = cellAt fb m1;
  if va != vb then (m2, False)
  else unifyArgs 1 (va % 1024) fa fb m2.

unifyArgs : unsafe Int -> Int -> Int -> Int -> (Vector 1 _, a, b, Vector 1 Int, Int, Int) -> ((Vector 1 _, a, b, Vector 1 Int, Int, Int), Bool) .
unifyArgs k n fa fb m | k > n = (m, True).
unifyArgs k n fa fb m =
  (m2, ok) = unify (fa + k) (fb + k) m;
  if ok then unifyArgs (k + 1) n fa fb m2
  else (m2, False).

# ---------- instantiate a clause term onto the heap ----------
# vars pre-allocated at vbase: PV i -> vbase + i (i is 0-based)
inst : unsafe PT -> Int -> (Vector 1 _, Int, Int, a, b, c) -> ((Vector 1 _, Int, Int, a, b, c), Int) .
inst t vbase m = case t of
  PV i -> (m, vbase + i)
| PI n -> halloc 2 n m
| PA s -> halloc 1 s m
| PC s args -> instC s args vbase m.

instC : unsafe Int -> List PT -> Int -> (Vector 1 _, Int, Int, a, b, c) -> ((Vector 1 _, Int, Int, a, b, c), Int) .
instC s args vbase m =
  n = List.len args;
  (m1, addrs) = instArgs args vbase m;
  (m2, f) = halloc 4 (s * 1024 + n) m1;
  m3 = pushRefs addrs m2;
  halloc 3 f m3.

instArgs : unsafe List PT -> Int -> (Vector 1 _, Int, Int, a, b, c) -> ((Vector 1 _, Int, Int, a, b, c), List Int) .
instArgs ts vbase m = case ts of [] -> (m, []) | t :: r -> iaStep t r vbase m.
iaStep : unsafe PT -> List PT -> Int -> (Vector 1 _, Int, Int, a, b, c) -> ((Vector 1 _, Int, Int, a, b, c), List Int) .
iaStep t r vbase m =
  (m1, a) = inst t vbase m;
  (m2, rest) = instArgs r vbase m1;
  (m2, a :: rest).

pushRefs : unsafe List a -> (Vector 1 _, Int, Int, b, c, d) -> (Vector 1 _, Int, Int, b, c, d) .
pushRefs addrs m = case addrs of [] -> m | a :: r -> prStep a r m.
prStep : unsafe a -> List a -> (Vector 1 _, Int, Int, b, c, d) -> (Vector 1 _, Int, Int, b, c, d) .
prStep a r m = (m1, u) = halloc 0 a m; pushRefs r m1.

allocVars : unsafe Int -> (Vector 1 _, Int, Int, a, b, c) -> (Vector 1 _, Int, Int, a, b, c) .
allocVars n m | n == 0 = m.
allocVars n m = (m1, u) = freshVar m; allocVars (n - 1) m1.

# ---------- arithmetic over heap terms ----------
evalA : unsafe Int -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), Opt) .
evalA a m =
  (m1, a2, t, v) = deref a m;
  if t == 2 then (m1, Got v)
  else if t == 3 then evalStr v m1
  else (m1, Nope).

evalStr : unsafe Int -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), Opt) .
evalStr f m =
  (m1, tf, fv) = cellAt f m;
  s = fv / 1024;
  ar = fv % 1024;
  if s >= 2 and s <= 6 and ar == 2 then evalBin s f m1
  else (m1, Nope).

evalBin : unsafe Int -> Int -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), Opt) .
evalBin s f m =
  (m1, ra) = evalA (f + 1) m;
  (m2, rb) = evalA (f + 2) m1;
  case ra of
    Nope -> (m2, Nope)
  | Got x -> (case rb of Nope -> (m2, Nope) | Got y -> (m2, applyOp s x y)).

applyOp s x y =
  if s == 2 then Got (x + y)
  else if s == 3 then Got (x - y)
  else if s == 4 then Got (x * y)
  else if s == 5 then (if y == 0 then Nope else Got (x / y))
  else if y == 0 then Nope else Got (x % y).

# ---------- rendering heap terms ----------
rend : unsafe Int -> List (String, Int) -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), String) .
rend a syms m =
  (m1, a2, t, v) = deref a m;
  if t == 0 then (m1, "_G{a2}")
  else if t == 1 then (m1, symName v syms)
  else if t == 2 then (m1, "{v}")
  else rendStr v syms m1.

rendStr : unsafe Int -> List (String, Int) -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), String) .
rendStr f syms m =
  (m1, tf, fv) = cellAt f m;
  s = fv / 1024;
  ar = fv % 1024;
  (m2, argsS) = rendArgs 1 ar f syms m1;
  (m2, "({symName s syms}{argsS})").

rendArgs : unsafe Int -> Int -> Int -> List (String, Int) -> (Vector 1 _, a, b, c, d, e) -> ((Vector 1 _, a, b, c, d, e), String) .
rendArgs k n f syms m | k > n = (m, "").
rendArgs k n f syms m =
  (m1, s) = rend (f + k) syms m;
  (m2, rest) = rendArgs (k + 1) n f syms m1;
  (m2, " {s}{rest}").

# ---------- the solver ----------
# db     : [(functorSym, headPT, [bodyPT], nvars)]
# goals  : [heap addr]
# qvars  : [(name, addr)] query variables to report
# returns (m, fuelLeft, [solutionString])  — solutions in reverse order
solveG : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
solveG db syms m goals fuel qvars sols | fuel <= 0 = (m, 0, sols).
solveG db syms m goals fuel qvars sols =
  case goals of
    [] -> emitSol syms m fuel qvars sols
  | g :: gs -> solveGoal db syms m g gs fuel qvars sols.

emitSol : unsafe List (String, Int) -> (Vector 1 _, a, b, c, d, e) -> f -> List (g, Int) -> List String -> ((Vector 1 _, a, b, c, d, e), f, List String) .
emitSol syms m fuel qvars sols =
  (m2, s) = rendQVars qvars syms m;
  (m2, fuel, s :: sols).

rendQVars : unsafe List (a, Int) -> List (String, Int) -> (Vector 1 _, b, c, d, e, f) -> ((Vector 1 _, b, c, d, e, f), String) .
rendQVars qs syms m = case qs of [] -> (m, "true") | q :: r -> rqStep q r syms m.
rqStep : unsafe (a, Int) -> List (a, Int) -> List (String, Int) -> (Vector 1 _, b, c, d, e, f) -> ((Vector 1 _, b, c, d, e, f), String) .
rqStep q r syms m =
  (nm, a) = q;
  (m1, s) = rend a syms m;
  (m2, rest) = rendQVars r syms m1;
  (m2, if rest == "true" then "{nm} = {s}" else "{nm} = {s}, {rest}").

solveGoal : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
solveGoal db syms m g gs fuel qvars sols =
  (m1, g2, t, v) = deref g m;
  if t == 1 then dispatch db syms m1 v 0 g2 gs fuel qvars sols
  else if t == 3 then dispatchStr db syms m1 v g2 gs fuel qvars sols
  else (m1, fuel, sols).

dispatchStr : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
dispatchStr db syms m f g gs fuel qvars sols =
  (m1, tf, fv) = cellAt f m;
  dispatch db syms m1 (fv / 1024) f g gs fuel qvars sols.

# f = FUN cell addr (args at f+1..) or 0 for atoms; s = functor symbol
dispatch : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> Int -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
dispatch db syms m s f g gs fuel qvars sols =
  if s == 13 then solveG db syms m gs fuel qvars sols                    # true
  else if s == 14 then (m, fuel, sols)                                   # fail
  else if s == 1 then doIs db syms m f gs fuel qvars sols                # is
  else if s >= 7 and s <= 10 then doCmp db syms m s f gs fuel qvars sols # > < >= <=
  else if s == 11 then doUnify db syms m f gs fuel qvars sols
  else if s == 12 then doNeq db syms m f gs fuel qvars sols
  else if s == 15 then doWrite db syms m f gs fuel qvars sols
  else if s == 16 then doNl db syms m gs fuel qvars sols
  else tryClauses db syms m (clausesFor s db) g gs fuel qvars sols.

doIs : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doIs db syms m f gs fuel qvars sols =
  (m1, r) = evalA (f + 2) m;
  case r of
    Nope -> (m1, fuel, sols)
  | Got n -> doIs2 db syms m1 f n gs fuel qvars sols.
doIs2 : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doIs2 db syms m f n gs fuel qvars sols =
  (m1, na) = halloc 2 n m;
  (m2, ok) = unify (f + 1) na m1;
  if ok then solveG db syms m2 gs fuel qvars sols
  else (m2, fuel, sols).

doCmp : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doCmp db syms m s f gs fuel qvars sols =
  (m1, ra) = evalA (f + 1) m;
  (m2, rb) = evalA (f + 2) m1;
  case ra of
    Nope -> (m2, fuel, sols)
  | Got x -> (case rb of
      Nope -> (m2, fuel, sols)
    | Got y -> if cmpOp s x y then solveG db syms m2 gs fuel qvars sols else (m2, fuel, sols)).

cmpOp s x y =
  if s == 7 then x > y
  else if s == 8 then x < y
  else if s == 9 then x >= y
  else x <= y.

doUnify : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doUnify db syms m f gs fuel qvars sols =
  (hm, tm, marked) = marks m;
  (m1, ok) = unify (f + 1) (f + 2) marked;
  if ok then solveG db syms m1 gs fuel qvars sols
  else (undoTo hm tm m1, fuel, sols).

# != at call time: succeed iff NOT unifiable right now (bindings undone)
doNeq : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doNeq db syms m f gs fuel qvars sols =
  (hm, tm, marked) = marks m;
  (m1, ok) = unify (f + 1) (f + 2) marked;
  m2 = undoTo hm tm m1;
  if ok then (m2, fuel, sols)
  else solveG db syms m2 gs fuel qvars sols.

doWrite : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doWrite db syms m f gs fuel qvars sols =
  (m1, s) = rend (f + 1) syms m;
  u = print s;
  solveG db syms m1 gs fuel qvars sols.

doNl : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
doNl db syms m gs fuel qvars sols =
  u = print "";
  solveG db syms m gs fuel qvars sols.

clausesFor : unsafe a -> List (a, b, c, d) -> List (b, c, d) .
clausesFor s db = case db of [] -> [] | c :: r -> cfStep s c r.
cfStep : unsafe a -> (a, b, c, d) -> List (a, b, c, d) -> List (b, c, d) .
cfStep s c r =
  (fs, hd, body, nv) = c;
  if fs == s then (hd, body, nv) :: clausesFor s r
  else clausesFor s r.

tryClauses : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> List (PT, List PT, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
tryClauses db syms m cs g gs fuel qvars sols =
  case cs of [] -> (m, fuel, sols) | c :: rest -> tcStep db syms m c rest g gs fuel qvars sols.

tcStep : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> (PT, List PT, Int) -> List (PT, List PT, Int) -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
tcStep db syms m c rest g gs fuel qvars sols =
  (hd, body, nv) = c;
  (hm, tm, marked) = marks m;
  vbase0 = hm;
  m1 = allocVars nv marked;
  (m2, haddr) = inst hd vbase0 m1;
  (m3, ok) = unify haddr g m2;
  (m4, fuel2, sols2) = tcBody db syms m3 ok body vbase0 gs (fuel - 1) qvars sols;
  m5 = undoTo hm tm m4;
  tryClauses db syms m5 rest g gs fuel2 qvars sols2.

tcBody : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> Bool -> List PT -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
tcBody db syms m ok body vbase gs fuel qvars sols =
  if not ok then (m, fuel, sols)
  else tcBody2 db syms m body vbase gs fuel qvars sols.
tcBody2 : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> (Vector 1 _, Int, Int, Vector 1 Int, Int, Int) -> List PT -> Int -> List Int -> Int -> List (a, Int) -> List String -> ((Vector 1 _, Int, Int, Vector 1 Int, Int, Int), Int, List String) .
tcBody2 db syms m body vbase gs fuel qvars sols =
  (m1, baddrs) = instArgs body vbase m;
  solveG db syms m1 (base2append baddrs gs) fuel qvars sols.

base2append : unsafe List a -> List a -> List a .
base2append xs ys = case xs of [] -> ys | x :: r -> x :: base2append r ys.

# ---------- top-level query ----------
# qpairs = [(name, varIdx)] — with vbase 0 the heap addr IS the (0-based) index
# returns (solutions in order, fuelLeft)
runQuery : unsafe List (Int, PT, List PT, Int) -> List (String, Int) -> List PT -> Int -> List (a, Int) -> Int -> (List String, Int) .
runQuery db syms goalsPT nqv qpairs fuel =
  hp = Vector.Lin.new Unit;
  tr = Vector.Lin.new Unit;
  m0 = (hp, 0, 0, tr, 0, 0);
  m1 = allocVars nqv m0;
  (m2, gaddrs) = instArgs goalsPT 0 m1;
  (m3, fuelLeft, sols) = solveG db syms m2 gaddrs fuel qpairs [];
  (hp2, ht, hl, tr2, tt, tl) = m3;
  u1 = Vector.Lin.free hp2;
  u2 = Vector.Lin.free tr2;
  (rev [] sols, fuelLeft).

rev : unsafe List a -> List a -> List a .
rev acc xs = case xs of [] -> acc | x :: r -> rev (x :: acc) r.
