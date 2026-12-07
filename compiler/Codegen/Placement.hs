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
module Codegen.Placement (EntryChecks(..), planBlockEntry, checkOps, isEntryCheck, entryObligations, fuelTick, placeTicks, placeTicksWith, tickBodyBound) where

import Control.Monad (forM_,unless)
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

isEntryCheck :: Op -> Bool
isEntryCheck op = op `elem` checkOps StackAndFuel

entryObligations :: Policy -> [Op]
entryObligations = maybe [] checkOps . entryChecks

-- Only the obligations inserted for this entry belong to its prologue.
-- Adjacent inlined calls can have additional ticks at the same position.
planBlockEntry :: Policy -> Bool -> [Instr] -> Either String (Maybe EntryChecks, [Instr])
planBlockEntry policy isEntry instructions = do
  let checks = if isEntry then entryChecks policy else Nothing
      required = maybe [] checkOps checks
  body <- maybe (Left "entry disagrees with the profile stack/fuel obligations") Right
            (stripPrefix (map (Instr Nothing) required) instructions)
  forM_ body $ \(Instr _ op) -> case op of
    OStackCheck -> Left "misplaced stack check"
    OSafepoint -> requireFuel
    OSafepointN _ -> requireFuel
    _ -> Right ()
  pure (checks, body)
  where requireFuel = unless (polFuel policy) (Left "a no-fuel profile contains a safepoint")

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
  | not (or [any isTick body | (_,_,body) <- parts]) = fn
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
    selfCall = any (any self . blockCallees) blocks
    recursive = not (null loops) || selfCall
    size = sum [length (bInstrs b) + 1 | b <- blocks]
    isTick (Instr _ OSafepoint) = True
    isTick _ = False
    splitPrefix b
      | bId b == fnEntry fn = span (\(Instr _ op) -> isEntryCheck op) (bInstrs b)
      | otherwise = ([], bInstrs b)
    -- Protect the entry prefix and the closing tick of each non-entry
    -- latch. A latch that is the entry follows the entry-prefix rule.
    latches = S.unions [loopLatches l | l <- loops, loopHeader l /= fnEntry fn]
    parts = [(b, prefix, body) | b <- blocks, let (prefix, body) = splitPrefix b]
    stripped = [b {bInstrs = prefix ++ trim body} | (b, prefix, body) <- parts,
      let keepClosing = bId b /= fnEntry fn && S.member (bId b) latches
          trim [] = []
          trim [i] | keepClosing = [i]
          trim (i:is) | isTick i = trim is
                      | otherwise = i : trim is]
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
