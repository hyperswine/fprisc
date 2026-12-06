-- Ordered Core transformations and their ABI metadata. A result can only be
-- obtained through the checked driver; consumers cannot pair a program with
-- signatures from another stage. This is a structural check, not Core typing.
module Core.Opt.Pipeline
  (OptimizationOptions(..), CorePass(..), PassReport(..), OptimizedCore,
   optimizeCore, optimizedProgram, optimizationNotes,
   optimizationReports, verifyPassResult, buildStringsIn) where
import Core.Syntax
import Core.Opt.Normalize (normIn)
import Control.Monad (foldM, unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Compiler.DataLayout (tupWideBase)

-- `optReuse`: the target has the runtime's string building and the cells
-- typed reuse writes (64-bit, fuelled, no ARC); `optNormalize`: let
-- normalization runs with it.
data OptimizationOptions = OptimizationOptions
  { optNormalize :: Bool, optReuse :: Bool }
  deriving (Eq, Show)

-- What is left of the erased optimizer: the two rewrites the typed plan
-- makes itself (Codegen.LowerTyped), for the Core that is still lowered
-- from its erased form. Scalar workers, local products and packs, variant
-- and product returns, constructor reuse, consuming workers, list spines
-- and owned maps are made on checked code (Core.Typed.*); see
-- docs/2026-12-07-PIPELINE-STEP-6-ERASED-PASSES.md.
data CorePass = NormalizeForReuse | BuildStrings
  deriving (Eq, Show)

data PassReport = PassReport
  { passName :: CorePass, passEnabled :: Bool, passNotes :: [String] }
  deriving (Eq, Show)

data OptimizedCore = OptimizedCore Prog [PassReport]

optimizedProgram :: OptimizedCore -> Prog
optimizedProgram (OptimizedCore p _) = p

optimizationReports :: OptimizedCore -> [PassReport]
optimizationReports (OptimizedCore _ reports) = reports

optimizationNotes :: OptimizedCore -> [String]
optimizationNotes = concatMap passNotes . optimizationReports

optimizeCore :: OptimizationOptions -> Prog -> Either String OptimizedCore
optimizeCore opts input = do
  verifyPassResult input input
  foldM run (OptimizedCore input []) [NormalizeForReuse, BuildStrings]
  where
    run state pass = do
      let before = optimizedProgram state
          (after,notes,enabled) = case pass of
            NormalizeForReuse ->
              let enabled = optReuse opts && optNormalize opts
                  p = if enabled then M.map (\(ps,b)->(ps,normIn (S.fromList ps) b)) before else before
              in (p,[],enabled)
            -- strcat chains into one call over a tuple of the pieces; on
            -- where reuse is (64-bit, fuelled, no ARC: the runtime has it)
            BuildStrings -> let p=if optReuse opts then buildStrings before else before
                            in (p,["string pieces: "++n | (n,b)<-M.toList p, M.lookup n before /= Just b],optReuse opts)
      case verifyPassResult before after of
        Left err -> Left (show pass ++ ": " ++ err)
        Right () -> Right (OptimizedCore after (optimizationReports state ++ [PassReport pass enabled notes]))

-- A pass must retain existing entry arities.
verifyPassResult :: Prog -> Prog -> Either String ()
verifyPassResult before after = do
  mapM_ retained (M.toList before)
  mapM_ parameters (M.toList after)
  where
    retained (n,(ps,_)) = case M.lookup n after of
      Nothing -> Left ("removed function " ++ n)
      Just (qs,_) -> unless (length ps == length qs) (Left ("changed entry arity of " ++ n))
    parameters (n,(ps,_)) = unless (length ps == S.size (S.fromList ps))
      (Left ("duplicate parameters in " ++ n))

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
