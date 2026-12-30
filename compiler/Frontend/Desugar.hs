{-# OPTIONS_GHC -O2 #-}
{-# OPTIONS_GHC -Wno-missing-export-lists #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Surface-to-Core lowering, data layout and closure/join lifting.
module Frontend.Desugar (module Frontend.Desugar, builtinCons, fnv32, tidFor, collectCons, collectRawFields, collectFieldStores, collectShapes) where

import Control.Monad ( when, foldM, unless, filterM )
import Control.Monad.State.Strict
    ( gets, modify, MonadState(put, get), State )
import Compiler.DataLayout (FieldStore, builtinCons, fnv32, tidFor, collectCons, collectRawFields, collectFieldStores, collectShapes)
import qualified Compiler.DataLayout as DataLayout
import Frontend.Traverse (isCoveredArm, sourceGroups)
import Core.Syntax ( Prog, Core(..), Name, assumptionText, freeVars )
import Data.List
    ( foldl', isPrefixOf, nub, sort, sortOn )
import Frontend.Syntax
    ( STop(TBind),
      SGuard(..),
      SPat(..),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegExpr, SegStr),
      SExpr(..) )
import qualified Data.Map.Strict as M
    ( keysSet, lookup, toList, union, fromList, traverseWithKey, Map )
import qualified Data.Set as S ( Set, empty, fromList, notMember, union )

data DEnv = DEnv
  { dFresh :: Int,
    dCons :: M.Map Name (Int, Int, Int),
    dShapes :: M.Map [Name] Int,
    dLifted :: [(Name, [Name], Core)],
    -- Private, saturated control-flow joins; ordinary lifted lambdas are
    -- not joins. Later passes may traverse these within the current turn.
    dJoins :: [Name],
    -- constructor -> its fields that hold an integer's bits (empty: every
    -- field holds a value)
    dStores :: M.Map Name [(Int, FieldStore)],
    -- definitions with no parameters, which run at every reference
    -- (compileTopBy fills it); naming one is not a value
    dNullary :: S.Set Name
  }

type D = Control.Monad.State.Strict.State DEnv

fresh :: String -> D Name
fresh pre = do
  s <- get
  put s {dFresh = dFresh s + 1}
  pure (pre ++ "_" ++ show (dFresh s))

-- ---- first-class paths (docs/2026-08-27-PATHS.md) --------------------------------
--
-- A TYPE-ROOTED path literal `@Model.field.sub` is validated here --
-- unconditionally, against the record alias's declared field types --
-- and desugars to an ORDINARY record value
--
--   { get  = fn s -> s.field.sub,
--     set  = fn v s -> {s | field.sub = v},
--     segs = ["field", "sub"] }
--
-- and, when the field's type can go on the wire, its codec and its zero
-- (`enc`, `dec`, `zero`: see `wireable` below).
--
-- at plain type Path s a: no new type-system machinery, all the magic
-- lives in this one rewrite (composition is a normal function, in
-- std/lens).  The parser already turns every `@...` into
-- SApp (SVar "Path") <string> (sol's file-path literal); a literal
-- whose FIRST segment names a declared record alias is a path into
-- that shape and rewrites, everything else passes through untouched
-- (file paths start lowercase or '/', so the split is honest).
--
-- The BARE root `@Model` is the SCHEMA: the flattened list of every
-- leaf that can go on the wire, each entry
--
--   { path = "a.b", tag = "int"|"str"|"bool"|"enum"|"wire",
--     wire   = fn s -> <the leaf through its codec>,
--     unwire = fn w s -> <s with the leaf decoded from w, or Err> }
--
-- -- the string tier for wires, shells and inspectors (std/lens walks
-- it, handing text over as a WStr) and the page's client state
-- (std/view's `locals`).  Nested record aliases are flattened; a leaf
-- with no codec (a function) is typed-tier-only and skipped.
--
-- Runs on the SURFACE tree right after module load (Compile.hs), so
-- collectShapes sees the generated records like any user record and
-- every profile downstream is oblivious.

dExpr :: SExpr -> D Core
dExpr = \case
  SMark _ e -> dExpr e -- positions stop at the Core boundary
  SVar n -> do
    cons <- gets dCons
    pure $ case M.lookup n cons of
      Just (_, _, _) -> CVar n
      Nothing -> CVar n
  SInt i -> pure (CInt i)
  -- the failing arm of an assumption (Precond.assumeAtoms) is a dead arm
  SApp (SVar "error") (SStrI [SegStr "", SegStr t]) -> pure (CErr (assumptionText t))
  SApp a b -> CApp <$> dExpr a <*> dExpr b
  SLam ps e -> CLam ps <$> dExpr e
  SBlock stmts e -> go stmts
    where
      go [] = dExpr e
      go (SBind n ps rhs : rest) = do
        rhs' <- dExpr rhs
        let rhs'' = if null ps then rhs' else CLam ps rhs'
        CLet n rhs'' <$> go rest
      go (SBindPat p rhs : rest) = do
        rhs' <- dExpr rhs
        s <- fresh "bind"
        k <- go rest
        body <- bindIrrefutable (CVar s) p k
        pure (CLet s rhs' body)
      go (SUnit rhs : rest) = do
        rhs' <- dExpr rhs
        u <- fresh "seq"
        CLet u rhs' <$> go rest
  SCase scrut allArms -> do
    let arms = filter (not . isCoveredArm . snd) allArms
    s <- fresh "scrut"
    sc' <- dExpr scrut
    body <-
      compileArms
        (CVar s)
        [(p, Nothing, e) | (p, e) <- arms]
        (CErr ("case: no matching pattern; arms were " ++ show (map fst arms)))
    pure (CLet s sc' body)
  -- Source order (docs/2026-11-26-V1-SEMANTICS.md §4): `a |> f` evaluates
  -- `a` before `f`. As `f a` it ran `f` first. The binding is left out when
  -- either side is already a value, where no order can be seen.
  SBin "|>" a f
    | otherwise -> do
      free <- (||) <$> settled a <*> settled f
      if free then CApp <$> dExpr f <*> dExpr a else do
        a' <- dExpr a
        f' <- dExpr f
        v <- fresh "piped"
        pure (CLet v a' (CApp f' (CVar v)))
  SBin ">>" a b -> do
    a' <- dExpr a
    b' <- dExpr b
    u <- fresh "seq"
    pure (CLet u a' b')
  SBin "|>?" a f -> do
    v <- fresh "ok"
    e <- fresh "err"
    dExpr (SCase a [(PCon "Ok" [PVar v], SApp f (SVar v)), (PCon "Err" [PVar e], SApp (SVar "Err") (SVar e))])
  SBin "and" a b ->
    dExpr (SCase a [(PCon "True" [], b), (PCon "False" [], SVar "False")])
  SBin "or" a b ->
    dExpr (SCase a [(PCon "True" [], SVar "True"), (PCon "False" [], b)])
  SBin "::" a b -> dExpr (SApp (SApp (SVar "Cons") a) b)
  SBin op a b -> do
    a' <- dExpr a
    b' <- dExpr b
    pure (CApp (CApp (CVar op) a') b')
  SUnary "-" a -> dExpr (SBin "-" (SInt 0) a)
  SUnary op a -> CApp (CVar op) <$> dExpr a
  SDelay e -> do
    u <- fresh "delay_u"
    CLam [u] <$> dExpr e
  SForce e -> CApp <$> dExpr e <*> pure (CVar "Unit")
  SProj e path -> do
    e' <- dExpr e
    foldM projField e' path
  -- Source order: the fields of a literal are evaluated as written. The
  -- cell stores them by name, so fields that are not yet values are bound
  -- first, in the written order, when that differs from the stored order.
  SRec written -> do
    ordered <- writtenInStoredOrder written
    (binds, fs) <- if ordered then pure ([], written) else unzip <$> mapM bindField written
    let sorted = sortOn fst fs
        wrap k = foldr (\b r -> maybe r (\(v, x) -> CLet v x r) b) k binds
    tid <- shapeId (map fst sorted)
    -- records carry their FIELD COUNT in var (unused for shapes: one
    -- shape per tid).  The runtime's Vec fix_layout reads it to give
    -- record elements SoA columns by default -- the "no field counts
    -- in headers" limitation, closed where it bit hardest.
    wrap . CMk tid (length sorted) <$> mapM (dExpr . snd) sorted
  -- Source order: the base record, then the new fields as written.
  SUpd m assigns -> do
    m' <- dExpr m
    v <- fresh "rec"
    ordered <- writtenInStoredOrder assigns
    (binds, bound) <- if ordered then pure ([], assigns) else unzip <$> mapM bindField assigns
    body <- updateRecord (CVar v) bound
    pure (CLet v m' (foldr (\b k -> maybe k (\(n, x) -> CLet n x k) b) body binds))
  STup es -> do
    -- a tuple of any width is a real constructor cell (tupCon)
    con <- tupCon (length es)
    (tid, var, _) <- conInfo con
    CMk tid var <$> mapM dExpr es
  SList es -> dExpr (foldr (\x acc -> SApp (SApp (SVar "Cons") x) acc) (SVar "Nil") es)
  SStrI segs -> do
    parts <- mapM segCore segs
    pure $ case parts of
      [] -> CStr ""
      (p : ps) -> foldl' (\acc x -> CApp (CApp (CVar "String.cat") acc) x) p ps
    where
      segCore (SegStr s) = pure (CStr s)
      segCore (SegExpr e) = CApp (CVar "str") <$> dExpr e

-- A tuple is as wide as it is written.  Tup2..Tup8 keep their small typeids
-- (runtime/fpr.h); a wider one is typeid tupWideBase + n, a range of its own
-- between the record shapes and the unit types, which the runtime reads the
-- arity back out of (render, Vec columns).  It used to stop at 8.
tupCon :: Int -> D String
tupCon n
  | n >= 2 = pure ("Tup" ++ show n)
  | otherwise = error ("tuple of " ++ show n ++ " elements")

wideTup :: Name -> Maybe (Int, Int, Int)
wideTup=DataLayout.wideTup

conInfo :: Name -> D (Int, Int, Int)
conInfo c = do
  cons <- gets dCons
  case M.lookup c cons of
    Just i -> pure i
    Nothing | Just i <- wideTup c -> pure i
    Nothing -> error ("unknown constructor: " ++ c)

shapeId :: [Name] -> D Int
shapeId fs = do
  shapes <- gets dShapes
  case M.lookup (sort fs) shapes of
    Just i -> pure i
    Nothing -> error ("unknown record shape: " ++ show fs)

projField :: Core -> Name -> D Core
projField scrut f = do
  shapes <- gets dShapes
  let cands = [(tid, idx, length fs) | (fs, tid) <- M.toList shapes, f `elem` fs, let idx = length (takeWhile (/= f) (sort fs))]
  case cands of
    [] -> pure (CErr ("no record shape has field ." ++ f))
    [(_, idx, _)] -> pure (CProj idx scrut)
    many' -> do
      v <- fresh "r"
      let chain = foldr (\(tid, idx, ar) rest -> CIf (CTagEq tid ar (CVar v)) (CProj idx (CVar v)) rest) (CErr ("no shape with field ." ++ f ++ " matched")) many'
      pure (CLet v scrut chain)

-- An expression that is already a value: evaluating it runs nothing, so
-- its place in the order cannot be seen. A name is one unless it names a
-- definition with no parameters, which runs where it is named.
settled :: SExpr -> D Bool
settled e = case e of
  SMark _ x -> settled x
  SVar n -> gets (S.notMember n . dNullary)
  SInt _ -> pure True
  SLam _ _ -> pure True
  _ -> pure False

-- Do the fields that still have to be evaluated stand in the order the
-- cell stores them (by name)? Then the stored order is the written one.
writtenInStoredOrder :: (Ord k) => [(k, SExpr)] -> D Bool
writtenInStoredOrder fs = do
  pending <- filterM (fmap not . settled . snd) fs
  pure (map fst pending == sort (map fst pending))

-- A field's expression bound to a fresh name, unless it is already a value.
bindField :: (k, SExpr) -> D (Maybe (Name, Core), (k, SExpr))
bindField (k, e) = do
  free <- settled e
  if free then pure (Nothing, (k, e)) else do
    v <- fresh "field"
    x <- dExpr e
    pure (Just (v, x), (k, SVar v))

updateRecord :: Core -> [([Name], SExpr)] -> D Core
updateRecord scrut assigns = do
  shapes <- gets dShapes
  let roots = nub [r | (r : _, _) <- assigns]
      cands = [(fs, tid) | (fs, tid) <- M.toList shapes, all (`elem` fs) roots]
  when (null cands) $ error ("no record shape has fields " ++ show roots)
  arms <- mapM rebuild cands
  pure $ case arms of
    [(_, _, body)] -> body
    _ ->
      foldr
        (\(tid, ar, body) rest -> CIf (CTagEq tid ar scrut) body rest)
        (CErr "record update: no shape matched")
        arms
  where
    rebuild (fs, tid) = do
      let sorted = sort fs
      fields <- mapM (fieldValue tid) (zip [0 ..] sorted)
      pure (tid, length fs, CMk tid (length fs) fields)
      where
        fieldValue _ (idx, f) =
          case [(path, e) | (path@(r : _), e) <- assigns, r == f] of
            [] -> pure (CProj idx scrut)
            [([_], e)] -> dExpr e
            deeper -> do
              let subAssigns = [(drop 1 p, e) | (p, e) <- deeper]
              updateRecord (CProj idx scrut) subAssigns

compileArms :: Core -> [(SPat, Maybe SExpr, SExpr)] -> Core -> D Core
compileArms scrut arms fallback = go True arms
  where
    go _ [] = pure fallback
    go first ((p, g, body) : rest) = do
      nxt0 <- go False rest
      -- A nested pattern has several failure edges. Copying the remaining
      -- arms into each edge grows the Core tree exponentially. Bind one
      -- delayed continuation OUTSIDE the pattern's binders; lambda lifting
      -- captures the enclosing locals, including names shadowed by this arm.
      -- The dummy argument keeps a capture-free fallback delayed too (a
      -- zero-arity lifted binding would be evaluated eagerly). liftProg
      -- recognizes these private binders and emits saturated direct calls.
      let build nxt = do
            body' <- dExpr body
            inner <- case g of
              Nothing -> pure body'
              Just ge -> do
                ge' <- dExpr ge
                pure (CIf ge' body' nxt)
            -- Omit the final head test only when earlier arms cover every
            -- other constructor. Single-constructor types retain the test.
            certain <- if null rest && not first && null [() | (_, Just _, _) <- arms] then coveredHead p else pure False
            if certain
              then case p of
                PCon c ps -> do
                  raw <- gets (maybe [] id . M.lookup c . dStores)
                  matchFieldsRaw raw scrut ps inner nxt
                PTup ps -> matchFields scrut ps inner nxt
                _ -> matchPat scrut p inner nxt
              else matchPat scrut p inner nxt
      case nxt0 of
        CErr _ -> build nxt0
        _ | patternTests p + maybe 0 (const 1) g > 1 -> do
          jn <- fresh "$case_fb"
          unit <- fresh "$case_unit"
          matched <- build (CApp (CVar jn) (CInt 0))
          pure (CLet jn (CLam [unit] nxt0) matched)
        _ -> build nxt0
    -- every other constructor of p's type heads an earlier arm whose
    -- sub-patterns cannot fail
    coveredHead :: SPat -> D Bool
    coveredHead p = do
      cons <- gets dCons
      let irrefutable = \case
            PVar _ -> True
            PWild -> True
            PSig _ _ -> True
            PRec _ -> True
            _ -> False
          headName = \case
            PCon c ps | all irrefutable ps -> Just c
            _ -> Nothing
          earlier = [c | (q, _, _) <- init arms, Just c <- [headName q]]
      case p of
        PCon c _ | Just (tid, _, _) <- M.lookup c cons ->
          pure (and [c' `elem` earlier | (c', (t, _, _)) <- M.toList cons, t == tid, c' /= c])
        _ -> pure False

-- Number of refutable tests that can enter a pattern's failure continuation.
patternTests :: SPat -> Int
patternTests = \case
  PWild -> 0; PVar _ -> 0; PRec _ -> 0; PSig _ _ -> 0
  PInt _ -> 1; PStr _ -> 1
  PCon _ ps -> 1 + sum (map patternTests ps)
  PTup ps -> 1 + sum (map patternTests ps)

matchPat :: Core -> SPat -> Core -> Core -> D Core
matchPat scrut p ok fail' = case p of
  PWild -> pure ok
  PVar x -> pure (CLet x scrut ok)
  PSig x _ -> pure (CLet x scrut ok) -- erased by erasePSig; PVar behavior if one survives
  PInt n -> pure (CIf (CApp (CApp (CVar "==") scrut) (CInt n)) ok fail')
  PStr s -> pure (CIf (CApp (CApp (CVar "==") scrut) (CStr s)) ok fail')
  PCon c ps -> do
    (tid, var, ar) <- conInfo c
    unless (length ps == ar) $ error ("constructor " ++ c ++ " arity mismatch in pattern")
    raw <- gets (maybe [] id . M.lookup c . dStores)
    inner <- matchFieldsRaw raw scrut ps ok fail'
    pure (CIf (CTagEq tid var scrut) inner fail')
  PTup ps -> do
    con <- tupCon (length ps)
    (tid, var, _) <- conInfo con
    inner <- matchFields scrut ps ok fail'
    pure (CIf (CTagEq tid var scrut) inner fail')
  PRec fs -> do
    let bind [] = pure ok
        bind (f : rest) = do
          proj <- projField scrut f
          CLet f proj <$> bind rest
    bind fs

-- A block `pattern = e;`: the checker refuses a refutable one (Infer,
-- refutableBinding), so fields bind with no tag test and no failure path.
bindIrrefutable :: Core -> SPat -> Core -> D Core
bindIrrefutable scrut p ok = case p of
  PCon c ps -> do
    (_, _, ar) <- conInfo c
    unless (length ps == ar) $ error ("constructor " ++ c ++ " arity mismatch in pattern")
    raw <- gets (maybe [] id . M.lookup c . dStores)
    fieldsIrr raw ps
  PTup ps -> fieldsIrr [] ps
  PInt _ -> refutable
  PStr _ -> refutable
  _ -> matchPat scrut p ok refutable  -- binders and records never test
  where
    refutable = error ("internal: a refutable block let reached Desugar (the checker refuses it): " ++ show p)
    fieldsIrr raw ps = go (zip [0 ..] ps)
      where
        go [] = pure ok
        go ((i, q) : rest) = do
          inner <- go rest
          let field = maybe id DataLayout.loadField (lookup i raw) (CProj i scrut)
          bindIrrefutable field q inner

matchFields :: Core -> [SPat] -> Core -> Core -> D Core
matchFields = matchFieldsRaw []

-- a field in `raw` holds an integer's bits; its pattern sees the value
matchFieldsRaw :: [(Int, FieldStore)] -> Core -> [SPat] -> Core -> Core -> D Core
matchFieldsRaw raw scrut ps ok fail' = go (zip [0 ..] ps)
  where
    go [] = pure ok
    go ((i, p) : rest) = do
      inner <- go rest
      let field = maybe id DataLayout.loadField (lookup i raw) (CProj i scrut)
      matchPat field p inner fail'

compileTop :: [STop] -> D Prog
compileTop = compileTopBy compileGroup

-- A stage may supply a checked group lowerer while retaining the same
-- constructor stubs, source grouping and fresh-name order.
compileTopBy :: ((Name, [([SPat], [SGuard], SExpr)]) -> D (Name, ([Name], Core))) -> [STop] -> D Prog
compileTopBy lowerGroup tops = do
  modify (\s -> s {dNullary = S.fromList [n | (n, clauses) <- groupClauses tops, any (\(ps, _, _) -> null ps) clauses]})
  conGlobals <- constructorStubs
  binds <- mapM lowerGroup (groupClauses tops)
  pure (M.union (M.fromList binds) conGlobals)

constructorStubs :: D Prog
constructorStubs = do
  cons <- gets dCons
  raw <- gets dStores
  pure (DataLayout.constructorStubs cons raw mempty)

-- EVERY clause of a name, in source order, wherever it sits. Inference reads
-- a function that way too; contiguous grouping silently discarded clauses.
groupClauses :: [STop] -> [(Name,[([SPat],[SGuard],SExpr)])]
groupClauses=sourceGroups

compileGroup :: (Name, [([SPat], [SGuard], SExpr)]) -> D (Name, ([Name], Core))
compileGroup (n, clauses@((ps0, _, _) : _)) = do
  let arity = length ps0
  args <- mapM (\i -> fresh ("a" ++ show i)) [1 .. arity]
  body <- goClauses args clauses
  pure (n, (args, body))
  where
    goClauses _ [] = pure (CErr ("no matching clause for " ++ n))
    goClauses args ((ps, g, b) : rest) = do
      nxt0 <- goClauses args rest
      -- JOIN POINT: matchPat inlines the fail continuation at EVERY
      -- test site, so a clause with t tests duplicates the whole
      -- remaining-clauses tree t times — exponential in the worst
      -- case. When a clause can fail from more than one place, bind
      -- the rest ONCE as a lifted top-level function and fail into a
      -- saturated call to it: in tail position that is a TCO'd jump
      -- (zero stack), it passes the function-entry fuel safepoint
      -- (uniform accounting: one unit per clause fallen through), and
      -- code size goes linear in the number of clauses.
      nxt <- case sum (map patternTests ps) + length g of
        t | t > 1, not (trivial nxt0) -> do
          jn <- fresh (n ++ "_fb")
          modify (\s -> s {dLifted = (jn, args, nxt0) : dLifted s, dJoins = jn : dJoins s})
          pure (foldl' CApp (CVar jn) (map CVar args))
        _ -> pure nxt0
      b' <- dExpr b
      inner <- foldGuards g b' nxt
      matchMany (zip (map CVar args) ps) inner nxt
    -- guards run left to right; a pattern guard binds its pattern for
    -- the guards to its right and for the body, and falls through to
    -- the next clause on a non-match, exactly like a pattern test
    foldGuards [] ok _ = pure ok
    foldGuards (gd : rest) ok nxt = do
      inner <- foldGuards rest ok nxt
      case gd of
        GBool ge -> do ge' <- dExpr ge; pure (CIf ge' inner nxt)
        GPat p ge -> do
          ge' <- dExpr ge
          sv <- fresh "gp"
          m <- matchPat (CVar sv) p inner nxt
          pure (CLet sv ge' m)
    trivial (CErr _) = True
    trivial _ = False
    matchMany [] ok _ = pure ok
    matchMany ((s, p) : rest) ok fail' = do
      inner <- matchMany rest ok fail'
      matchPat s p inner fail'
compileGroup (n, []) = error ("empty clause group: " ++ n)

--------------------------------------------------------------------------------
-- Lambda lifting
--------------------------------------------------------------------------------

-- `outside`: the names that mean something without being in the program
liftProg :: S.Set Name -> Prog -> D Prog
liftProg outside prog = do
  -- clause-fallthrough JOIN functions were registered in dLifted during
  -- compileTop; they are globals-to-be, so lifting must not treat a
  -- reference to one as a lambda capture
  joins0 <- gets (map (\(jn, _, _) -> jn) . dLifted)
  let globalNames = M.keysSet prog `S.union` S.fromList joins0
  lifted <- M.traverseWithKey (\_ (ps, b) -> (ps,) <$> liftC globalNames ps b) prog
  extra <- gets dLifted
  modify (\s -> s {dLifted = []})
  extra' <-
    mapM
      ( \(n, ps, b) -> do
          b' <- liftC globalNames ps b
          pure (n, (ps, b'))
      )
      extra
  pure (M.union lifted (M.fromList extra'))
  where
    liftC globals bound = go (foldr (:) [] bound)
      where
        go env = \case
          -- Case failure continuations never escape as values. Lower them
          -- directly, rather than allocating a PAP and applying it: native
          -- tail calls must stay saturated calls, including through a case.
          CLet jn (CLam ps fallback) body | "$case_fb_" `isPrefixOf` jn -> do
            fallback' <- go (ps ++ env) fallback
            let capture = nub [v | v <- freeVars fallback', v `notElem` ps, v `elem` env]
            -- Snapshot captures outside the pattern binders. A failed arm
            -- may have bound the same spelling before its last test failed.
            saved <- mapM (const (fresh "$case_capture")) capture
            nm <- fresh "case_join"
            modify (\s -> s {dLifted = (nm, capture ++ ps, fallback') : dLifted s, dJoins = nm : dJoins s})
            let target = foldl' CApp (CVar nm) (map CVar saved)
            body' <- go (saved ++ env) (replaceName jn target body)
            pure (foldr (\(v, snapshot) b -> CLet snapshot (CVar v) b) body' (zip capture saved))
          CLam ps body -> do
            body' <- go (ps ++ env) body
            -- A LEXICAL BINDER WINS over a global of the same name.
            -- Testing globals/prims first dropped such a name from the
            -- capture set, so the lifted body resolved it to the global
            -- instead of the enclosing parameter -- silently, with a
            -- wrong value (`wrap tag x = (fn y -> "{tag}-{y}") x` printed
            -- the global `tag` function). Membership in `env` already
            -- means "bound out here", which is exactly what to capture;
            -- anything not in `env` is a global or prim reference and is
            -- filtered out by that same test.
            let capture = nub [v | v <- freeVars body', v `notElem` ps, v `elem` (env :: [Name])]
            nm <- fresh "lifted"
            modify (\s -> s {dLifted = (nm, capture ++ ps, body') : dLifted s})
            pure (foldl' CApp (CVar nm) (map CVar capture))
          CApp a b -> CApp <$> go env a <*> go env b
          -- A local function is in scope in its own body (the source rule is
          -- Traverse.bindingScope): there its name is the lifted function,
          -- given its captures again. They arrive under fresh names, because
          -- the body may bind their own before it calls itself.
          CLet x (CLam ps body) rest | x `notElem` ps, x `elem` freeVars body -> do
            body' <- go (ps ++ x : env) body
            let capture = nub [v | v <- freeVars body', v /= x, v `notElem` ps, v `elem` env]
            saved <- mapM (const (fresh "$rec_capture")) capture
            nm <- fresh "lifted"
            let given = foldl' CApp (CVar nm) . map CVar
                inner = foldr (\(v, s) -> replaceName v (CVar s)) (replaceName x (given saved) body') (zip capture saved)
            modify (\s -> s {dLifted = (nm, saved ++ ps, inner) : dLifted s})
            CLet x (given capture) <$> go (x : env) rest
          -- A value's own name in its right side is the binding itself only
          -- when nothing else has it, and then in the functions it can select.
          CLet x a b | x `notElem` env, x `S.notMember` globals, x `S.notMember` outside, x `elem` freeVars a ->
            CLet x <$> go env (selfSelected x a) <*> go (x : env) b
          CLet x a b -> CLet x <$> go env a <*> go (x : env) b
          CIf c t e -> CIf <$> go env c <*> go env t <*> go env e
          CMk t v fs -> CMk t v <$> mapM (go env) fs
          CTagEq t v e -> CTagEq t v <$> go env e
          CProj i e -> CProj i <$> go env e
          other -> pure other

-- Name each function a right side can select after its binding
-- (`go = if up then (fn n -> go (n + 1)) else (fn n -> n)`), so that it is
-- lifted as a local function of that name. The typed lowering's
-- Frontend.Desugar.Typed.tieInitializer does this for checked programs.
selfSelected :: Name -> Core -> Core
selfSelected x = go
  where
    go = \case
      f@(CLam _ _) -> CLet x f (CVar x)
      CIf c t e -> CIf c (go t) (go e)
      CLet jn (CLam ps fallback) body | "$case_fb_" `isPrefixOf` jn -> CLet jn (CLam ps (go fallback)) (go body)
      CLet y a b | y /= x -> CLet y a (go b)
      e -> e

-- Substitute for one binder: a private continuation, or a local function and
-- its captures. The names in the replacement are fresh, so nothing in the
-- source can shadow them.
replaceName :: Name -> Core -> Core -> Core
replaceName name target = go
  where
    go = \case
      CVar n | n == name -> target
      CApp f x -> CApp (go f) (go x)
      CLam ps b -> CLam ps (if name `elem` ps then b else go b)
      CLet n a b -> CLet n (go a) (if n == name then b else go b)
      CIf c t e -> CIf (go c) (go t) (go e)
      CMk t v fs -> CMk t v (map go fs)
      CTagEq t v e -> CTagEq t v (go e)
      CProj i e -> CProj i (go e)
      e -> e


liftFix :: Prog -> D Prog
liftFix = liftFixWith S.empty

liftFixWith :: S.Set Name -> Prog -> D Prog
liftFixWith outside p = do
  -- NOTE dLifted is NOT cleared here: compileTop registers clause-
  -- fallthrough join functions in it, and clearing before the first
  -- liftProg round would silently drop them (their call sites then
  -- resolve as fpr_g_ closure loads of a symbol that never exists).
  -- liftProg consumes-and-clears instead, which keeps the fixpoint
  -- rounds from re-adding old entries.
  p' <- liftProg outside p
  -- Lifting an existing clause join can enqueue more functions even when
  -- every lambda in p' has disappeared. Drain that work before finishing.
  pending <- gets dLifted
  if not (null pending) || any (hasLam . snd . snd) (M.toList p') then liftFixWith outside p' else pure p'
  where
    hasLam = \case
      CLam _ _ -> True
      CApp a b -> hasLam a || hasLam b
      CLet _ a b -> hasLam a || hasLam b
      CIf c t e -> hasLam c || hasLam t || hasLam e
      CMk _ _ fs -> any hasLam fs
      CTagEq _ _ e -> hasLam e
      CProj _ e -> hasLam e
      _ -> False

