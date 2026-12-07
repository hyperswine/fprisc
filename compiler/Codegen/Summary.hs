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
    summaryFn, summaryFlow, summaryLoops, summaryCyclic, useCount ) where
import Codegen.ControlFlow
import Codegen.IR
import Data.List (foldl')
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Summary = Summary
  { summaryFn :: Fn,
    shape :: Shape,
    -- successors, predecessors, reachability, dominators
    summaryFlow :: Flow,
    -- natural loops, with their preheaders
    summaryLoops :: [NaturalLoop],
    -- a cycle reachable from the entry, reducible or not
    summaryCyclic :: Bool,
    operandUses :: IM.IntMap Int }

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
useCount summary (VId v) = IM.findWithDefault 0 v (operandUses summary)

-- Flow depends on the entry and, for each block in order, its id, whether
-- it ends in a plain jump (a preheader is one), and its successors.
type Shape = (BId, [(BId, Bool, [BId])])

shapeOf :: Fn -> Shape
shapeOf fn = (fnEntry fn, [(bId b, plain (bTerm b), map fst (termSuccs (bTerm b))) | b <- fnBlocks fn])
  where plain t = case t of TBr {} -> True; _ -> False

summarize :: Fn -> Summary
summarize fn = Summary fn sh flow (naturalLoops fn flow) (cyclic sh) (countOperands fn)
  where
    sh = shapeOf fn
    flow = analyze fn

-- Flow facts survive edits that preserve the shape. Every edit invalidates
-- operand counts.
carry :: Summary -> Fn -> Summary
carry old fn
  | sh == shape old = old {summaryFn = fn, shape = sh, operandUses = countOperands fn}
  | otherwise = summarize fn
  where sh = shapeOf fn

-- whether `carry old fn` keeps the flow facts (for tests and counts)
kept :: Summary -> Fn -> Bool
kept old fn = shapeOf fn == shape old

cyclic :: Shape -> Bool
cyclic (entry, blocks) = go S.empty S.empty [(entry, False)]
  where
    succs = M.fromList [(b, ts) | (b, _, ts) <- blocks]
    go _ _ [] = False
    go done onPath ((b, leaving) : rest)
      | leaving = go (S.insert b done) (S.delete b onPath) rest
      | S.member b onPath = True
      | S.member b done = go done onPath rest
      | otherwise = let next = M.findWithDefault [] b succs
                    in any (`S.member` onPath) next || go done (S.insert b onPath) ([(n, False) | n <- next, S.notMember n done] ++ (b, True) : rest)
