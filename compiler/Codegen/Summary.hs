-- Codegen.Summary: the checked facts of one function that the SSA passes
-- and the verifier share (pipeline consolidation Step 7, P1:
-- docs/2026-12-07-PIPELINE-STEP-7-SHARED-SUMMARIES.md).
--
-- A Summary is made only by `summarize` and `carry`, so its facts are always
-- those of the function it holds. Every field is lazy: a consumer that reads
-- no fact pays for none.
--
-- Invalidation is explicit. A pass that answers a new function hands it to
-- `carry` with the summary it started from. The flow facts depend on the
-- control-flow shape (its entry, its blocks in order, how each block
-- ends and where it goes), so `carry` compares the two shapes: the same
-- shape keeps the facts, any other shape drops all of them. The comparison
-- is the check; a pass never asserts that it preserved anything.
module Codegen.Summary
  ( Summary, summarize, carry, kept,
    summaryFn, summaryFlow, summaryLoops, summaryCyclic, summaryCycleBlocks, summaryBlocks, definitionBlocks, instructionDefs, useCount ) where
import Codegen.ControlFlow
import Codegen.IR
import qualified Data.Set as S
import Data.List (foldl')
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M

data Summary = Summary
  { summaryFn :: Fn,
    shape :: Shape,
    -- successors, predecessors, reachability, dominators
    summaryFlow :: Flow,
    -- natural loops, with their preheaders
    summaryLoops :: [NaturalLoop],
    -- a cycle reachable from the entry, reducible or not
    summaryCyclic :: Bool,
    -- All blocks on a cycle, including disconnected components.
    summaryCycleBlocks :: S.Set BId,
    bodyFacts :: BodyFacts }

-- These indexes depend on the actual instructions, parameters and operands.
-- Replacing them together on an edit prevents a stale index from surviving
-- a change that leaves the control-flow shape intact. Each index is lazy.
data BodyFacts = BodyFacts
  { operandUses :: IM.IntMap Int,
    operations :: M.Map VId Op,
    homes :: M.Map VId BId,
    blocks :: M.Map BId Block }

indexBody :: Fn -> BodyFacts
indexBody fn = BodyFacts (countOperands fn)
  (M.fromList [(v,op) | b <- fnBlocks fn, Instr (Just (v,_)) op <- bInstrs b])
  (M.fromList [(v,bId b) | b <- fnBlocks fn, (v,_) <- blockDefs b])
  (M.fromList [(bId b,b) | b <- fnBlocks fn])

-- Block parameters have a home but no defining operation.
instructionDefs :: Summary -> M.Map VId Op
instructionDefs = operations . bodyFacts

definitionBlocks :: Summary -> M.Map VId BId
definitionBlocks = homes . bodyFacts

summaryBlocks :: Summary -> M.Map BId Block
summaryBlocks = blocks . bodyFacts

-- Operand counts include terminators and repeated operands. Even an edit
-- preserving control flow can change them. The simplifier retains the entire
-- summary for a no-op pass; carry invalidates this lazy field after an edit.
countOperands :: Fn -> IM.IntMap Int
countOperands = foldl' block IM.empty . fnBlocks
  where
    block counts b = foldl' add (foldl' instr counts (bInstrs b)) (termUses (bTerm b))
    instr counts (Instr _ op) = foldl' add counts (opUses op)
    add counts (VId v) = IM.insertWith (+) v 1 counts

useCount :: Summary -> VId -> Int
useCount summary (VId v) = IM.findWithDefault 0 v (operandUses (bodyFacts summary))

-- Flow depends on the entry and, for each block in order, its id, whether
-- it ends in a plain jump (a preheader is one), and its successors.
type Shape = (BId, [(BId, Bool, [BId])])

shapeOf :: Fn -> Shape
shapeOf fn = (fnEntry fn, [(bId b, plain (bTerm b), map fst (termSuccs (bTerm b))) | b <- fnBlocks fn])
  where plain t = case t of TBr {} -> True; _ -> False

summarize :: Fn -> Summary
summarize fn = summarizeShape fn (shapeOf fn)

summarizeShape :: Fn -> Shape -> Summary
summarizeShape fn sh = Summary fn sh flow (naturalLoops fn flow) hasReachableCycle cycles (indexBody fn)
  where
    flow = analyze fn
    cycles = cycleBlocks [(n,ts) | (n,_,ts) <- snd sh]
    hasReachableCycle = not (S.null cycles) && not (S.disjoint cycles (reachable flow))

-- Flow facts survive edits that preserve the shape. Every edit invalidates
-- body indexes.
carry :: Summary -> Fn -> Summary
carry old fn
  | sh == shape old = old {summaryFn = fn, shape = sh, bodyFacts = indexBody fn}
  | otherwise = summarizeShape fn sh
  where sh = shapeOf fn

-- whether `carry old fn` keeps the flow facts (for tests and counts)
kept :: Summary -> Fn -> Bool
kept old fn = shapeOf fn == shape old
