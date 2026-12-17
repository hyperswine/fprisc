# plparse.sol — parser for the Infera-style Prolog syntax subset:
#   facts        head.
#   rules        head <- goal, goal, ... .
#   queries      > goal, ... ?
#   terms        atoms, Vars, _, ints, f a (g b) juxtaposition compounds
#   operators    * / %  over  + -  over  the non-assoc  > < >= <= != = is
# Operator applications parse to compounds named plus/minus/mul/div/mod/
# gt/lt/gte/lte/neq/unify/is — which intern onto the engine's reserved
# builtin symbol ids, so the parser needs no special knowledge of them.
# Comments (# to end of line) are stripped; '.' ends a clause, '?' a query.

base = use "base".
logic = use "logic".

Opt2 = Type (Nope2 | Got2 x).

# raw terms before interning/numbering
R = Type (RA x | RV x | RI x | RC x y).

# tokens: (kind, text, num)  kind 1=int 2=atom 3=var 4=punct
tInt n = (1, "", n).
tAtom s = (2, s, 0).
tVar s = (3, s, 0).
tP s = (4, s, 0).

tkKind t = (k, s, n) = t; k.
tkStr t = (k, s, n) = t; s.
tkNum t = (k, s, n) = t; n.

isP t s2 = (k, s, n) = t; k == 4 and s == s2.

# ---------- tokenizer ----------
isDigit c | c >= 48, c <= 57 = True.
isDigit _ = False.
isLower 95 = True.
isLower c | c >= 97, c <= 122 = True.
isLower _ = False.
isUpper c | c >= 65, c <= 90 = True.
isUpper _ = False.
isIdent c | isLower c = True.
isIdent c | isUpper c = True.
isIdent c = isDigit c.

# strip comment: cut line at first '#'
stripC ln =
  k = String.find 35 ln;
  if k < 0 then ln else String.slice ln 0 k.

tokLine : unsafe String -> List (Int, String, Int) .
tokLine ln = toks (stripC ln) 0.

toks : unsafe String -> Int -> List (Int, String, Int) .
toks ln i | i >= String.len ln = [].
toks ln i = tok1 ln i (String.at ln i).

tok1 : unsafe String -> Int -> Int -> List (Int, String, Int) .
tok1 ln i 32 = toks ln (i + 1).
tok1 ln i 95 = lexIdent ln i i tVar.
tok1 ln i c | isDigit c = lexInt ln i 0.
tok1 ln i c | isLower c = lexIdent ln i i tAtom.
tok1 ln i c | isUpper c = lexIdent ln i i tVar.
tok1 ln i c = lexPunct ln i c.

lexInt : unsafe String -> Int -> Int -> List (Int, String, Int) .
lexInt ln i acc | i < String.len ln, isDigit (String.at ln i) =
  lexInt ln (i + 1) (acc * 10 + (String.at ln i - 48)).
lexInt ln i acc = tInt acc :: toks ln i.

lexIdent : unsafe String -> Int -> Int -> (String -> (Int, String, Int)) -> List (Int, String, Int) .
lexIdent ln s i mk | i < String.len ln, isIdent (String.at ln i) = lexIdent ln s (i + 1) mk.
lexIdent ln s i mk = mk (String.slice ln s i) :: toks ln i.

# multi-char puncts: <-  >=  <=  !=  (literal-pattern dispatch on (c, next))
lexPunct : unsafe String -> Int -> Int -> List (Int, String, Int) .
lexPunct ln i c = lexP2 c (punNxt ln i) ln i.
punNxt ln i | i + 1 < String.len ln = String.at ln (i + 1).
punNxt _ _ = 0.
lexP2 : unsafe Int -> Int -> String -> Int -> List (Int, String, Int) .
lexP2 60 45 ln i = tP "<-" :: toks ln (i + 2).
lexP2 62 61 ln i = tP ">=" :: toks ln (i + 2).
lexP2 60 61 ln i = tP "<=" :: toks ln (i + 2).
lexP2 33 61 ln i = tP "!=" :: toks ln (i + 2).
lexP2 c _ ln i = tP (String.fromCode c) :: toks ln (i + 1).

tokAll : unsafe List String -> List (Int, String, Int) .
tokAll [] = [].
tokAll (l :: r) = (tokLine l) + (tokAll r).

