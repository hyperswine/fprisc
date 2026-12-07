{-# LANGUAGE LambdaCase #-}
-- Codegen.Split: give the entry block's successors their own copies of the
-- entry values they use (FPR_TYPED_IR_SPLIT_ENTRY,
-- docs/2026-10-22-TYPED-IR-FIB.md).
--
-- The M3 allocator keeps one interval per value.  A parameter that one arm
-- of the entry's branch carries across calls and the other arm only
-- returns (fib: `n < 2` returns n, the other arm calls fib twice) is then a
-- call-crossing value everywhere, so it sits in a callee-saved register
-- from the entry on and both arms pay its save and restore.  This pass
-- splits such values at the entry's branch: for every block B whose only
-- predecessor edge comes from the entry block, each entry value that the
-- region B dominates carries across a call becomes a new parameter of B,
-- passed on that edge, and the uses inside that region are renamed.
-- Values the region does not carry across a call are left alone: a split
-- would only add a copy (measured: every-value splitting made a self loop
-- 23% slower, docs/2026-10-22-TYPED-IR-FIB.md).  The entry's own uses and
-- every block outside those regions keep the original value.
--
-- It changes no operation and moves nothing: block arguments are the
-- IR's parallel copies, so evaluation order, traps and effects are the
-- input's.  The result is a verified function (a verifier refusal is a
-- compiler error), and the reference evaluator's results, traps and event
-- order are checked unchanged (tests/TypedIR.hs).
module Codegen.Split (splitEntryValues, splitEntryValuesWith, splitEntrySummary, callLike, preservedOnX64) where

import Codegen.IR
import Codegen.ControlFlow (dominators, edgeCounts)
import Codegen.Summary (Summary, summarize, summaryFn, summaryFlow, summaryBlocks, nextValue, carry)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

splitEntryValues :: Fn -> Fn
splitEntryValues = splitEntryValuesWith callLike

-- The split with the target's own notion of a call that clobbers the
-- caller-saved registers (C9 stage 1: hosted x86-64 preserves them around
-- its ticks, entry checks and deep-equality slow paths, preservedOnX64).
splitEntryValuesWith :: (Op -> Bool) -> Fn -> Fn
splitEntryValuesWith clobbering = splitEntrySummary clobbering . summarize

splitEntrySummary :: (Op -> Bool) -> Summary -> Fn
splitEntrySummary clobbering summary = case [b | b <- fnBlocks fn, bId b == fnEntry fn] of
  [entry] -> summaryFn (foldl (splitChild entry) summary children)
    where
      entryDefs = M.fromList (blockDefs entry)
      children = [t | (t, _) <- termSuccs (bTerm entry), t /= fnEntry fn,
                      M.lookup t (edgeCounts flow) == Just 1]
      doms = dominators flow
      splitChild e current child =
        let f=summaryFn current
            region = S.fromList [bId b | b <- fnBlocks f, S.member child (M.findWithDefault S.empty (bId b) doms)]
            -- only values the region carries across a call: those are the
            -- ones the allocator must otherwise keep in a callee-saved
            -- register from the entry on (splitting the rest only adds
            -- copies, a loop's turn among them)
            crossing = crossingIn clobbering current region
            moving = [(v, t) | (v, t) <- M.toList entryDefs, S.member v crossing]
            next0 = nextValue current
            fresh = M.fromList (zip (map fst moving) (map VId [next0 ..]))
            rename v = M.findWithDefault v v fresh
            rewrite b
              | bId b == bId e = b {bTerm = passOn (bTerm b)}
              | bId b == child = (renamed b) {bParams = bParams b ++ [(fresh M.! v, t) | (v, t) <- moving]}
              | S.member (bId b) region = renamed b
              | otherwise = b
            renamed b = b {bInstrs = [Instr d (mapOpUses rename op) | Instr d op <- bInstrs b], bTerm = mapTermUses rename (bTerm b)}
            extra = map fst moving
            passOn = \case
              TBr t as | t == child -> TBr t (as ++ extra)
              TCondBr c t as el bs ->
                TCondBr c t (if t == child then as ++ extra else as) el (if el == child then bs ++ extra else bs)
              term -> term
         in if null moving then current else carry current (f {fnBlocks = map rewrite (fnBlocks f)})
  _ -> fn
  where
    fn = summaryFn summary
    flow = summaryFlow summary

-- the values used after a call-like operation inside the region: later in
-- the same block, or in a block of the region reachable from it
crossingIn :: (Op -> Bool) -> Summary -> S.Set BId -> S.Set VId
crossingIn callLike current region = S.fromList (concat [afterCall b ++ concatMap blockUses (reachFrom b) | b <- inRegion, hasCall b])
  where
    f=summaryFn current
    inRegion = [b | b <- fnBlocks f, S.member (bId b) region]
    byId = summaryBlocks current
    hasCall b = any (\(Instr _ op) -> callLike op) (bInstrs b)
    afterCall b = concat [opUses op | Instr _ op <- drop 1 (dropWhile (\(Instr _ o) -> not (callLike o)) (bInstrs b))] ++ termUses (bTerm b)
    reachFrom b = go S.empty [t | (t, _) <- termSuccs (bTerm b)]
      where
        go _ [] = []
        go seen (t : ts)
          | S.member t seen || not (S.member t region) = go seen ts
          | otherwise = case M.lookup t byId of
              Just tb -> tb : go (S.insert t seen) ([u | (u, _) <- termSuccs (bTerm tb)] ++ ts)
              Nothing -> go seen ts

-- an operation the native selection turns into a call that clobbers the
-- caller-saved registers on its common path
callLike :: Op -> Bool
callLike op = case op of
  OStrLen _ -> True
  OCharAt _ _ -> True
  OArithVal {} -> False
  OBitVal {} -> False
  OCmpVal {} -> False
  _ -> opEffect op `elem` [AnyEffect, RuntimeCall]

-- operations whose hosted x86-64 expansion (C9 stage 1) keeps every
-- allocatable register: the tick and entry wrappers, and the deep
-- equality / exact Int bignum live-set slow paths
preservedOnX64 :: Op -> Bool
preservedOnX64 op = case op of
  OSafepoint -> True
  OSafepointN _ -> True
  OStackCheck -> True
  OEqVal _ _ _ -> True
  OArithVal {} -> True
  OBitVal {} -> True
  OCmpVal {} -> True
  _ -> False

blockUses :: Block -> [VId]
blockUses b = concat [opUses op | Instr _ op <- bInstrs b] ++ termUses (bTerm b)
