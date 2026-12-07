-- Backward SSA value liveness. Edges use their arguments in the source
-- block. Parameters are defined at the destination. A region analysis
-- supplies its own blocks and the predicate selecting values to track.
module Codegen.ValueLiveness (liveIns, liveOut, liveFrom) where

import Codegen.IR
import qualified Data.Map.Strict as M
import qualified Data.Set as S

liveOut :: M.Map BId (S.Set VId) -> Block -> S.Set VId
liveOut entries b = S.unions
  [M.findWithDefault S.empty target entries | (target,_) <- termSuccs (bTerm b)]

liveFrom :: (VId -> Bool) -> Block -> Int -> S.Set VId -> S.Set VId
liveFrom tracked b start out =
  foldr step (S.union out (uses (termUses (bTerm b)))) (drop start (bInstrs b))
  where
    uses = S.fromList . filter tracked
    step (Instr result op) live =
      S.union (uses (opUses op)) (maybe live (\(v,_) -> S.delete v live) result)

liveIns :: (VId -> Bool) -> [Block] -> M.Map BId (S.Set VId)
liveIns tracked blocks = settle (M.fromList [(bId b,S.empty) | b <- blocks])
  where
    -- Each transfer is gen union (out minus kill). Scan instructions once,
    -- since only successor liveness changes during iteration.
    transfers = [(b, liveFrom tracked b 0 S.empty S.\\ params b,
                     S.fromList (map fst (blockDefs b))) | b <- blocks]
    params = S.fromList . map fst . bParams
    settle current =
      let next = foldr update current transfers
      in if next == current then current else settle next
    update (b,gen,kill) entries =
      M.insert (bId b) (S.union gen (liveOut entries b S.\\ kill)) entries
