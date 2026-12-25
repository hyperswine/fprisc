{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Surface scope traversal and position erasure for module identity.
module Frontend.Traverse
  ( stripPosTops,
    identityTops,
    stripBodyPosTops,
    unmark,
    sFree,
    mentioned,
    renameFree,
    patVars,
    transformE,
    transformEP,
    scopedChildren,
    bindsFunction,
    bindingScope,
    functionKey,
    tellApart,
    fallthrough,
    isFallthrough,
    guardedCase,
    coveredArm,
    isCoveredArm,
    sourceGroups,
  )
where

import Data.Functor.Const (Const(..))
import Data.Functor.Identity (Identity(..))
import Control.Monad.State.Strict ( State, evalState, runState, state )
import Compiler.VectorLayout ( isLayoutParameter )
import Core.Syntax ( Name )
import Data.Char ( isDigit )
import Data.List ( isInfixOf, nub, foldl', stripPrefix )
import qualified Data.Map.Strict as M
import Frontend.Syntax
    ( STop(TStruct, TBind, TEval, TSig, TRefine),
      SPat(PRec, PVar, PSig, PCon, PTup),
      SStmt(SBindPat, SBind, SUnit),
      Seg(..),
      SHandlerArm(..),
      SExpr(SStrI, SVar, SMark, SApp, SLam, SBlock, SCase, SBin, SUnary, SProj,
            SRec, SUpd, STup, SList, SGet, SWith, SPerform, SHandle, SExit, SStage,
            SDelay, SForce),
      SGuard(..), mapGuardE )
import Source.Span ( SourceOffset(..) )
import qualified Data.Set as S ( Set, empty, fromList, insert, member, notMember, singleton, union )

-- Parser marks survive until lowering; erase them here only when hashing
-- module identity or explicitly requesting a positionless surface tree.
stripPosTops :: [STop] -> [STop]
stripPosTops = map stripContracts . stripBodyPosTops
  where
    stripContracts = \case
      TSig n t pres -> TSig n t (map (fmap (fmap stripE)) pres)
      TRefine n v t p -> TRefine n v t (stripE p)
      t -> t

-- The positions erased up to 0.23: those of definitions, not those inside a
-- signature's contracts or a Refine predicate. Kept for the hashes `fpr repin`
-- recognises (Modules.positionalHashAST, legacyHashAST).
stripBodyPosTops :: [STop] -> [STop]
stripBodyPosTops = map stripTop
  where
    stripTop = \case
      TBind n ps g b -> TBind n ps (map (mapGuardE stripE) g) (stripE b)
      TEval e -> TEval (stripE e)
      TStruct n sigs fs -> TStruct n sigs [(f, stripE e) | (f, e) <- fs]
      t -> t

-- What a module hash is taken over: no marks, and none of the names the parser
-- makes from a source offset. Those are `_$OFFSET` (a lambda's `_`),
-- `$lpOFFSET` (its pattern parameter), `$case_scOFFSET` (the scrutinee of a
-- `case` with as-patterns) and `$case_whenOFFSET` (of one with guards), which
-- also begins the names of the arms after each guard (`fallthrough`). Each is
-- renamed to its prefix and the number of its binder, counted from 0 in each
-- top-level item.
identityTops :: [STop] -> [STop]
identityTops = map (\t -> evalState (nameTop t) 0) . stripPosTops
  where
    nameTop = \case
      TBind n ps g b -> TBind n ps <$> traverse nameGuard g <*> nameE M.empty b
      TEval e -> TEval <$> nameE M.empty e
      TStruct n sigs fs -> TStruct n sigs <$> traverse (traverse (nameE M.empty)) fs
      TSig n t pres -> TSig n t <$> traverse (traverse (traverse (nameE M.empty))) pres
      TRefine n v t p -> TRefine n v t <$> nameE M.empty p
      t -> pure t
    nameGuard = \case
      GBool e -> GBool <$> nameE M.empty e
      GPat p e -> GPat p <$> nameE M.empty e

-- The parser puts offset names only in lambda parameters, local bindings and
-- references to them, never in a pattern.
nameE :: M.Map Name Name -> SExpr -> State Int SExpr
nameE env = \case
  SVar v -> pure (SVar (M.findWithDefault v v env))
  SLam ps b -> do
    (ps', env') <- binders env ps
    SLam ps' <$> nameE env' b
  SBlock stmts body -> uncurry SBlock <$> block env stmts
    where
      block scope [] = ([],) <$> nameE scope body
      block scope (stmt : rest) = case stmt of
        SBind n ps x -> do
          (n', scope') <- binder scope n
          (ps', inner) <- binders scope' ps
          x' <- nameE inner x
          cons (SBind n' ps' x') <$> block scope' rest
        SBindPat p x -> cons . SBindPat p <$> nameE scope x <*> block scope rest
        SUnit x -> cons . SUnit <$> nameE scope x <*> block scope rest
      cons stmt (rest, end) = (stmt : rest, end)
  e -> scopedChildren (\_ x -> nameE env x) id mempty e
  where
    binders scope [] = pure ([], scope)
    binders scope (p : ps) = do
      (p', scope') <- binder scope p
      (ps', scope'') <- binders scope' ps
      pure (p' : ps', scope'')
    binder scope n = case offsetPrefix n of
      Nothing -> pure (n, scope)
      Just prefix -> do
        n' <- state (\i -> (prefix ++ show i, i + 1))
        pure (n', M.insert n n' scope)

-- the prefix of a name the parser made from a source offset
offsetPrefix :: Name -> Maybe Name
offsetPrefix n =
  case [p | p <- ["_$", "$lp", "$case_sc", guardedCase], Just ds@(_ : _) <- [takeWhile (/= '#') <$> stripPrefix p n], all isDigit ds] of
    p : _ -> Just p
    [] -> Nothing

-- erase every position wrapper (module identity, and any consumer that
-- needs the pure syntactic tree)
stripE :: SExpr -> SExpr
stripE = transformE (\_ e -> case e of SMark _ child -> child; _ -> e) mempty

-- look through position wrappers: every SHAPE-SENSITIVE match (a pass
-- recognizing a special form by syntax) goes through this first
unmark :: SExpr -> SExpr
unmark (SMark _ e) = unmark e
unmark e = e

sFree :: SExpr -> [Name]
sFree = nub . go
  where
    go = \case
      SMark _ e -> go e
      SVar v -> [v]
      SApp a b -> go a ++ go b
      SLam ps e -> filter (`notElem` ps) (go e)
      SBin _ a b -> go a ++ go b
      SUnary _ a -> go a
      SProj e _ -> go e
      SRec fs -> concatMap (go . snd) fs
      SUpd m as -> go m ++ concatMap (go . snd) as
      STup es -> concatMap go es
      SList es -> concatMap go es
      SStrI segs -> concat [go e | SegExpr e <- segs]
      SCase s arms -> go s ++ concatMap armF arms
      SBlock ss e -> blockF ss e
      SWith _ p _ b -> go p ++ go b
      SPerform _ _ _ as -> concatMap go as
      SHandle arms b -> concatMap (\arm -> filter (`notElem` concatMap patB (shPats arm)) (go (shBody arm))) arms ++ go b
      SExit e -> go e
      SStage l b -> go l ++ go b
      SDelay e -> go e
      SForce e -> go e
      _ -> []
    armF (p, e) = filter (`notElem` patB p) (go e)
    patB = \case
      PVar x -> [x]
      PCon _ ps -> concatMap patB ps
      PTup ps -> concatMap patB ps
      PRec fs -> fs
      _ -> []
    blockF [] e = go e
    blockF (SBind n ps rhs : rest) e = filter (`S.notMember` bindingScope S.empty n ps rhs) (go rhs) ++ filter (/= n) (blockF rest e)
    blockF (SBindPat p rhs : rest) e = go rhs ++ filter (`notElem` patB p) (blockF rest e)
    blockF (SUnit rhs : rest) e = go rhs ++ blockF rest e

--------------------------------------------------------------------------------
-- Generic expr traversal + pattern vars (shared by Struct/Infer)
--------------------------------------------------------------------------------

patVars :: SPat -> [Name]
patVars = \case
  PVar n -> [n]
  PSig n _ -> [n]
  PCon _ ps -> concatMap patVars ps
  PTup ps -> concatMap patVars ps
  PRec ns -> ns
  _ -> []

-- What `name params = rhs;` in a block makes (the owner's rule, 5 December 2026:
-- docs/2026-12-05-PIPELINE-STEP-1.md). With parameters, or with a lambda as its
-- right side, it is a function definition and binds its own name, so a use of
-- the name in there is recursion. Any other right side is a value: its own name
-- in there is the previous binding of that name (`e = e + 1`), and the binding
-- itself only when nothing had the name, which is how a computed right side can
-- select a recursive closure. A parsed right side wears a position mark, so the
-- lambda has to be looked for under it.
bindsFunction :: [Name] -> SExpr -> Bool
bindsFunction ps rhs = not (null ps) || case unmark rhs of
  SLam {} -> True
  _ -> False

-- The locals that a binding's right side can use, given those bound before it.
-- A value's own name is one of them only if an earlier local has it. Otherwise
-- a use of it in there is a use of something outside the function, when there
-- is anything of that name outside.
bindingScope :: S.Set Name -> Name -> [Name] -> SExpr -> S.Set Name
bindingScope scope n ps rhs
  | bindsFunction ps rhs = scope <> S.fromList (n : ps)
  | otherwise = scope

-- What the type of a lambda or a local function is recorded under, for the
-- linearity checker (Ownership.Shape.Uses): the mark on its body, which the
-- parser puts there, or else the innermost one around it, how many times the
-- body wears it (Infer.rememberFunction), and the parameters without those that
-- elaboration adds for layouts. A mark below zero is not one of the source's
-- (`tellApart`).
functionKey :: Maybe SourceOffset -> [Name] -> SExpr -> (Maybe SourceOffset, Int, [Name])
functionKey around ps body = case body of
  SMark offset _ | offset >= 0 -> (Just (SourceOffset offset), worn offset body, visible)
  _ -> (around, 0, visible)
  where
    visible = filter (not . isLayoutParameter) ps
    worn offset = \case
      SMark o e | o == offset -> 1 + worn offset e
      _ -> 0

-- A definition's clauses with each use of a name told apart from the others under
-- the same source mark, which inference records them by: the second is in the
-- mark -1, the third in -2, in the order in which inference visits them. With
-- them, for each mark and name, whether each use is of a local, last one first.
tellApart :: [([SPat], [SGuard], SExpr)] -> ([([SPat], [SGuard], SExpr)], M.Map (Maybe SourceOffset, Name) [Bool])
tellApart clauses = runState (traverse clause clauses) M.empty
  where
    clause (ps, guards, body) = (ps,,) <$> traverse guard' guards <*> uses Nothing S.empty body
    guard' = \case
      GBool e -> GBool <$> uses Nothing S.empty e
      GPat p e -> GPat p <$> uses Nothing S.empty e
    uses :: Maybe SourceOffset -> S.Set Name -> SExpr -> State (M.Map (Maybe SourceOffset, Name) [Bool]) SExpr
    uses mark bound = \case
      SMark o e -> SMark o <$> uses (Just (SourceOffset o)) bound e
      SVar v -> state $ \seen ->
        let before = M.findWithDefault [] (mark, v) seen
         in (if null before then SVar v else SMark (negate (length before)) (SVar v), M.insert (mark, v) (S.member v bound : before) seen)
      e -> scopedChildren (uses mark) id bound e

-- What a clause of a local function with several guards goes on to when they do
-- not all hold: the clauses after it, bound once (Frontend.Parser.localClauses).
-- The arms after a guarded arm of a `case` are bound the same way (desugarCase).
-- A path calls it once or not at all.
fallthrough :: Name -> Int -> Name
fallthrough n i = n ++ "#fall" ++ show i

isFallthrough :: Name -> Bool
isFallthrough = isInfixOf "#fall"

-- The scrutinee of a `case` with guards is named by this and its source offset.
guardedCase :: Name
guardedCase = "$case_when"

-- The body of an arm for what an earlier, unguarded arm has taken: the case
-- after a guarded arm holds one for each (Frontend.Parser.desugarCase). Nothing
-- reaches it. The checks read its pattern, and lowering leaves the arm out.
coveredArm :: SExpr
coveredArm = SApp (SVar "error") (SStrI [SegStr "", SegStr coveredBy])

isCoveredArm :: SExpr -> Bool
isCoveredArm = \case
  SApp (SVar "error") (SStrI [SegStr "", SegStr t]) -> t == coveredBy
  _ -> False

coveredBy :: String
coveredBy = "an earlier arm has this case"

-- Every variable an expression uses or binds.
mentioned :: SExpr -> S.Set Name
mentioned = \case
  SVar v -> S.singleton v
  e -> getConst (scopedChildren (\bound x -> Const (bound <> mentioned x)) id S.empty e)

-- Replace free variables by others. The new names must be ones the expression
-- does not bind (`mentioned`).
renameFree :: M.Map Name Name -> SExpr -> SExpr
renameFree new
  | M.null new = id
  | otherwise = transformE rename S.empty
  where
    rename bound = \case
      SVar v | S.notMember v bound, Just v' <- M.lookup v new -> SVar v'
      e -> e

-- generic bottom-up expr transform threading the set of locally-bound names
transformE :: (S.Set Name -> SExpr -> SExpr) -> S.Set Name -> SExpr -> SExpr
transformE f = transformEP f id

transformEP :: (S.Set Name -> SExpr -> SExpr) -> (SPat -> SPat) -> S.Set Name -> SExpr -> SExpr
transformEP f pf = go
  where
    go bs e = f bs (runIdentity (scopedChildren (\scope x -> Identity (go scope x)) pf bs e))

-- Walk one layer. A local function is in scope in its own body; a value is
-- not in its own right side (`bindingScope`), and a pattern binding enters
-- scope only after its initializer has run.
scopedChildren :: Applicative f => (S.Set Name -> SExpr -> f SExpr) -> (SPat -> SPat)
               -> S.Set Name -> SExpr -> f SExpr
scopedChildren visit pattern' scope = \case
  SMark offset e -> SMark offset <$> child e
  SApp a b -> SApp <$> child a <*> child b
  SLam ps b -> SLam ps <$> visit (bind scope ps) b
  SBlock stmts body -> uncurry SBlock <$> block scope stmts
    where
      block bs [] = ([],) <$> visit bs body
      block bs (stmt:rest) = case stmt of
        SBind n ps x -> cons <$> (SBind n ps <$> visit (bindingScope bs n ps x) x) <*> block (S.insert n bs) rest
        SBindPat p x -> cons <$> (SBindPat (pattern' p) <$> visit bs x) <*> block (bind bs (patVars p)) rest
        SUnit x -> cons <$> (SUnit <$> visit bs x) <*> block bs rest
      cons stmt (rest,end) = (stmt:rest,end)
  SCase x arms -> SCase <$> child x <*> traverse arm arms
    where arm (p,b) = (pattern' p,) <$> visit (bind scope (patVars p)) b
  SBin op a b -> SBin op <$> child a <*> child b
  SUnary op a -> SUnary op <$> child a
  SProj x path -> (`SProj` path) <$> child x
  SRec fields -> SRec <$> traverse field fields
  SUpd x fields -> SUpd <$> child x <*> traverse field fields
  STup xs -> STup <$> traverse child xs
  SList xs -> SList <$> traverse child xs
  SStrI segs -> SStrI <$> traverse segment segs
    where segment (SegExpr x) = SegExpr <$> child x
          segment text = pure text
  SWith managed provider name body -> SWith managed <$> child provider <*> pure name <*> child body
  SPerform forward eff op args -> SPerform forward eff op <$> traverse child args
  SHandle arms b -> SHandle <$> traverse handler arms <*> child b
    where handler arm = (\x -> arm {shPats=map pattern' (shPats arm),shBody=x}) <$>
            visit (bind scope (concatMap patVars (shPats arm))) (shBody arm)
  SExit x -> SExit <$> child x
  SStage label b -> SStage <$> child label <*> child b
  SDelay x -> SDelay <$> child x
  SForce x -> SForce <$> child x
  leaf -> pure leaf
  where
    bind bs names = bs `S.union` S.fromList names
    child = visit scope
    field (key,x) = (key,) <$> child x

-- Source clause order is part of first-match semantics. Shared by semantic
-- lowering and the compatibility desugarer, without backend dependencies.
sourceGroups :: [STop] -> [(Name,[([SPat],[SGuard],SExpr)])]
-- One pass: names in first-occurrence order, each with its clauses in source
-- order (the earlier nub + per-name rescan was O(names * tops)).
sourceGroups tops=[(n,reverse (byName M.! n)) | n<-reverse order]
  where
    (order,byName)=foldl' step ([],M.empty) tops
    step (ns,m) (TBind n ps g b)=case M.lookup n m of
      Nothing->(n:ns,M.insert n [(ps,g,b)] m)
      Just cs->(ns,M.insert n ((ps,g,b):cs) m)
    step acc _=acc
