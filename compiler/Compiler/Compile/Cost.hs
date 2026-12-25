-- Compiler.Compile.Cost -- resource-equation checking, --cost reporting,
-- the text of `@f.cost`, and target manifest budget judgement for the native
-- compile driver.
module Compiler.Compile.Cost (runCostAnalysis, publishedCosts) where

import Compiler.CommandLine (CompileArguments (..))
import qualified Compiler.Editor as Editor
import Control.Monad (unless, when)
import Core.Syntax (Core (..), Prog)
import qualified Cost
import Data.List (intercalate, isPrefixOf, nub)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Frontend.Paths (CostText (..), notAnalysed)
import Frontend.Syntax (SExpr (..))
import Manifest (Manifest (..), renderNs)
import qualified Precond
import qualified Resource.Analysis as Resource
import qualified Resource.SmallInt as SmallInt
import qualified Resource.Traps as Traps

runCostAnalysis
  :: Editor.Report
  -> CompileArguments
  -> Maybe Manifest
  -> Precond.PreTable
  -> S.Set String -- ^ rootBinds
  -> (String -> Bool) -- ^ whether the compiled module defines a name
  -> ([String] -> [String]) -- ^ anchored
  -> Traps.Traps
  -> Prog
  -> Resource.Analysis
  -> IO ()