# ---------- precedence-climbing parser over the token list ----------
# every parser returns (result, remainingTokens); errors panic

expect toks s = case toks of
  [] -> error "expected {s} at end of input"
| t :: r -> if isP t s then r else error "expected {s} near {tkStr t}".

peekP toks s = case toks of
  t :: r -> isP t s
| _ -> False.

pExpr : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pExpr toks = pCmp toks.

cmpName ">" = "gt".
cmpName "<" = "lt".
cmpName ">=" = "gte".
cmpName "<=" = "lte".
cmpName "!=" = "neq".
cmpName "=" = "unify".
cmpName _ = "".

pCmp : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pCmp toks =
  (l, t1) = pAdd toks;
  case t1 of
    t :: r -> pCmp2 l t t1 r
  | _ -> (l, t1).
pCmp2 : unsafe R -> (Int, String, a) -> List (Int, String, a) -> List (Int, String, a) -> (R, List (Int, String, a)) .
pCmp2 l t t1 r =
  if tkKind t == 2 and tkStr t == "is" then pCmpRhs "is" l r
  else if tkKind t == 4 and cmpName (tkStr t) != "" then pCmpRhs (cmpName (tkStr t)) l r
  else (l, t1).
pCmpRhs : unsafe String -> R -> List (Int, String, a) -> (R, List (Int, String, a)) .
pCmpRhs nm l r =
  (rhs, t2) = pAdd r;
  (RC nm [l, rhs], t2).

pAdd : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pAdd toks =
  (l, t1) = pMul toks;
  pAddLoop l t1.
pAddLoop : unsafe R -> List (Int, String, a) -> (R, List (Int, String, a)) .
pAddLoop l toks = case toks of
  t :: r ->
    if isP t "+" then pAddStep "plus" l r
    else if isP t "-" then pAddStep2 "minus" l r toks
    else (l, toks)
| _ -> (l, toks).
pAddStep : unsafe String -> R -> List (Int, String, a) -> (R, List (Int, String, a)) .
pAddStep nm l r = (rhs, t2) = pMul r; pAddLoop (RC nm [l, rhs]) t2.
pAddStep2 : unsafe String -> R -> List (Int, String, a) -> List (Int, String, a) -> (R, List (Int, String, a)) .
pAddStep2 nm l r toks = (rhs, t2) = pMul r; pAddLoop (RC nm [l, rhs]) t2.

pMul : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pMul toks =
  (l, t1) = pPrim toks;
  pMulLoop l t1.
pMulLoop : unsafe R -> List (Int, String, a) -> (R, List (Int, String, a)) .
pMulLoop l toks = case toks of
  t :: r ->
    if isP t "*" then pMulStep "mul" l r
    else if isP t "/" then pMulStep "div" l r
    else if isP t "%" then pMulStep "mod" l r
    else (l, toks)
| _ -> (l, toks).
pMulStep : unsafe String -> R -> List (Int, String, a) -> (R, List (Int, String, a)) .
pMulStep nm l r = (rhs, t2) = pPrim r; pMulLoop (RC nm [l, rhs]) t2.

# primary: int | var | ( expr ) | atom argterm*  (compound when args follow)
pPrim : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pPrim toks = case toks of
  t :: r -> pPrim2 t r
| _ -> error "unexpected end of input".
pPrim2 : unsafe (Int, String, a) -> List (Int, String, a) -> (R, List (Int, String, a)) .
pPrim2 t r =
  if tkKind t == 1 then (RI (tkNum t), r)
  else if tkKind t == 3 then (RV (tkStr t), r)
  else if isP t "(" then pParen r
  else if tkKind t == 2 then pCompound (tkStr t) r
  else error "unexpected token {tkStr t}".
pParen : unsafe List (Int, String, a) -> (R, List (Int, String, a)) .
pParen r =
  (e, t2) = pExpr r;
  (e, expect t2 ")").

pCompound : unsafe String -> List (Int, String, a) -> (R, List (Int, String, a)) .
pCompound nm toks =
  (args, t2) = pArgs toks;
  if args == [] then (RA nm, t2) else (RC nm args, t2).

# argterms: greedily take atoms/ints/vars/parens until a non-arg token
pArgs : unsafe List (Int, String, a) -> (List R, List (Int, String, a)) .
pArgs toks = case toks of
  t :: r -> pArgs2 t r toks
