{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Surface scope traversal and position erasure for module identity.
module Frontend.Traverse
  ( stripPosTops,
    unmark,
    sFree,
    patVars,
    transformE,
    transformEP,
    scopedChildren,
    sourceGroups,
  )
where

import Data.Functor.Identity (Identity(..))
import Core.Syntax ( Name )
import Data.List ( nub, foldl' )
import qualified Data.Map.Strict as M
import Frontend.Syntax
    ( STop(TStruct, TBind, TEval),
      SPat(PRec, PVar, PSig, PCon, PTup),
      SStmt(SBindPat, SBind, SUnit),
      Seg(SegExpr),
      SHandlerArm(..),
      SExpr(SStrI, SVar, SMark, SApp, SLam, SBlock, SCase, SBin, SUnary, SProj,
            SRec, SUpd, STup, SList, SGet, SWith, SPerform, SHandle, SExit, SStage),
      SGuard, mapGuardE )
import qualified Data.Set as S ( Set, fromList, insert, union )

-- Parser marks survive until lowering; erase them here only when hashing
-- module identity or explicitly requesting a positionless surface tree.
stripPosTops :: [STop] -> [STop]
stripPosTops = map stripTop
  where
    stripTop = \case
      TBind n ps g b -> TBind n ps (map (mapGuardE stripE) g) (stripE b)
      TEval e -> TEval (stripE e)
      TStruct n sigs fs -> TStruct n sigs [(f, stripE e) | (f, e) <- fs]
      t -> t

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
      _ -> []
    armF (p, e) = filter (`notElem` patB p) (go e)
    patB = \case
      PVar x -> [x]
      PCon _ ps -> concatMap patB ps
      PTup ps -> concatMap patB ps
      PRec fs -> fs
      _ -> []
    blockF [] e = go e
    blockF (SBind n ps rhs : rest) e = filter (`notElem` ps) (go rhs) ++ filter (/= n) (blockF rest e)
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

-- generic bottom-up expr transform threading the set of locally-bound names
transformE :: (S.Set Name -> SExpr -> SExpr) -> S.Set Name -> SExpr -> SExpr
transformE f = transformEP f id

transformEP :: (S.Set Name -> SExpr -> SExpr) -> (SPat -> SPat) -> S.Set Name -> SExpr -> SExpr
transformEP f pf = go
  where
    go bs e = f bs (runIdentity (scopedChildren (\scope x -> Identity (go scope x)) pf bs e))

-- Walk one layer. A local binding is recursive in its initializer, while a
-- pattern binding enters scope only after its initializer has run.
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
        SBind n ps x -> cons <$> (SBind n ps <$> visit (bind bs (n:ps)) x) <*> block (S.insert n bs) rest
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
