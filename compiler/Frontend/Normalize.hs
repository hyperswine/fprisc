{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE LambdaCase, TupleSections #-}

-- Profile inspection, eval desugaring and native arity normalization.
module Frontend.Normalize
  ( profileNames,
    mergePreludeParts,
    featureNames,
    profileDefaults,
    effectiveFeatures,
    fileFeatures,
    declaredProfile,
    aritySpill,
    etaPrimitiveValues,
    desugarEvals,
    solSource,
  )
where

import Core.Primitives ( corePrims, primArities )
import Frontend.Syntax
    ( Ty(TCon),
      STop(TBind, TSig, TEval, TStruct),
      SGuard(GPat, GBool),
      SPat(PVar, PTup),
      SStmt(SBind, SBindPat, SUnit),
      Seg(SegExpr),
      SHandlerArm(..),
      SExpr(SBlock, SLam, SCase, SBin, SUnary, SProj, STup, SList, SRec, SUpd,
            SStrI, SMark, SVar, SApp, SWith, SPerform, SHandle, SExit, SStage,
            SDelay, SForce) )
import Data.List ( isSuffixOf )
import qualified Data.Map.Strict as M
    ( filterWithKey, lookup, toList, fromList )
import qualified Data.Set as S ( fromList, notMember )

profileNames :: [String]
profileNames = ["builtin", "base", "extbase", "sol"]

-- The prelude's parts in load order (Home.preludeParts): core/builtin.fpr,
-- then core/prelude.fpr. A function a later part defines replaces the
-- earlier parts' clauses and signature of the same name: the Base
-- prelude's parMapList, which maps chunks on other harts, replaces
-- builtin's in-order one. Any other name defined twice stays twice and is
-- refused as a duplicate, as in any program.
mergePreludeParts :: [[STop]] -> [STop]
mergePreludeParts = foldl merge []
  where
    merge acc part =
      let replaced = S.fromList [n | TBind n _ _ _ <- part]
          kept t = case t of
            TBind n _ _ _ -> S.notMember n replaced
            TSig n _ _ -> S.notMember n replaced
            _ -> True
       in filter kept acc ++ part

-- Feature add-ons a profile line may list after its language profile
-- (`profile base, effects.`). A name retired after 1.0-rel stays here and
-- becomes a no-op with a warning; it is never an unknown feature.
featureNames :: [String]
featureNames = ["effects", "capabilities"]

-- The features a profile has without listing them: none. The named effects,
-- coeffects and capabilities surface is experimental at 1.0, so every
-- profile, Sol included, opts in with `profile LANG, effects.` (v1 goal
-- amendment 8 Dec 2026 §1.2, reversing the 4 December "Sol has effects by
-- default"; docs/2026-12-03-COEFFECT-CAPABILITIES-AMENDMENT.md §6.3).
profileDefaults :: String -> [String]
profileDefaults _ = []

-- The features in force for a profile line: the profile's defaults, plus the
-- names the line lists, minus the ones it writes as `-name`. `capabilities`
-- needs `effects`.
effectiveFeatures :: String -> [String] -> [String]
effectiveFeatures lang written =
  let removed = [f | '-' : f <- written]
      added = [f | f <- written, take 1 f /= "-"]
      on = [f | f <- featureNames, f `elem` (profileDefaults lang ++ added), f `notElem` removed]
   in if "effects" `elem` on then on else []

-- The features of a file: its profile line decides; else the project default
-- it relied on; else Sol's defaults for a Sol source and none for any other.
fileFeatures :: FilePath -> [STop] -> [String]
fileFeatures path tops = case declaredProfileLine tops of
  Just (lang, written) -> effectiveFeatures lang written
  Nothing -> case [[f | TCon f [] <- fs] | TSig "$profile" (_, TCon "$default" fs) _ <- tops] of
    fs : _ -> effectiveFeatures "base" fs
    [] -> if solSource path then profileDefaults "sol" else []

declaredProfile :: [STop] -> Maybe String
declaredProfile tops = fst <$> declaredProfileLine tops

-- the features of the file's profile line, or of the project default that
-- applied to it; Nothing when neither
declaredFeatures :: [STop] -> Maybe [String]
declaredFeatures tops = case declaredProfileLine tops of
  Just (_, fs) -> Just fs
  Nothing -> case [[f | TCon f [] <- fs] | TSig "$profile" (_, TCon "$default" fs) _ <- tops] of
    fs : _ -> Just fs
    [] -> Nothing

declaredProfileLine :: [STop] -> Maybe (String, [String])
declaredProfileLine tops =
  -- `$default` is not a line the file wrote: the project's default features
  -- (Frontend.Parser.programWith) with the language profile still unsaid
  case [(n, fs) | TSig "$profile" (_, TCon n fs) _ <- tops, n /= "$default"] ++ [(n, fs) | TSig "$module" (_, TCon n fs) _ <- tops, n /= "Unit"] of
    ((n, fs) : _) -> Just (n, [f | TCon f [] <- fs])
    [] -> Nothing

-- Up to 64 parameters use the native ABI. Larger arities retain 63 and
-- pack the remainder into one tuple; guards cannot read spilled parameters.
aritySpill :: [STop] -> ([STop], [String])
aritySpill tops = (map top tops, notes)
  where
    -- the NATIVE convention (8 regs + 56 hart argspill cells,
    -- Codegen.hs/fpr.h) carries arity <= 64 with no restrictions --
    -- this pass is only the >64 extension: keep 63 params + ONE
    -- spilled tuple, as wide as the rest (tuples have no cap: tupCon).
    natCeil = 64
    keepN = natCeil - 1
    wide = M.fromList [(n, length ps) | TBind n ps _ _ <- tops, length ps > natCeil]
    guardy = [n | TBind n ps gs _ <- tops, length ps > natCeil,
                  any (refG (spilledNames ps)) gs]
    spillable = M.filterWithKey (\n _ -> n `notElem` guardy) wide
    notes =
      ["aritySpill: " ++ n ++ ": " ++ show a ++ " params -> " ++ show keepN ++ " + spilled tuple"
        | (n, a) <- M.toList spillable]
      ++ ["aritySpill: " ++ n ++ ": guards reference spilled params -- NOT spilled (use a constructor)"
           | n <- guardy]
    spilledNames ps = [v | PVar v <- drop keepN ps]
    refG vs (GBool e) = any (\v -> refE' v e) vs
    refG vs (GPat _ e) = any (\v -> refE' v e) vs
    refE' v e = case e of
      SMark _ e' -> refE' v e'
      SVar x -> x == v
      SApp a b -> refE' v a || refE' v b
      SLam _ b -> refE' v b
      SBlock ss fin -> any (refE' v) (concatMap es ss) || refE' v fin
      SCase sc arms -> refE' v sc || any (refE' v . snd) arms
      SBin _ a b -> refE' v a || refE' v b
      SUnary _ a -> refE' v a
      SProj a _ -> refE' v a
      STup xs -> any (refE' v) xs
      SList xs -> any (refE' v) xs
      SRec fs -> any (refE' v . snd) fs
      SUpd a us -> refE' v a || any (refE' v . snd) us
      SStrI segs -> or [refE' v e' | SegExpr e' <- segs]
      SWith _ p _ b -> refE' v p || refE' v b
      SPerform _ _ _ as -> any (refE' v) as
      SHandle arms b -> any (refE' v . shBody) arms || refE' v b
      SExit x -> refE' v x
      SStage l b -> refE' v l || refE' v b
      SDelay x -> refE' v x
      SForce x -> refE' v x
      _ -> False
      where es (SBind _ _ x) = [x]
            es (SBindPat _ x) = [x]
            es (SUnit x) = [x]
    spillVar n = "_spill_" ++ n
    top (TBind n ps gs b)
      | Just _ <- M.lookup n spillable =
          let kept = take keepN ps
              rest = drop keepN ps
              b' = SBlock [SBindPat (PTup rest) (SVar (spillVar n))] (goE b)
              b'' = case goE b of
                SBlock ss fin -> SBlock (SBindPat (PTup rest) (SVar (spillVar n)) : ss) fin
                other -> b' `seq` SBlock [SBindPat (PTup rest) (SVar (spillVar n))] other
           in TBind n (kept ++ [PVar (spillVar n)]) gs b''
    top (TBind n ps gs b) = TBind n ps gs (goE b)
    top t = t
    -- call sites: rewrite saturated applications of spillable functions
    goE e = case unspine e of
      (SVar n, args)
        | Just a <- M.lookup n spillable, length args == a ->
            respine (SVar n) (map goE (take keepN args) ++ [STup (map goE (drop keepN args))])
      _ -> descend e
    unspine (SApp f a) = let (h, as) = unspine f in (h, as ++ [a])
    unspine e = (e, [])
    respine h = foldl SApp h
    descend e = case e of
      SMark o a -> SMark o (goE a)
      SApp a b -> SApp (goE a) (goE b)
      SLam x b -> SLam x (goE b)
      SBlock ss fin -> SBlock (map stmt ss) (goE fin)
      SCase sc arms -> SCase (goE sc) [(p, goE x) | (p, x) <- arms]
      SBin o a b -> SBin o (goE a) (goE b)
      SUnary o a -> SUnary o (goE a)
      SProj a f' -> SProj (goE a) f'
      STup xs -> STup (map goE xs)
      SList xs -> SList (map goE xs)
      SRec fs -> SRec [(f', goE x) | (f', x) <- fs]
      SUpd a us -> SUpd (goE a) [(f', goE x) | (f', x) <- us]
      SStrI segs -> SStrI (map seg segs)
      SWith m p c b -> SWith m (goE p) c (goE b)
      SPerform fwd ef op as -> SPerform fwd ef op (map goE as)
      SHandle arms b -> SHandle [arm { shBody = goE (shBody arm) } | arm <- arms] (goE b)
      SExit x -> SExit (goE x)
      SStage l b -> SStage (goE l) (goE b)
      SDelay x -> SDelay (goE x)
      SForce x -> SForce (goE x)
      _ -> e
      where
        stmt (SBind x xs rhs) = SBind x xs (goE rhs)
        stmt (SBindPat p rhs) = SBindPat p (goE rhs)
        stmt (SUnit rhs) = SUnit (goE rhs)
        seg (SegExpr x) = SegExpr (goE x)
        seg s = s

-- A float primitive (`F64.str`, `F32.sqrt`, ...) has a runtime entry for
-- saturated calls but no first-class runtime object: only the core
-- primitives have one (Codegen.foreignEntries, fpr_prim_obj_). Specialization
-- usually hides this by cloning the consumer (`List.map F64.str` becomes a
-- map that calls F64.str directly), so the same program failed to build only
-- under FPR_NO_SPEC (typed-ir strict: "the primitive or HAL value
-- `F64.str`"). A value occurrence becomes the lambda the source could have
-- written, `fn x -> F64.str x`, which every configuration lowers as an
-- ordinary closure. Saturated calls, partial applications and the function
-- side of `|>` are left alone: there the primitive is a call head.
etaPrimitiveValues :: [STop] -> [STop]
etaPrimitiveValues = map top
  where
    valueless = M.fromList [ (n, a) | (n, a) <- primArities, a > 0, n `notElem` corePrims
                           , any (`isPrefixOfName` n) ["F64.", "F32."] ]
    isPrefixOfName pre n = take (length pre) n == pre
    top = \case
      TBind n ps gs b -> TBind n ps (map guard gs) (goE b)
      TEval e -> TEval (goE e)
      TStruct n sigs fs -> TStruct n sigs [(f, goE e) | (f, e) <- fs]
      t -> t
    guard (GBool e) = GBool (goE e)
    guard (GPat p e) = GPat p (goE e)
    eta n a = let xs = ["$eta." ++ show i | i <- [1 .. a]]
               in SLam xs (foldl SApp (SVar n) (map SVar xs))
    -- the head of an application keeps its name; its arguments are values
    goHead = \case
      SMark o e -> SMark o (goHead e)
      SVar n -> SVar n
      SApp f a -> SApp (goHead f) (goE a)
      e -> goE e
    goE = \case
      SVar n | Just a <- M.lookup n valueless -> eta n a
      SMark o e -> SMark o (goE e)
      SApp f a -> SApp (goHead f) (goE a)
      SLam ps b -> SLam ps (goE b)
      SBlock ss fin -> SBlock (map stmt ss) (goE fin)
      SCase sc arms -> SCase (goE sc) [(p, goE e) | (p, e) <- arms]
      SBin "|>" a f -> SBin "|>" (goE a) (goHead f)
      SBin o a b -> SBin o (goE a) (goE b)
      SUnary o a -> SUnary o (goE a)
      SProj a fs -> SProj (goE a) fs
      STup xs -> STup (map goE xs)
      SList xs -> SList (map goE xs)
      SRec fs -> SRec [(k, goE v) | (k, v) <- fs]
      SUpd a us -> SUpd (goE a) [(k, goE v) | (k, v) <- us]
      SStrI segs -> SStrI (map seg segs)
      SWith m p c b -> SWith m (goE p) c (goE b)
      SPerform fwd ef op as -> SPerform fwd ef op (map goE as)
      SHandle arms b -> SHandle [arm { shBody = goE (shBody arm) } | arm <- arms] (goE b)
      SExit x -> SExit (goE x)
      SStage l b -> SStage (goE l) (goE b)
      SDelay x -> SDelay (goE x)
      SForce x -> SForce (goE x)
      e -> e
    stmt (SBind x ps rhs) = SBind x ps (goE rhs)
    stmt (SBindPat p rhs) = SBindPat p (goE rhs)
    stmt (SUnit rhs) = SUnit (goE rhs)
    seg (SegExpr x) = SegExpr (goE x)
    seg s = s

-- The autodrop pass that lived here (compiler-inserted `drop`s on receive
-- paths, docs/2026-08-25-MEMORY.md) was retired on 2026-10-24: a received
-- message root dies with the turn that took it, released by the runtime at
-- the turn boundary (docs/2026-10-24-REGIONS-STAGE1.md).

-- fold the `> e.` statements into a synthesized `main` (a block whose
-- statements bind throwaways, last one is the result).  An explicit
-- `main` alongside `>` statements is a conflict, reported by Main.
desugarEvals :: [STop] -> ([STop], Int)
desugarEvals tops =
  let evs = [e | TEval e <- tops]
      rest = [t | t <- tops, notEval t]
      notEval (TEval _) = False
      notEval _ = True
   in case evs of
        [] -> (tops, 0)
        _ ->
          let stmts = [SBind ("_top" ++ show i) [] e | (i, e) <- zip [(1 :: Int) ..] (init evs)]
              mainB = TBind "main" [] [] (SBlock stmts (last evs))
           in (rest ++ [mainB], length evs)

-- A source the Sol VM reads as a script: a `.sol` file, or text with no file
-- (`sol -e`, the REPL). Sol has the `effects` feature without saying so
-- (docs/2026-12-03-EFFECTS-PROFILE-GATING-PROPOSAL.md §10).
solSource :: FilePath -> Bool
solSource path = ".sol" `isSuffixOf` path || path `elem` ["<eval>", "<repl>", "<cmd>", "<completion>"]