| _ -> ([], toks).
pArgs2 : unsafe (Int, String, a) -> List (Int, String, a) -> List (Int, String, a) -> (List R, List (Int, String, a)) .
pArgs2 t r toks =
  if tkKind t == 1 then pArgsCons (RI (tkNum t)) r
  else if tkKind t == 3 then pArgsCons (RV (tkStr t)) r
  else if tkKind t == 2 and tkStr t != "is" then pArgsCons (RA (tkStr t)) r
  else if isP t "(" then pArgsParen r
  else ([], toks).
pArgsCons : unsafe R -> List (Int, String, a) -> (List R, List (Int, String, a)) .
pArgsCons a r = (rest, t2) = pArgs r; (a :: rest, t2).
pArgsParen : unsafe List (Int, String, a) -> (List R, List (Int, String, a)) .
pArgsParen r =
  (e, t2) = pParen r;
  (rest, t3) = pArgs t2;
  (e :: rest, t3).

# goals: expr sepBy ','
pGoals : unsafe List (Int, String, a) -> (List R, List (Int, String, a)) .
pGoals toks =
  (g, t1) = pExpr toks;
  if peekP t1 "," then pGoalsMore g t1 else ([g], t1).
pGoalsMore : unsafe R -> List (Int, String, a) -> (List R, List (Int, String, a)) .
pGoalsMore g t1 =
  (rest, t2) = pGoals (expect t1 ",");
  (g :: rest, t2).

# ---------- statements ----------
# Stmt = SClause head body | SQuery goals
Stmt = Type (SClause x y | SQuery x).

pStmt : unsafe List (Int, String, a) -> (Stmt, List (Int, String, a)) .
pStmt toks = case toks of
  [] -> error "expected statement at end of input"
| t :: r -> if isP t ">" then pQuery r else pClause toks.
pQuery : unsafe List (Int, String, a) -> (Stmt, List (Int, String, a)) .
pQuery r =
  (gs, t2) = pGoals r;
  (SQuery gs, expect t2 "?").
pClause : unsafe List (Int, String, a) -> (Stmt, List (Int, String, a)) .
pClause toks =
  (hd, t1) = pExpr toks;
  if peekP t1 "." then (SClause hd [], expect t1 ".") else pRule hd t1.
pRule : unsafe a -> List (Int, String, b) -> (Stmt, List (Int, String, b)) .
pRule hd t1 =
  (body, t2) = pGoals (expect t1 "<-");
  (SClause hd body, expect t2 ".").

pStmts : unsafe List (Int, String, a) -> List Stmt .
pStmts [] = [].
pStmts toks =
  (s, t2) = pStmt toks;
  s :: pStmts t2.

# ---------- R -> PT: intern atoms, number variables ----------
# cv = (varAssoc, nextIdx); variable indices are 0-based; syms threaded
conv : unsafe R -> List (a, Int) -> (List (String, Int), Int) -> (logic.PT, List (a, Int), (List (String, Int), Int)) .
conv r syms cv = case r of
  RI n -> (logic.PI n, syms, cv)
| RV nm -> convVar nm syms cv
| RA nm -> convAtom nm syms cv
| RC nm args -> convC nm args syms cv.

convVar : unsafe String -> a -> (List (String, Int), Int) -> (logic.PT, a, (List (String, Int), Int)) .
convVar nm syms cv =
  (vm, nx) = cv;
  if nm == "_" then (logic.PV nx, syms, (vm, nx + 1))
  else convNamed nm syms vm nx.
convNamed : unsafe a -> b -> List (a, Int) -> Int -> (logic.PT, b, (List (a, Int), Int)) .
convNamed nm syms vm nx =
  case lookupV nm vm of
    Got2 i -> (logic.PV i, syms, (vm, nx))
  | Nope2 -> (logic.PV nx, syms, ((nm, nx) :: vm, nx + 1)).

lookupV : unsafe a -> List (a, b) -> Opt2 .
lookupV _ [] = Nope2.
lookupV k ((k2, v) :: _) | k2 == k = Got2 v.
lookupV k (_ :: r) = lookupV k r.

