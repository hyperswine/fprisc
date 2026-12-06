-- Ordered Core transformations and their ABI metadata. A result can only be
-- obtained through the checked driver; consumers cannot pair a program with
-- signatures from another stage. This is a structural check, not Core typing.
module Core.Opt.Pipeline
  (OptimizationOptions(..), CorePass(..), PassReport(..), OptimizedCore,
   optimizeCore,optimizeCoreWithImports,optimizeCoreWithCheckedImports,optimizeCoreWithProducts, optimizedProgram, optimizedSignatures, optimizationNotes, optimizationReshaped,
   optimizationReports, verifyPassResult, buildStringsIn) where
import Core.Syntax
import Core.Opt.Normalize (normIn)
import Core.Opt.PairReturns (productReturnProgram)
import Workers (ScalarSignatures, internalWorker)
import Core.Opt.StoredLists (storeLists)
import Core.Opt.ProductParameters
import Reuse (reuseProgramWithImports, poolResetters)
import Control.Monad (foldM, unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Compiler.DataLayout (tupWideBase)

data OptimizationOptions = OptimizationOptions
  { optPairReturns :: Bool, optProductWidth :: Int, optNormalize :: Bool, optReuse :: Bool,
    -- known pool resetters beyond this program and its imports (the linked
    -- program's, Reuse.poolResetters): reuse never spans a call to one
    optPoolResetters :: S.Set Name, optSpineBuilders :: M.Map Name (Int,Int),
    -- std/map's balance and node, from the linked program: the owned-map
    -- walker inlines them to rebuild a rebalanced node in place (Reuse)
    optMapBodies :: Prog }
  deriving (Eq, Show)

-- The erased optimizer's scalar workers, local products and local packs
-- are gone: scalar workers were opt-in and measured neutral, and checked
-- code takes local products apart and packs the rest
-- (Core.Typed.LocalProducts); see
-- docs/2026-12-06-PIPELINE-STEP-6-LOCAL-PRODUCTS.md and
-- docs/2026-12-06-PIPELINE-STEP-6-LOCAL-PACKS.md.
data CorePass = NormalizeForReuse | ReuseConstructors | BuildStrings | PairReturns
  deriving (Eq, Show)

data PassReport = PassReport
  { passName :: CorePass, passEnabled :: Bool, passNotes :: [String] }
  deriving (Eq, Show)

-- Use ordinary accessors rather than exported record fields: record updates
-- would otherwise let clients combine a program with unrelated signatures.
data OptimizedCore = OptimizedCore Prog ScalarSignatures [PassReport] (S.Set Name,S.Set Name)

optimizedProgram :: OptimizedCore -> Prog
optimizedProgram (OptimizedCore p _ _ _) = p

optimizedSignatures :: OptimizedCore -> ScalarSignatures
optimizedSignatures (OptimizedCore _ sigs _ _) = sigs

optimizationReports :: OptimizedCore -> [PassReport]
optimizationReports (OptimizedCore _ _ reports _) = reports

-- The definitions a pass changed or added, apart from let normalization and
-- string building (the typed plan makes those two rewrites itself,
-- Codegen.LowerTyped). First: by the passes before normalization (none are
-- left). Second: by the passes after it (reused cells, product returns and
-- packs), which is final.
optimizationReshaped :: OptimizedCore -> (S.Set Name,S.Set Name)
optimizationReshaped (OptimizedCore _ _ _ reshaped) = reshaped

optimizationNotes :: OptimizedCore -> [String]
optimizationNotes = concatMap passNotes . optimizationReports

optimizeCore :: OptimizationOptions -> S.Set Name -> Prog -> Either String OptimizedCore
optimizeCore=optimizeCoreWithImports M.empty
optimizeCoreWithImports :: Prog -> OptimizationOptions -> S.Set Name -> Prog -> Either String OptimizedCore
optimizeCoreWithImports=optimizeCoreWithCheckedImports S.empty
optimizeCoreWithCheckedImports :: S.Set Name -> Prog -> OptimizationOptions -> S.Set Name -> Prog -> Either String OptimizedCore
optimizeCoreWithCheckedImports=optimizeCoreWithProducts emptyProductParameters
optimizeCoreWithProducts :: ProductParameters -> S.Set Name -> Prog -> OptimizationOptions -> S.Set Name -> Prog -> Either String OptimizedCore
optimizeCoreWithProducts products _checked imports opts elide input = do
  verifyPassResult input input M.empty
  fst <$> foldM run (OptimizedCore input M.empty [] (S.empty,S.empty),products)
    [NormalizeForReuse, ReuseConstructors, BuildStrings, PairReturns]
  where
    run (state,facts) pass = do
      let before = optimizedProgram state
          (after,sigs,notes,enabled) = case pass of
            NormalizeForReuse ->
              let enabled = optReuse opts && optNormalize opts
                  p = if enabled then M.map (\(ps,b)->(ps,normIn (S.fromList ps) b)) before else before
              in (p,optimizedSignatures state,[],enabled)
            ReuseConstructors -> let (p,ns) = if optReuse opts then reuseProgramWithImports (optSpineBuilders opts) (optMapBodies opts) imports (optPoolResetters opts `S.union` poolResetters (M.union before imports)) elide before else (before,[])
                                 in (p,optimizedSignatures state,ns,optReuse opts)
            -- strcat chains into one call over a tuple of the pieces; on
            -- where reuse is (64-bit, fuelled, no ARC: the runtime has it)
            BuildStrings -> let p=if optReuse opts then buildStrings before else before
                            in (p,optimizedSignatures state,["string pieces: "++n | (n,b)<-M.toList p, M.lookup n before /= Just b],optReuse opts)
            PairReturns
              | optPairReturns opts ->
                  let width=optProductWidth opts
                      (stored,notes)=storeLists products width before
                      (out,ss,ns)=productReturnProgram width stored (optimizedSignatures state)
                  in (out,ss,notes++ns,True)
              | otherwise -> (before,optimizedSignatures state,[],False)
      case verifyPassResult before after sigs of
        Left err -> Left (show pass ++ ": " ++ err)
        Right () -> Right (OptimizedCore after sigs
          (optimizationReports state ++ [PassReport pass enabled notes])
          (let (early,late)=optimizationReshaped state
               changed=M.keysSet (M.differenceWith (\new old->if new==old then Nothing else Just new) after before)
           in if not enabled || pass `elem` [NormalizeForReuse,BuildStrings] then (early,late)
              else (early,late `S.union` changed)),
          facts)

-- Passes may add private functions, but must retain existing entry arities.
-- Workers record representations at creation time: check their names and
-- parameter counts instead of guessing those representations after rewriting.
verifyPassResult :: Prog -> Prog -> ScalarSignatures -> Either String ()
verifyPassResult before after sigs = do
  mapM_ retained (M.toList before)
  mapM_ parameters (M.toList after)
  mapM_ worker (M.toList sigs)
  where
    retained (n,(ps,_)) = case M.lookup n after of
      Nothing -> Left ("removed function " ++ n)
      Just (qs,_) -> unless (length ps == length qs) (Left ("changed entry arity of " ++ n))
    parameters (n,(ps,_)) = unless (length ps == S.size (S.fromList ps))
      (Left ("duplicate parameters in " ++ n))
    worker (n,(ks,_)) = do
      unless (internalWorker n) (Left ("scalar signature on non-worker " ++ n))
      case M.lookup n after of
        Nothing -> Left ("signature without worker " ++ n)
        Just (ps,_) -> unless (length ps == length ks) (Left ("worker signature arity for " ++ n))

-- An interpolation or (+) chain becomes one runtime call over a tuple of
-- its pieces (with adjacent string literals folded at compile time): one
-- String and one copy, where the chain made a String per piece and copied
-- the front again at every step. str comes off each piece when calling
-- $strcatT: the runtime renders a non-String piece as str would (a float
-- piece is already its String: Infer's str! sites). Three or four pieces
-- are the arguments of $strcat3 / $strcat4 instead: no tuple is allocated.
buildStrings :: Prog -> Prog
buildStrings=M.map (\(ps,b)->(ps,buildStringsIn b))

-- one body
buildStringsIn :: Core -> Core
buildStringsIn b0=if hasStrcat b0 then go b0 else b0
  where
    go e=case collectChain e of
      Just (ticks, leaves) ->
        let folded = foldLits (map go leaves)
            built = case folded of
              [x] -> x
              [a, b] -> CApp (CApp (CVar "strcat") a) b
              xs@[_, _, _] -> foldl CApp (CVar "$strcat3") (map unstr xs)
              xs@[_, _, _, _] -> foldl CApp (CVar "$strcat4") (map unstr xs)
              xs -> CApp (CVar "$strcatT") (CMk (tupleTid (length xs)) 0 (map unstr xs))
        in wrapFuel ticks built
      Nothing -> case e of
        CApp f a -> CApp (go f) (go a)
        CLet k a b -> CLet k (go a) (go b)
        CIf c a b -> CIf (go c) (go a) (go b)
        CMk t v fs -> CMk t v (map go fs)
        CProj k a -> CProj k (go a)
        CTagEq t v a -> CTagEq t v (go a)
        CLam qs b -> CLam qs (go b)
        _ -> e
    -- most functions build no string: leave them untouched (no copy)
    hasStrcat x=case x of
      CApp (CApp (CVar "strcat") _) _ -> True
      CApp f a -> hasStrcat f || hasStrcat a
      CLet _ a b -> hasStrcat a || hasStrcat b
      CIf c a b -> hasStrcat c || hasStrcat a || hasStrcat b
      CMk _ _ fs -> any hasStrcat fs
      CProj _ a -> hasStrcat a
      CTagEq _ _ a -> hasStrcat a
      CLam _ b -> hasStrcat b
      _ -> False
    isFuel (CApp (CVar "$fuel") (CInt _)) = True
    isFuel _ = False
    stripFuel (CLet k a rest) | isFuel a, not (occurs k rest) =
      let (ts, core) = stripFuel rest in ((k, a) : ts, core)
    stripFuel x = ([], x)
    wrapFuel ts body = foldr (\(k, a) acc -> CLet k a acc) body ts
    -- Collect a strcat chain, stepping through $fuel ticks and single-use
    -- let bindings produced by inlining Str.+ (fn a b -> strcat a b).
    -- Leading non-strcat lets from the leftmost RHS may hoist outside the
    -- combined call when their binder does not occur in the continuation.
    collectChain e = case stripFuel e of
      (ts, CApp (CApp (CVar "strcat") a) b) ->
        let (tsA, lsA) = chainArg a
            (tsB, lsB) = chainArg b
            ls = lsA ++ lsB
        in if length ls >= 3 || hasAdjLits ls
           then Just (ts ++ tsA ++ tsB, ls)
           else Nothing
      (ts, CLet k rhs body)
        | not (isFuel rhs),
          Just (tsR, lsR) <- chainFromRhs rhs,
          all (\(b, _) -> not (occurs b body)) tsR,
          Just (tsB, lsB) <- consumeLeft k body ->
            let ls = lsR ++ lsB
            in if length ls >= 3 || hasAdjLits ls
               then Just (ts ++ tsR ++ tsB, ls)
               else Nothing
      _ -> Nothing
    chainArg x = case stripFuel x of
      (ts, CApp (CApp (CVar "strcat") a) b) ->
        let (tsA, lsA) = chainArg a
            (tsB, lsB) = chainArg b
        in (ts ++ tsA ++ tsB, lsA ++ lsB)
      (ts, CLet k rhs body)
        | not (isFuel rhs),
          Just (tsR, lsR) <- chainFromRhs rhs,
          all (\(b, _) -> not (occurs b body)) tsR,
          Just (tsB, lsB) <- consumeLeft k body ->
            (ts ++ tsR ++ tsB, lsR ++ lsB)
      _ -> ([], [x])
    chainFromRhs rhs = case stripFuel rhs of
      (ts, CApp (CApp (CVar "strcat") a) b) ->
        let (tsA, lsA) = chainArg a
            (tsB, lsB) = chainArg b
        in Just (ts ++ tsA ++ tsB, lsA ++ lsB)
      (ts, CLet k r1 b1)
        | not (isFuel r1),
          Just (ts1, ls1) <- chainFromRhs r1,
          all (\(b, _) -> not (occurs b b1)) ts1,
          Just (ts2, ls2) <- consumeLeft k b1 ->
            Just (ts ++ ts1 ++ ts2, ls1 ++ ls2)
      -- Hoist a leading non-strcat let only when its RHS is a value.
      -- An effectful or trapping r1 would otherwise run before earlier
      -- strcat pieces, which become arguments of the combined $strcatT.
      (ts, CLet k r1 b1)
        | not (isFuel r1),
          isValue r1,
          Just (ts2, ls2) <- chainFromRhs b1 ->
            Just (ts ++ ((k, go r1) : ts2), ls2)
      _ -> Nothing
    isValue x = case x of
      CVar _ -> True
      CInt _ -> True
      CStr _ -> True
      CLam _ _ -> True
      _ -> False
    consumeLeft k body = case stripFuel body of
      (ts, CApp (CApp (CVar "strcat") (CVar v)) b) | v == k, not (occurs k b) ->
        let (tsB, lsB) = chainArg b in Just (ts ++ tsB, lsB)
      (ts, CLet k2 rhs2 rest2)
        | not (isFuel rhs2), not (occurs k rest2),
          Just (tsR, lsR) <- consumeLeft k rhs2,
          all (\(b, _) -> not (occurs b rest2)) tsR,
          Just (tsRest, lsRest) <- consumeLeft k2 rest2 ->
            Just (ts ++ tsR ++ tsRest, lsR ++ lsRest)
      _ -> Nothing
    foldLits (CStr a : CStr b : rest) = foldLits (CStr (a ++ b) : rest)
    foldLits (x : rest) = x : foldLits rest
    foldLits [] = []
    hasAdjLits (CStr _ : CStr _ : _) = True
    hasAdjLits (_ : rest) = hasAdjLits rest
    hasAdjLits [] = False
    unstr (CApp (CVar "str") x)=x
    unstr x=x
    -- runtime/fpr.h: Tup2 4, Tup3 5, Tup4..Tup8 10..14, wider T_TUPN + n
    tupleTid n | n==2=4 | n==3=5 | n<=8=n+6 | otherwise=tupWideBase+n
