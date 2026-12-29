{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}

-- Infer.Unify — unification, scheme instantiation/generalization, declared-signature checks,
-- and surface annotation lowering.
module Infer.Unify
  ( freshT,
    freshR,
    report,
    reportCode, reportFact, unifyApplication, unifyDeclared, Call (..),
    warnCode,
    reportIn,
    unify,
    instantiate,
    snapshotScheme,
    checkDeclared,
    ftv,
    generalize,
    closedScheme,
    tyToTypeA,
    consEnv,
    sigAnnEnv,
  )
where

import Control.DeepSeq (force)
import Control.Monad (foldM, forM, when, zipWithM_)
import Control.Monad.State.Strict
import qualified Data.IntMap.Strict as IM
import Data.List (foldl', isInfixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Core.Syntax (Name)
import qualified Diagnostic.Syntax as Diag
import Diagnostic.Suggest (closest, didYouMean, listed)
import Frontend.Syntax
import Type.Syntax
import Infer.State
import Infer.Pretty

-- ---- inference monad --------------------------------------------------------

freshT :: I Type
freshT = do s <- get; put s {iFresh = iFresh s + 1}; pure (TV (iFresh s))

freshR :: I Row
freshR = do s <- get; put s {iFresh = iFresh s + 1}; pure (RV (iFresh s))

report :: String -> I ()
report = reportCode Diag.InferenceError
reportCode :: Diag.DiagnosticCode -> String -> I ()
reportCode code = reportFact code Nothing
reportFact :: Diag.DiagnosticCode -> Maybe Diag.DiagnosticFact -> String -> I ()
reportFact code fact message = modify (\s ->
  let d=(Diag.diagnostic code (iHere s) message) {Diag.diagnosticFact=fact}
      located=maybe d (\owner -> Diag.inDefinition owner d) (iCurrentOwner s)
  in s {iErrs=iErrs s++[located]})
-- a warning at the current point: shown with the build, never fatal
warnCode :: Diag.DiagnosticCode -> String -> I ()
warnCode code message = modify (\s ->
  let d=(Diag.diagnostic code (iHere s) message) {Diag.diagnosticSeverity=Diag.Warning}
      located=maybe d (\owner -> Diag.inDefinition owner d) (iCurrentOwner s)
  in if located `elem` iWarns s then s else s {iWarns=iWarns s++[located]})
reportIn :: Name -> Diag.DiagnosticCode -> String -> I ()
reportIn owner code message = do
  before<-gets (length . iErrs)
  reportCode code message
  modify (\s -> let (old,new)=splitAt before (iErrs s)
                 in s {iErrs=old++map (Diag.inDefinition owner) new})


-- ---- unification ------------------------------------------------------------

occursT :: Int -> Type -> Bool
occursT v = \case
  TV v' -> v == v'
  TAp a b -> occursT v a || occursT v b
  TFn a b -> occursT v a || occursT v b
  TRec r -> occursTR v r
  TTupT ts -> any (occursT v) ts
  TLayout t -> occursT v t
  _ -> False

occursTR :: Int -> Row -> Bool
occursTR v = \case
  RExt _ t r -> occursT v t || occursTR v r
  _ -> False

rowTail :: Row -> Maybe Int
rowTail = \case
  RV v -> Just v
  RNil -> Nothing
  RExt _ _ r -> rowTail r

unify :: String -> Type -> Type -> I ()
unify = unifyWith Diag.ConflictingTypes

-- In an application the callee supplies the expected parameter type.
-- Keep ordinary unification symmetric for other constraints.
-- Intent: one call site as the argument and arity messages need it. `callHere`
-- counts the arguments up to and including the one being checked; `callTotal`
-- counts every argument the whole written call gives.
data Call = Call {callContext :: String, callHead :: Maybe Name, callHere :: Int, callTotal :: Int, callSelf :: Bool}

unifyApplication :: Call -> Type -> Type -> Type -> I ()
unifyApplication call tf tx result = do
  callee <- zonk tf
  case callee of
    TFn param ret -> do
      let target = maybe "this call" (\n -> "`" ++ n ++ "`") (callHead call)
      whole param tx (unify ctx param tx) $ \expected found ->
        ( Diag.ArgumentMismatch ctx expected found,
          "I expected `" ++ expected ++ "` for argument " ++ show (callHere call) ++ " of " ++ target
            ++ ", but it has type `" ++ found ++ "`." )
      unify ctx ret result
    TV v | callSelf call, Just name <- callHead call -> do
      arg <- zonk tx
      if occursT v arg
        then report ("I can't infer a type for `" ++ name ++ "`. Passing `" ++ name
                     ++ "` to itself would require its type to contain itself.")
        else unify ctx tf (TFn tx result)
    TV _ -> unify ctx tf (TFn tx result)
    -- A known type that is not a function can never unify with one. Say what
    -- is wrong with the call, where the general message would print two types
    -- ("Int and Int -> r22") that the reader has to decode (audit of
    -- 29 December 2026, item 3).
    _ -> do
      shown <- prettyT callee
      let named = fmap (\n -> "`" ++ n ++ "`") (callHead call)
          takes = callHere call - 1
          count n = show n ++ (if n == 1 then " argument" else " arguments")
      if takes == 0
        then reportFact Diag.TypeMismatch (Just (Diag.NotAFunction ctx shown))
               ("I can't call " ++ fromMaybe "this expression" named ++ ": its type is `" ++ shown ++ "`, which is not a function.")
        else reportFact Diag.TypeMismatch (Just (Diag.ArgumentCount ctx takes (callTotal call)))
               (fromMaybe "This expression" named ++ " takes " ++ count takes ++ ", but this call gives it " ++ show (callTotal call) ++ ".")
  where ctx = callContext call

-- A definition against its signature.
unifyDeclared :: Name -> Type -> Type -> I ()
unifyDeclared n declared found =
  whole declared found (unify ("declared type of " ++ n) declared found) $ \says has ->
    ( Diag.DeclaredMismatch n says has,
      "The signature of `" ++ n ++ "` says `" ++ says ++ "`, but its definition has type `" ++ has ++ "`." )

-- Intent: a mismatch that has a direction (an argument against a parameter, a
-- definition against its signature) is said once, with both whole types and
-- which is which. Plain unification reports the two leaves where it stopped
-- ("The types String and Int do not match") and cannot say which side was
-- promised. So: unify, and when that added nothing but conflicts, put one
-- message in their place. Other reports (an infinite type, a record field)
-- stay as they are. The two types share one naming of their variables.
whole :: Type -> Type -> I () -> (String -> String -> (Diag.DiagnosticFact, String)) -> I ()
whole expected found act say = do
  before <- gets (length . iErrs)
  act
  errs <- gets iErrs
  let (old, new) = splitAt before errs
      conflict d = case Diag.diagnosticFact d of
        Just Diag.ConflictingTypes {} -> True
        _ -> False
  when (not (null new) && all conflict new) $ do
    shown <- prettyTogether [expected, found]
    modify (\s -> s {iErrs = old})
    case shown of
      [a, b] -> let (fact, message) = say a b in reportFact Diag.TypeMismatch (Just fact) message
      _ -> pure ()

unifyWith :: (String -> String -> String -> Diag.DiagnosticFact) -> String -> Type -> Type -> I ()
unifyWith fact ctx a0 b0 = do
  a <- zonk a0
  b <- zonk b0
  case (a, b) of
    (TV v, t) -> bindT v t
    (t, TV v) -> bindT v t
    (TC x, TC y) | x == y -> pure ()
    (TAp f x, TAp g y) -> unify ctx f g >> unify ctx x y
    (TFn x r, TFn y s) -> unify ctx x y >> unify ctx r s
    (TTupT xs, TTupT ys) | length xs == length ys -> zipWithM_ (unify ctx) xs ys
    (TRec r1, TRec r2) -> unifyRow ctx r1 r2
    (TLayout a, TLayout b) -> unify ctx a b
    _ -> do
      pa <- prettyT a
      pb <- prettyT b
      let detail = fact ctx pa pb
          message = "The types " ++ pa ++ " and " ++ pb ++ " do not match." ++ joining
          -- `"count: " + n` is the common way to arrive here from another
          -- language, and nothing in the mismatch says how text is built
          -- (reader study, 25 December 2026).
          joining
            | ctx == "(+)", "String" `elem` [pa, pb] =
                " (+) adds numbers. To put a value into text, write it in braces inside the string: \"count: {n}\"."
            | otherwise = ""
      reportFact Diag.TypeMismatch (Just detail) ("Type mismatch in " ++ ctx ++ ". " ++ message)
  where
    bindT v t
      | t == TV v = pure ()
      | occursT v t = report (ctx ++ ": occurs check (infinite type)")
      | otherwise = modify (\s -> s {iSub = IM.insert v t (iSub s)})

-- Leijen-style row unification: to unify (l : τ | r1) with row2, rewrite
-- row2 to expose l (inserting through its tail var if open), then unify
-- τ with the exposed type and the remainders with each other.
--
-- A missing field is reported against the fields the record had when the two
-- rows met: by the time the walk finds the field missing it has consumed
-- them, and "has no field `nme`" without "it has `name`" leaves the reader
-- to find the record. Both rows' fields are noted on entry for that.
unifyRow :: String -> Row -> Row -> I ()
unifyRow ctx r1z r2z = do
  r1 <- zonkR r1z
  r2 <- zonkR r2z
  unifyRowIn (labels r1) (labels r2) ctx r1 r2
  where
    labels = \case
      RExt l _ r -> l : labels r
      _ -> []

-- `l` is asked of a record whose fields are `has`. A projection is the
-- program asking for the field by name, so a near name is offered as what
-- was meant; elsewhere either side may be the misspelt one, so it is only
-- pointed out.
missingField :: String -> Name -> [Name] -> String
missingField ctx l has =
  "The record here has no field `" ++ l ++ "`" ++ fields ++ hint
  where
    fields = case has of
      [] -> ": it has no fields."
      [_] -> ": its only field is " ++ listed has ++ "."
      _ -> ": its fields are " ++ listed has ++ "."
    hint = case closest l has of
      Just x | take 10 ctx == "projection" -> didYouMean (Just x)
             | otherwise -> " `" ++ x ++ "` is spelled almost the same."
      Nothing -> ""

unifyRowIn :: [Name] -> [Name] -> String -> Row -> Row -> I ()
unifyRowIn has1 has2 ctx r1z r2z = do
  r1 <- zonkR r1z
  r2 <- zonkR r2z
  case (r1, r2) of
    (RV v, r) -> bindR v r
    (r, RV v) -> bindR v r
    (RNil, RNil) -> pure ()
    (RExt l t rest, r) -> walk l t rest r id
    (RNil, RExt l _ _) -> report (missingField ctx l has1)
  where
    again = unifyRowIn has1 has2 ctx
    -- find l among r's EXPLICIT labels first; only if absent and r ends
    -- in a tail var do we instantiate the tail — and only THEN does a
    -- shared tail between the two rows mean an infinite row (Leijen)
    walk l t rest r acc = case r of
      RExt l' t' r'
        | l == l' -> unify ctx t t' >> again rest (acc r')
        | otherwise -> walk l t rest r' (acc . RExt l' t')
      RV v
        | rowTail rest == Just v -> report (ctx ++ ": recursive row (field " ++ l ++ ")")
        | otherwise -> do
            a <- freshT
            tl <- freshR
            modify (\s -> s {iRSub = IM.insert v (RExt l a tl) (iRSub s)})
            unify ctx t a
            again rest (acc tl)
      RNil -> report (missingField ctx l has2)
    bindR v r
      | r == RV v = pure ()
      | occursR v r = report (ctx ++ ": occurs check (recursive row)")
      | otherwise = modify (\s -> s {iRSub = IM.insert v r (iRSub s)})
    occursR v = \case
      RV v' -> v == v'
      RExt _ _ r -> occursR v r
      RNil -> False

-- ---- schemes ----------------------------------------------------------------

instantiate :: Scheme -> I Type
instantiate sc = do
  Forall _ _ t <- freshenScheme sc
  pure t

-- One simultaneous substitution. Free variables and replacement terms
-- are left alone, even when the new IDs overlap the old namespace.
substituteTypeVars :: IM.IntMap Type -> IM.IntMap Row -> Type -> Type
substituteTypeVars tm rm = goT
  where
    goT = \case
      TV v -> fromMaybe (TV v) (IM.lookup v tm)
      TAp a b -> TAp (goT a) (goT b)
      TFn a b -> TFn (goT a) (goT b)
      TRec r -> TRec (goR r)
      TTupT ts -> TTupT (map goT ts)
      TLayout t -> TLayout (goT t)
      o -> o
    goR = \case
      RV v -> fromMaybe (RV v) (IM.lookup v rm)
      RExt lb ty r -> RExt lb (goT ty) (goR r)
      RNil -> RNil

-- Also used in an isolated state when snapshotting evidence: quantified
-- variables must be renamed away from the solver's metavariable namespace.
freshenScheme :: Scheme -> I Scheme
freshenScheme (Forall tvs rvs t) = do
  tm <- IM.fromList <$> mapM (\v -> (,) v <$> freshT) tvs
  rm <- IM.fromList <$> mapM (\v -> (,) v <$> freshR) rvs
  pure (Forall [v | TV v <- IM.elems tm] [v | RV v <- IM.elems rm] (substituteTypeVars tm rm t))

-- Snapshot free metavariables with the final solution while preserving
-- quantifiers. The temporary fresh supply cannot change the checking run's
-- counters, schemes, diagnostics or elaboration-site numbering.
snapshotScheme :: Scheme -> I Scheme
snapshotScheme sc = do
  st <- get
  let detached = force (evalState (do
        Forall vs rs t <- freshenScheme sc
        Forall vs rs <$> zonk t) st)
  detached `seq` pure detached

-- ---- declared signatures are a promise, and it is now checked -------------
--
-- `instantiate` gives a scheme's variables fresh METAvariables, which is
-- right at a call site: the caller chooses.  It is wrong for checking a
-- DEFINITION against its own signature, because a metavariable is happy to
-- become whatever the body needs.  `f : a -> a.` with `f x = x + 1.` bound
-- that fresh `a` to Int, reported nothing, and then kept the declared
-- scheme -- so every caller was typed against a promise the body does not
-- keep.
--
-- A rigid constant is the choice the definition is NOT allowed to make.
-- Unifying it with Int simply fails, which is exactly the lie we want to
-- catch.  Row variables stay ordinary fresh rows: there is no rigid ROW in
-- this representation, so a row-polymorphic signature is still unchecked
-- for generality (it can only miss a lie, never invent one).
freshSk :: I Type
freshSk = do s <- get; put s {iFresh = iFresh s + 1}; pure (TC ("#sk" ++ show (iFresh s)))

skolemize :: Scheme -> I Type
skolemize (Forall tvs rvs t) = do
  tm <- IM.fromList <$> mapM (\v -> (,) v <$> freshSk) tvs
  rm <- IM.fromList <$> mapM (\v -> (,) v <$> freshR) rvs
  pure (substituteTypeVars tm rm t)

-- Does the definition keep the signature's promise?  Run the match again
-- against rigid constants and say so when it does not.  The probe is
-- ROLLED BACK -- substitutions and errors both -- so inference proceeds
-- exactly as it did before this check existed and the check can only ever
-- ADD a diagnostic, never change a type.  (iFresh deliberately keeps
-- advancing: reusing variable numbers would alias live metavariables.)
checkDeclared :: Name -> Scheme -> Type -> I ()
checkDeclared n sc@(Forall tvs _ _) t
  | null tvs = pure () -- a monomorphic signature promises nothing to break
  | otherwise = do
      sub0 <- gets iSub
      rsub0 <- gets iRSub
      errs0 <- gets iErrs
      dt <- skolemize sc
      unify "" dt t
      broke <- gets ((> length errs0) . length . iErrs)
      modify $ \s -> s {iSub = sub0, iRSub = rsub0, iErrs = errs0}
      -- one report per FUNCTION, not per clause: every clause of a
      -- wrongly-general signature breaks it, and saying so five times
      -- buries the one fix
      let headline = "the declared type of " ++ n ++ " is more general"
      when (broke && not (any (isInfixOf headline . Diag.diagnosticMessage) errs0)) $ do
        promised <- prettyAsWritten =<< instantiate sc
        actual <- prettyAsWritten t
        reportCode Diag.SignatureGenerality
          ( headline
              ++ " than its definition: the signature promises "
              ++ promised
              ++ ", but the definition only gives "
              ++ actual
              ++ " -- narrow the signature, or generalize the definition"
          )

ftv :: Type -> (S.Set Int, S.Set Int) -- (tvars, rowvars)
ftv = \case
  TV v -> (S.singleton v, S.empty)
  TAp a b -> ftv a <> ftv b
  TFn a b -> ftv a <> ftv b
  TTupT ts -> mconcat (map ftv ts)
  TLayout t -> ftv t
  TRec r -> ftvR r
  _ -> mempty
  where
    ftvR = \case
      RV v -> (S.empty, S.singleton v)
      RExt _ t r -> ftv t <> ftvR r
      RNil -> mempty

generalize :: TEnv -> Type -> I Scheme
generalize env t0 = do
  t <- zonk t0
  envFtv <- mconcat <$> mapM schemeFtv (M.elems env)
  let (tv, rv) = ftv t
      (etv, erv) = envFtv
  pure (Forall (S.toList (tv S.\\ etv)) (S.toList (rv S.\\ erv)) t)
  where
    -- A scheme's bound IDs are not solver metavariables. Alpha-rename them
    -- in an isolated snapshot before applying the solver substitution;
    -- otherwise builtin quantifier 0 can alias the first definition's 0.
    -- A scheme with no free variable outside its quantifiers (checked on the
    -- stored type, before zonking) has none after: zonk only rewrites
    -- metavariables, and snapshotScheme renames exactly the quantifiers.
    -- Skipping the snapshot for those is output-identical; at top level
    -- nearly every entry is closed, and the snapshot + zonk + force per
    -- entry per SCC made inference quadratic in the number of definitions.
    schemeFtv sc
      | closedScheme sc = pure mempty
      | otherwise = openSchemeFtv sc
    openSchemeFtv sc = do
      Forall qs rqs ty' <- snapshotScheme sc
      let (tv, rv) = ftv ty'
      pure (tv S.\\ S.fromList qs, rv S.\\ S.fromList rqs)

-- No free type or row variable besides the quantifiers (see generalize).
closedScheme :: Scheme -> Bool
closedScheme (Forall qs rqs t) =
  let (tv, rv) = ftv t
   in all (`elem` qs) (S.toList tv) && all (`elem` rqs) (S.toList rv)


-- ---- Ty (surface annotations) -> Type ---------------------------------------

-- with named record aliases (`MyRecord = Record {a : String, b : Int}.`): a bare
-- TCon hit in the alias table becomes its (closed) record type
type ShapeAliases = M.Map Name [(Name, Ty)]

keepBoth :: Type -> Type -> Type
keepBoth a (TTupT xs) = TTupT (a : xs)
keepBoth a b = TTupT [a, b]

-- named surface vars (a, b, t) map through a shared table so `t` is the
-- same var across a sig's fields; unseen names allocate fresh
tyToTypeA :: ShapeAliases -> M.Map Name Type -> Ty -> I (Type, M.Map Name Type)
tyToTypeA aliases tbl0 ty = runStateT (go ty) tbl0
  where
    go :: Ty -> StateT (M.Map Name Type) I Type
    go = \case
      TVarT n -> var n
      TCon "??" [] -> lift freshT
      TCon ('?' : hn) [] -> do
        a <- lift freshT
        lift (modify (\st -> st {iHoles = iHoles st ++ [(hn, a)]}))
        pure a
      TCon n [] | Just fs <- M.lookup n aliases -> do
        tfs <- mapM (\(f, t) -> (,) f <$> go t) fs
        pure (TRec (foldr (\(f, t) r -> RExt f t r) RNil tfs))
      TCon "VectorLin" args | length args /= 1 -> do
        lift (report "Vector 1 requires one element type: write Vector 1 Int, Vector 1 F64, or Vector 1 a")
        pure (TC "VectorLin")
      TCon "Vector" args | length args /= 1 -> do
        lift (report "Vector requires one element type: write Vector Int, Vector String, or Vector a")
        pure (TC "Vector")
      TCon "MapLin" args | length args /= 2 -> do
        lift (report "Map 1 requires a key and a value type: write Map.Map 1 String Int, or Map.Map 1 k v")
        pure (TC "MapLin")
      TCon "FixedMap" args | length args /= 2 -> do
        lift (report "FixedMap requires a key and a value type: write FixedMap String Int, or FixedMap k v")
        pure (TC "FixedMap")
      TCon n args -> foldl' TAp (TC (canon n)) <$> mapM go args
      TVApp n args -> do h <- var n; foldl' TAp h <$> mapM go args
      TArrT a b -> TFn <$> go a <*> go b
      TTup ts -> TTupT <$> mapM go ts
      TRecT fs tl -> do
        tfs <- mapM (\(f, t) -> (,) f <$> go t) fs
        tail' <- case tl of
          Nothing -> pure RNil
          Just rn -> rowVar rn
        pure (TRec (foldr (\(f, t) r -> RExt f t r) tail' tfs))
      TOther -> do
        a <- lift freshT
        Control.Monad.State.Strict.modify (M.insertWith keepBoth "$holes" a)
        pure a
    var n = do
      tbl <- get
      case M.lookup n tbl of
        Just v -> pure v
        Nothing -> do v <- lift freshT; put (M.insert n v tbl); pure v
    -- a named row variable, shared across the signature: kept in the same
    -- table under a key no type variable can spell
    rowVar n = do
      tbl <- get
      case M.lookup ('|' : n) tbl of
        Just (TRec r) -> pure r
        _ -> do r <- lift freshR; put (M.insert ('|' : n) (TRec r) tbl); pure r
    -- the prelude's `Vector 1 = VectorLin.`, for sources checked without
    -- the module loader (which resolves it with every other linear alias)
    canon "Vector 1" = "VectorLin"
    canon n = n



-- user `N a b = Type (C τ.. | D τ..).` — constructor schemes; free surface
-- vars in con args that aren't declared params quantify per-constructor
-- (the prelude's `Cmd = Type (Print x | ...)` style)
consEnv :: ShapeAliases -> [STop] -> I TEnv
consEnv aliases tops = M.fromList . concat <$> mapM one [t | t@TType {} <- tops]
  where
    one (TType n _ params cs) = forM cs $ \(c, argTys) -> do
      let hasHole ty = case ty of
            TCon "??" [] -> True
            TCon _ as -> any hasHole as
            TVApp _ as -> any hasHole as
            TArrT a b -> hasHole a || hasHole b
            TTup ts -> any hasHole ts
            TRecT fs _ -> any (hasHole . snd) fs
            _ -> False
      when (any hasHole argTys) $
        modify (\st -> st {iHoledCons = S.insert (c, length argTys) (iHoledCons st)})
      let ptbl0 = M.fromList (zip params (map TV [-1, -2 ..])) -- placeholder
      -- allocate real vars for params, shared across this con's args
      pvars <- mapM (const freshT) params
      let ptbl = M.fromList (zip params pvars)
      (args, tbl') <- foldM step ([], ptbl) argTys
      let res = foldl' TAp (TC n) pvars
          ty = foldr TFn res (reverse args)
          (tvs, rvs) = ftv ty
      _ <- pure ptbl0
      pure (c, Forall (S.toList tvs) (S.toList rvs) ty)
    one _ = pure []
    step (acc, tbl) ty = do
      (t, tbl') <- tyToTypeA aliases tbl ty
      pure (t : acc, tbl')

-- `n : τ1 -> .. -> τr.` prelude/user annotations become declared schemes
sigAnnEnv :: ShapeAliases -> [STop] -> I TEnv
sigAnnEnv aliases tops = M.fromList <$> mapM one [(n, ps, r) | TSig n (ps, r) _ <- tops]
  where
    one (n, ps, r) = do
      (t, tbl) <- tyToTypeA aliases M.empty (foldr TArrT r ps)
      let (tvs, rvs) = ftv t
          holes = maybe S.empty (fst . ftv) (M.lookup "$holes" tbl)
      pure (n, Forall (S.toList (tvs S.\\ holes)) (S.toList rvs) t)

