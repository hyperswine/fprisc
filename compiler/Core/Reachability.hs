-- Transitive dependencies of roots. Previously visited nodes form a boundary,
-- allowing a caller to extend a closure after discovering new roots.
module Core.Reachability (reachableFrom) where

import qualified Data.Set as S

reachableFrom :: Ord a => (a -> [a]) -> S.Set a -> [a] -> S.Set a
reachableFrom successors = visit
  where
    visit seen [] = seen
    visit seen (node:rest)
      | S.member node seen = visit seen rest
      | otherwise = visit (S.insert node seen) (successors node ++ rest)
