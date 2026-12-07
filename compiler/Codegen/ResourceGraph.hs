-- Resource equations consume bounds from completed dependency components.
-- Missing edges have no result. Each analysis decides how to handle them
-- and which cycles admit a finite bound.
module Codegen.ResourceGraph (solveComponents) where

import Data.Graph (SCC, flattenSCC, stronglyConnComp)
import Data.List (foldl')
import qualified Data.Map.Strict as M

solveComponents :: Ord k => (node -> k) -> (node -> [k])
                -> (SCC node -> M.Map k bound -> bound)
                -> [node] -> M.Map k bound
solveComponents key dependencies evaluate nodes = foldl' solve M.empty components
  where
    -- stronglyConnComp puts dependencies before their callers.
    components = stronglyConnComp [(node, key node, dependencies node) | node <- nodes]
    solve known component =
      let bound = evaluate component known
      in foldl' (\m node -> M.insert (key node) bound m) known (flattenSCC component)
