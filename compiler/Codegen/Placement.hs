-- Codegen.Placement: where a function's obligations to the runtime sit.
--
-- An FP-RISC function owes the scheduler a fuel tick per entry and the
-- stack a headroom check per frame; Codegen.Expression emits both at the entry,
-- and an inlined callee brings its entry tick with it (Inline.hs,
-- Core.Typed.Inline). This module is the one place that moves or removes
-- such obligations. It runs inside lowering, after Codegen.LoopOptimize and
-- before the evaluator/simplifier boundary, so the evaluator's oracle and
-- the backends see the same ticks and Codegen.Simplify keeps its rule that
-- it never touches one (docs/2026-11-07-CHECK-PLACEMENT-AND-TYPED-LOWERING.md,
-- change 1, slice 1).
--
-- One decision lives here today, the batched fuel tick (until 7 November
-- 2026 Core.Opt.Ticks on erased Core; FPR_NO_TICK_BATCH=1 rolls it back).
-- A recursive function, one with a natural loop or a direct call to
-- itself, keeps the ticks that make every cycle tick: its entry's, and the
-- ones LoopForm leaves on the back edges of a formed loop. The ticks of the
-- callees inlined into its body go when the body is bounded. Every
-- iteration and every activation still charges one unit, and the work
-- between two ticks stays bounded by the body: an inlined callee is
-- non-recursive, and a call that was not inlined ticks at its own entry.
-- A non-recursive function keeps every tick, so fuel still counts calls.
--
-- A function and its return twins (`$worker.retN.NAME`, and the variant
-- twin `$worker.retN.$variant.NAME`: Core.Typed.ProductReturns,
-- Core.Typed.VariantReturns) are one function answering two ways. A
-- recursive call the twins pass redirects goes from the function to its
-- twin, so a call of the twin is a call of the function itself here.
module Codegen.Placement (EntryChecks(..), entryChecks, checkOps, entryObligations, fuelTick, placeTicks, placeTicksWith, tickBodyBound) where

import Codegen.ControlFlow
import Codegen.Summary
import Codegen.IR
import Codegen.Policy
import Data.Char (isDigit)
import Data.List (stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Frame layout may discharge a shallow entry later. At CFG construction
-- ordinary functions and generated kernels owe the same ordered checks.
data EntryChecks = StackAndFuel | StackOnly | FuelOnly deriving (Eq,Ord,Show)

entryChecks :: Policy -> Maybe EntryChecks
entryChecks policy = case (polStackCheck policy /= StackStatic, polFuel policy) of
  (True, True) -> Just StackAndFuel
  (True, False) -> Just StackOnly
  (False, True) -> Just FuelOnly
  (False, False) -> Nothing

checkOps :: EntryChecks -> [Op]
checkOps StackAndFuel = [OStackCheck, OSafepoint]
checkOps StackOnly = [OStackCheck]
checkOps FuelOnly = [OSafepoint]

entryObligations :: Policy -> [Op]
entryObligations = maybe [] checkOps . entryChecks

fuelTick :: Policy -> [Op]
fuelTick policy = [OSafepoint | polFuel policy]

-- The body bound the batched tick had on Core (Core.Opt.Ticks, 1024 Core
-- nodes, the scalar workers' bound), now in IR instructions and
-- terminators: a larger body keeps its inlined ticks and the work between
-- two ticks with them.
tickBodyBound :: Int
tickBodyBound = 1024

placeTicks :: Policy -> Fn -> Fn
placeTicks policy = placeTicksWith policy . summarize

-- with the function's shared facts (Codegen.Summary)
placeTicksWith :: Policy -> Summary -> Fn
placeTicksWith policy summary
  | not (polFuel policy && polTickBatch policy) = fn
  -- nothing to place: no tick beyond the entry's (the CFG analysis below is
  -- paid only by functions that inlined a callee)
  | not (any (\b -> any isTick (drop (if bId b == fnEntry fn then length (takeWhile isCheck (bInstrs b)) else 0) (bInstrs b))) blocks) = fn
  -- Lower's only loops are self tail calls (a jump to the entry) and the
  -- loops LoopForm makes of them; the CFG analysis is paid only when one of
  -- those shapes, or a direct self call, is present
  | not (selfCall || jumpsToEntry || polEarlyLoops policy) = fn
  | not recursive || size > tickBodyBound = fn
  | S.null (cycleBlocks uncharged) = fn {fnBlocks = stripped}
  | otherwise = fn
  where
    fn = summaryFn summary
    blocks = fnBlocks fn
    loops = summaryLoops summary
    jumpsToEntry = or [target == fnEntry fn | b <- blocks, (target, _) <- termSuccs (bTerm b)]
    self c = family (calleeName c) == family (fnName fn)
    callees op = case op of OCall c _ -> [c]; OCallProduct c _ -> [c]; _ -> []
    selfCall = or ([self c | b <- blocks, Instr _ op <- bInstrs b, c <- callees op]
                   ++ [self c | b <- blocks, TTailCall c _ <- [bTerm b]])
    recursive = not (null loops) || selfCall
    size = sum [length (bInstrs b) + 1 | b <- blocks]
    isTick (Instr _ OSafepoint) = True
    isTick _ = False
    isCheck (Instr _ op) = op == OStackCheck || op == OSafepoint
    -- the back edges LoopForm ticks: those of a loop whose header is not
    -- the entry (a loop through the entry ticks in the entry's prefix)
    latches = S.unions [loopLatches l | l <- loops, loopHeader l /= fnEntry fn]
    -- the positions a block keeps: the entry's leading checks, a latch's
    -- closing tick
    structural b
      | bId b == fnEntry fn = S.fromList [0 .. length (takeWhile isCheck (bInstrs b)) - 1]
      | S.member (bId b) latches, not (null (bInstrs b)), isTick (last (bInstrs b)) = S.singleton (length (bInstrs b) - 1)
      | otherwise = S.empty
    strip b = b {bInstrs = [i | (k, i) <- zip [0 :: Int ..] (bInstrs b), not (isTick i) || S.member k (structural b)]}
    stripped = map strip blocks
    -- A header may have several latches, and a natural loop can contain
    -- another cycle. Removing every charging block must break every cycle,
    -- including cycles entered after the entry block's own tick.
    uncharged = [(bId b, map fst (termSuccs (bTerm b))) | b <- stripped,
      S.member (bId b) (reachable (summaryFlow summary)), not (any (\(Instr _ op) -> charges op) (bInstrs b))]
    charges op = case op of OSafepoint -> True; OSafepointN n -> n > 0; _ -> False

-- the function a return twin answers for; any other name is its own
family :: String -> String
family name = case stripPrefix "$worker.ret" name of
  Just rest | (_ : _, '.' : inner) <- span isDigit rest, not (null inner) ->
    maybe inner id (stripPrefix "$variant." inner)
  _ -> name