runCostAnalysis report opts manifest preTab rootBinds owns anchored traps costProg analysis = do
  let pretty n = Cost.prettyCost . Resource.sourced analysis n
      prims = maybe M.empty mPrims manifest
      declared = Resource.declarations analysis
      declErrs = Resource.declarationErrors analysis
      verifiedSizes = Resource.sizes analysis
      eqs = Resource.equations analysis
      rootNames = [n | n <- S.toList rootBinds, M.member n costProg]
      priceW g = fst <$> M.lookup g prims
      priceA g = snd <$> M.lookup g prims
      -- Read only for a report or a commit: a build accepts a conditional
      -- bound, so it never asks what the bound assumes.
      assumedFor = reliance analysis (S.union rootBinds (M.keysSet declared))
      verdicts =
        [ (n, kind, derivedC', declC, verdict)
          | (n, d) <- M.toList declared,
            Just (Cost.CostEq w a l _, _) <- [M.lookup n eqs],
            (kind, derivedC, Just declC, price) <- [("work", w, Cost.dWork d, priceW), ("alloc", a, Cost.dAlloc d, priceA), ("live", l, Cost.dLive d, priceA)],
            let derivedC' = Cost.resolvePrims price derivedC
                verdict = case Cost.coefsIn declC of
                  [] -> Cost.checkBoundsUnderWith (nonnegativeInputs n) (renamerFor n) derivedC' declC
                  ks -> Cost.Unproved ["coefficient " ++ k ++ " (bind it in a manifest: --manifest=FILE)" | k <- ks]
        ]
      nonnegativeInputs n = S.fromList
        [ p | (p, Just (v, predicate)) <- zip
                (fst (M.findWithDefault ([], CErr "") n costProg))
                (M.findWithDefault [] n preTab),
              Precond.entails (Precond.conjuncts predicate) (SBin ">=" (SVar v) (SInt 0))
        ]
      renamerFor = Resource.sourced analysis
      stated (n, kind, d, c, v) = (n, kind, d, c, Cost.assuming (assumedFor kind n) v)
      conditional (_, _, _, _, v) = case v of Cost.Conditional _ -> True; _ -> False
      failed = [v | v@(_, _, _, _, verdict) <- verdicts, verdict /= Cost.Proven]
      -- an importer reads a committed bound without seeing the assumption
      unmet = if oCommitted opts then filter conditional (map stated [v | v@(n, _, _, _, _) <- verdicts, owns n]) else []
      renderV (n, kind, d, c, v) =
        n ++ ": declared " ++ kind ++ " <= " ++ pretty n c
          ++ "   derived " ++ pretty n d ++ "   " ++ Cost.renderVerdict v
      noteOf = reservations assumedFor traps

  when (oCost opts) $ do
    putStrLn "cost (work in abstract ops; alloc in requested cell bytes; live where it differs; ω = opaque):"
    mapM_ putStrLn (Cost.renderReport (Resource.sourced analysis) noteOf (M.map fst eqs) (M.keysSet (M.filter (\d -> Cost.dLive d /= Nothing) declared)) rootNames)
    unless (null verdicts) $ do
      putStrLn "declared bounds:"
      mapM_ (putStrLn . ("  " ++) . renderV . stated) verdicts
    let sizes = [(n, sz) | (n, d) <- M.toList declared, Just sz <- [Cost.dSize d]]
    unless (null sizes) $ do
      putStrLn "result size candidates (callers use independently verified bounds only):"
      mapM_ (\(n, sz) -> putStrLn ("  " ++ n ++ ": declared size <= " ++ pretty n sz
        ++ case M.lookup n verifiedSizes of
          Nothing -> "   UNPROVED (no result-size lemma; annotation is not used)"
          Just actual -> "   verified size <= " ++ pretty n actual ++ "   "
            ++ Cost.renderVerdict (Cost.checkBoundsUnderWith (nonnegativeInputs n) (renamerFor n) actual sz))) sizes

  let orDash x = if null x then "-" else x
  -- A function with a time budget is a bounded unit: what it can reach is
  -- proved, not checked as it runs (v1.0 semantics §7 rule 3).
  let unmetIn m = M.elems (M.fromList
        [ ((Precond.pnCaller o, Precond.pnCallee o, Precond.pnPred o), Precond.unproved (f ++ " has a time budget") o)
          | f <- M.keys (mBudgets m), f `elem` rootNames, o <- Traps.obligationsFrom traps f ])
  budgetFails <- case manifest of
    Nothing -> pure []
    Just m -> do
      -- One price for every op is not a model of any machine, so a time from
      -- it is an estimate whatever the manifest says of its hardware. PROVEN
      -- is kept for a cycle judgement (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md, G3).
      putStrLn ("target " ++ mName m ++ ": compiler " ++ orDash (mCompiler m) ++ ", runtime " ++ orDash (mRuntime m) ++ ", " ++ orDash (mHardware m) ++ "; " ++ show (fromRational (mNsPerOp m) :: Double) ++ " ns/op, a placeholder: times are estimates")
      unless (null (mAssume m)) $ putStrLn ("assumptions: " ++ intercalate "; " (mAssume m))
      let judge n = case M.lookup n eqs of
            Nothing -> Nothing
            Just (Cost.CostEq w _ _ _, _) ->
              let w' = Cost.resolvePrims priceW w
                  shown = pretty n w'
                  budget = M.lookup n (mBudgets m)
                  -- an estimate may rest on small Ints, and then says so
                  relying = case assumedFor "work" n of
                    [] -> ""
                    ops -> ", while every Int stays small (unbounded Int: " ++ intercalate ", " ops ++ ")"
                  line = case (Cost.evalConst w', Cost.omegas w', budget) of
                    (Just ops, _, Just b) ->
                      let ns = fromIntegral ops * mNsPerOp m
                       in (ns <= b, "work " ++ show ops ++ " ops → " ++ renderNs ns ++ (if ns <= b then "   ESTIMATE (placeholder ns_per_op) within budget " else "   OVER budget ") ++ renderNs b ++ relying)
                    (Just ops, _, Nothing) -> (True, "work " ++ show ops ++ " ops → " ++ renderNs (fromIntegral ops * mNsPerOp m))
                    (Nothing, [], Just b) -> (False, "work <= " ++ shown ++ "   UNPROVED against budget " ++ renderNs b ++ " (parametric: bound the parameters with preconditions)")
                    (Nothing, [], Nothing) -> (True, "work <= " ++ shown ++ "   (parametric; × " ++ show (fromRational (mNsPerOp m) :: Double) ++ " ns)")
                    (Nothing, os, Just b) -> (False, "work <= " ++ shown ++ "   UNPROVED against budget " ++ renderNs b ++ " (opaque: " ++ intercalate ", " os ++ ")")
                    (Nothing, os, Nothing) -> (True, "work <= " ++ shown ++ "   UNPROVED (opaque: " ++ intercalate ", " os ++ ")")
               in Just line
          width = maximum (8 : map length rootNames)
          rows = [(n, l) | n <- rootNames, Just l <- [judge n]]
      mapM_ (\(n, (_, l)) -> putStrLn ("  " ++ n ++ replicate (width - length n) ' ' ++ "  " ++ l)) rows
      let unknownBudgets = [f | f <- M.keys (mBudgets m), f `notElem` rootNames]
      unless (null unknownBudgets) $ putStrLn ("  (budgets for names not in this program: " ++ intercalate ", " unknownBudgets ++ ")")
      pure (anchored (unmetIn m) ++ [n ++ ": " ++ l | (n, (ok, l)) <- rows, not ok])

  unless (null declErrs && null failed && null unmet && null budgetFails) $
    Editor.refusal report "COST: ERRORS" (anchored declErrs ++ map renderV failed ++ map renderV unmet
      ++ ["a committed bound must hold for every Int: give the parameters a range, as in (n : Int | n >= 0 and n <= 1000000), use I32 or I64, or drop the bound" | not (null unmet)]
      ++ budgetFails)

-- The operations on unbounded Ints that the work or the allocation of a
-- function, one of these, assumes to stay small.
reliance :: Resource.Analysis -> S.Set String -> String -> String -> [String]
reliance analysis asked kind n = SmallInt.named (assumes (M.findWithDefault mempty n relied))
  where
    relied = Resource.assumptions analysis asked
    assumes = if kind == "work" then SmallInt.workAssumes else SmallInt.allocAssumes

-- What the bounds of a function do not hold for: Ints that grow, where they
-- assume small ones, and a run that stops itself, since a bound is for one
-- that returns.
reservations :: (String -> String -> [String]) -> Traps.Traps -> String -> [String]
reservations assumed traps n =
  ["while every Int stays small (unbounded Int in " ++ intercalate "; " kinds ++ ")" | not (null kinds)]
    ++ ["not for a run that stops itself (" ++ intercalate ", " sites ++ ")" | not (null sites)]
  where
    kinds = [kind ++ ": " ++ intercalate ", " ops | kind <- ["work", "alloc"], let ops = assumed kind n, not (null ops)]
    sites = SmallInt.named (Traps.sitesFrom traps n)

-- | What `@f.cost` says of each of these functions: the bounds the report
-- above prints, and how far they hold, in the editor's words (Editor.resources).
-- A cost with a part nothing bounds is no bound: its text is left empty, and
-- `assumes` says what the part is.
publishedCosts :: Traps.Traps -> Resource.Analysis -> S.Set String -> M.Map String CostText
publishedCosts traps analysis asked = M.fromSet published asked
  where
    assumed = reliance analysis asked
    published n = case M.lookup n (Resource.equations analysis) of
      Nothing -> notAnalysed
      Just (Cost.CostEq w a _ _, _) ->
        let missing c = map plainly (Cost.omegas c) ++ map ("the coefficient " ++) (Cost.coefsIn c)
            bound c = if null (missing c) then Cost.prettyCost (Resource.sourced analysis n c) else ""
            open = nub (missing w ++ missing a)
            -- a bound that is not there assumes nothing
            smalls kind = if null (missing (if kind == "work" then w else a)) then assumed kind else const []
            status
              | not (null open) = "unknown"
              | any (\kind -> not (null (smalls kind n))) ["work", "alloc"] = "conditional"
              | otherwise = "proved"
            held = if null (missing w) || null (missing a) then reservations smalls traps n else []
         in CostText (bound w) (bound a) status
              (intercalate "; " (["nothing bounds " ++ intercalate ", " open | not (null open)] ++ held))
    -- an opaque term, for a reader without the report's vocabulary
    plainly o = case takeWhile (/= '@') o of
      "?len" -> "the length of a result"
      '?' : _ -> "a function it is given"
      name | "varying-recursive-parameter" `isPrefixOf` name -> "a recursion"
           | otherwise -> name
