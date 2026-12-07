-- Calls in result position determine which checked entries must share a
-- return convention. Process dependencies before callers, treating a
-- recursive component as one unit.
module Core.Typed.ReturnGraph (returnGroups, reachableReturns) where

import Core.Typed.FieldWorkers (Callee, calleeLabel)
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

returnGroups :: S.Set String -> M.Map Callee [Callee] -> [[Callee]]
returnGroups planned calls = concatMap admitted groups
  where
    groups = stronglyConnComp [(f,f,targets) | (f,targets) <- M.toList calls]
    admitted (AcyclicSCC f) = [[f]]
    admitted (CyclicSCC fs)
      | any (`S.member` planned) (map calleeLabel fs) = []
      | otherwise = [fs]

-- Starting from sites in any artifact, include each forwarded callee once.
reachableReturns :: (Callee -> [Callee]) -> S.Set Callee -> S.Set Callee
reachableReturns calls roots = visit roots (S.toList roots)
  where
    visit seen [] = seen
    visit seen (f:rest) =
      let fresh = S.fromList (calls f) S.\\ seen
      in visit (S.union seen fresh) (S.toList fresh ++ rest)
