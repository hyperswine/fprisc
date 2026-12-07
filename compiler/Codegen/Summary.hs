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
    summaryFn, summaryEntrySignature, summaryFlow, summaryOrder, pruneUnreachable, mergeLinearEdge, summaryLoops, summaryCyclic, summaryCycleBlocks, summaryBlocks, incomingArguments, liveIncomingArguments, valueTypes, nextValue, nextBlock, definitionBlocks, instructionDefs, useCount ) where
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
    summaryOrder :: [BId], -- reverse postorder in terminator successor order
    -- natural loops, with their preheaders
    summaryLoops :: [NaturalLoop],
    -- a cycle reachable from the entry, reducible or not
    summaryCyclic :: Bool,
    -- All blocks on a cycle, including disconnected components.
    summaryCycleBlocks :: S.Set BId,
    nextBlock :: Int,
    bodyFacts :: BodyFacts }

-- These indexes depend on the actual instructions, parameters and operands.
-- Replacing them together on an edit prevents a stale index from surviving
-- a change that leaves the control-flow shape intact. Each index is lazy.
data BodyFacts = BodyFacts
  { bodyEntrySignature :: Maybe ([Ty],Ty),
    operandUses :: IM.IntMap Int,
    operations :: M.Map VId Op,
    homes :: M.Map VId BId,
    types :: M.Map VId Ty,
    nextValueNumber :: Int,
    incoming :: M.Map BId [(BId,[VId])],
    blocks :: M.Map BId Block }

indexBody :: Fn -> BodyFacts
indexBody fn = BodyFacts (entrySignature fn) (countOperands fn)
  (M.fromList [(v,op) | b <- fnBlocks fn, Instr (Just (v,_)) op <- bInstrs b])
  (M.fromList [(v,bId b) | b <- fnBlocks fn, (v,_) <- blockDefs b])
  (M.fromList (concatMap blockDefs (fnBlocks fn)))
  (1 + maximum (0 : [n | b <- fnBlocks fn, (VId n,_) <- blockDefs b]))
  (M.fromListWith (++) [(target,[(bId b,args)]) | b <- fnBlocks fn, (target,args) <- termSuccs (bTerm b)])
  (M.fromList [(bId b,b) | b <- fnBlocks fn])

summaryEntrySignature :: Summary -> Maybe ([Ty],Ty)
summaryEntrySignature = bodyEntrySignature . bodyFacts

valueTypes :: Summary -> M.Map VId Ty
valueTypes = types . bodyFacts

nextValue :: Summary -> Int
nextValue = nextValueNumber . bodyFacts

-- Block parameters have a home but no defining operation.
instructionDefs :: Summary -> M.Map VId Op
instructionDefs = operations . bodyFacts

definitionBlocks :: Summary -> M.Map VId BId
definitionBlocks = homes . bodyFacts

-- Parallel edges may carry different arguments even with the same target.
-- Operand edits invalidate this index even when the control-flow shape survives.
incomingArguments :: Summary -> M.Map BId [(BId,[VId])]
incomingArguments = incoming . bodyFacts

liveIncomingArguments :: Summary -> M.Map BId [(BId,[VId])]
liveIncomingArguments summary = M.map (filter (\(source,_) -> S.member source live)) (incomingArguments summary)
  where live = reachable (summaryFlow summary)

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

-- Reachability is transitive. Removing every unreachable block in one
-- filter preserves the original order and cannot orphan another block.
pruneUnreachable :: Summary -> Fn
pruneUnreachable summary = fn {fnBlocks = filter ((`S.member` live) . bId) (fnBlocks fn)}
  where
    fn = summaryFn summary
    live = reachable (summaryFlow summary)

-- Splice the first eligible unconditional edge in source order. Its target
-- has one incoming edge, so the actual arguments dominate every use of the
-- removed parameters. Keep effects and traps in their original order.
mergeLinearEdge :: (BId -> BId -> Bool) -> Summary -> Maybe (BId,BId,Fn)
mergeLinearEdge eligible summary = case candidates of
  [] -> Nothing
  (source,target,args):_ ->
    let aliases = M.fromList (zip (map fst (bParams target)) args)
        use v = M.findWithDefault v v aliases
        rewrite block
          | M.null aliases = block
          | otherwise = block { bInstrs = [Instr d (mapOpUses use op) | Instr d op <- bInstrs block],
                                bTerm = mapTermUses use (bTerm block) }
        joined = source {bInstrs = bInstrs source ++ bInstrs target, bTerm = bTerm target}
        blocks = [rewrite (if bId b == bId source then joined else b) | b <- fnBlocks fn, bId b /= bId target]
    in Just (bId source,bId target,fn {fnBlocks = blocks})
  where
    fn = summaryFn summary
    incoming = edgeCounts (summaryFlow summary)
    candidates = [(b,target,args) | b <- fnBlocks fn, TBr next args <- [bTerm b],
                   eligible (bId b) next, next /= bId b, next /= fnEntry fn,
                   M.lookup next incoming == Just 1, Just target <- [M.lookup next (summaryBlocks summary)],
                   length (bParams target) == length args]

summarize :: Fn -> Summary
summarize fn = summarizeShape fn (shapeOf fn)

summarizeShape :: Fn -> Shape -> Summary
summarizeShape fn sh@(Shape _ rows) = Summary fn sh flow order (naturalLoops flow) hasReachableCycle cycles (1 + maximum (0 : [n | (BId n,_,_) <- rows])) (indexBody fn)
  where
    (flow,order) = analyzeShapeWithOrder sh
    cycles = cycleBlocks [(n,ts) | (n,_,ts) <- rows]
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