convAtom : unsafe a -> List (a, Int) -> b -> (logic.PT, List (a, Int), b) .
convAtom nm syms cv =
  (i, syms2) = logic.intern nm syms;
  (logic.PA i, syms2, cv).

convC : unsafe a -> List R -> List (a, Int) -> (List (String, Int), Int) -> (logic.PT, List (a, Int), (List (String, Int), Int)) .
convC nm args syms cv =
  (i, syms2) = logic.intern nm syms;
  (pargs, syms3, cv3) = convList args syms2 cv;
  (logic.PC i pargs, syms3, cv3).

convList : unsafe List R -> List (a, Int) -> (List (String, Int), Int) -> (List logic.PT, List (a, Int), (List (String, Int), Int)) .
convList [] syms cv = ([], syms, cv).
convList (r :: rest) syms cv = clStep r rest syms cv.
clStep : unsafe R -> List R -> List (a, Int) -> (List (String, Int), Int) -> (List logic.PT, List (a, Int), (List (String, Int), Int)) .
clStep r rest syms cv =
  (p, syms2, cv2) = conv r syms cv;
  (ps, syms3, cv3) = convList rest syms2 cv2;
  (p :: ps, syms3, cv3).

# a clause: number vars across head+body; db entry (functor, head, body, nv)
buildClause : unsafe R -> List R -> List (a, Int) -> ((Int, logic.PT, List logic.PT, Int), List (a, Int)) .
buildClause hd body syms =
  (hp, syms2, cv2) = conv hd syms ([], 0);
  (bp, syms3, cv3) = convList body syms2 cv2;
  (vm, nx) = cv3;
  ((logic.functorOf hp, hp, bp, nx), syms3).

# a query: same, but report named vars in first-appearance order
buildQuery : unsafe List R -> List (a, Int) -> (List logic.PT, Int, List (String, Int), List (a, Int)) .
buildQuery gs syms =
  (gp, syms2, cv2) = convList gs syms ([], 0);
  (vm, nx) = cv2;
  (gp, nx, List.rev vm, syms2).

# ---------- top level: source lines -> (db, queries, syms) ----------
# queries: [(goalsPT, nqv, qnames)]
loadProgram : unsafe List String -> (List (Int, logic.PT, List logic.PT, Int), List (List logic.PT, Int, List (String, Int)), List (String, Int)) .
loadProgram lns =
  stmts = pStmts (tokAll lns);
  foldStmts stmts [] [] logic.symsInit.

foldStmts : unsafe List Stmt -> List (Int, logic.PT, List logic.PT, Int) -> List (List logic.PT, Int, List (String, Int)) -> List (a, Int) -> (List (Int, logic.PT, List logic.PT, Int), List (List logic.PT, Int, List (String, Int)), List (a, Int)) .
foldStmts [] db qs syms = (List.rev db, List.rev qs, syms).
foldStmts (s :: r) db qs syms = fsStep s r db qs syms.
fsStep : unsafe Stmt -> List Stmt -> List (Int, logic.PT, List logic.PT, Int) -> List (List logic.PT, Int, List (String, Int)) -> List (a, Int) -> (List (Int, logic.PT, List logic.PT, Int), List (List logic.PT, Int, List (String, Int)), List (a, Int)) .
fsStep s r db qs syms = case s of
  SClause hd body -> fsClause hd body r db qs syms
| SQuery gs -> fsQuery gs r db qs syms.
fsClause : unsafe R -> List R -> List Stmt -> List (Int, logic.PT, List logic.PT, Int) -> List (List logic.PT, Int, List (String, Int)) -> List (a, Int) -> (List (Int, logic.PT, List logic.PT, Int), List (List logic.PT, Int, List (String, Int)), List (a, Int)) .
fsClause hd body r db qs syms =
  (c, syms2) = buildClause hd body syms;
  foldStmts r (c :: db) qs syms2.
fsQuery : unsafe List R -> List Stmt -> List (Int, logic.PT, List logic.PT, Int) -> List (List logic.PT, Int, List (String, Int)) -> List (a, Int) -> (List (Int, logic.PT, List logic.PT, Int), List (List logic.PT, Int, List (String, Int)), List (a, Int)) .
fsQuery gs r db qs syms =
  (gp, nqv, qnames, syms2) = buildQuery gs syms;
  foldStmts r db ((gp, nqv, qnames) :: qs) syms2.
