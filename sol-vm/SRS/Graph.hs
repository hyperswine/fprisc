-- | Dense state IDs, ordered multiedges, and the evidence for a violation.
-- The graph has no synthetic edges. Terminal stuttering belongs to LTL only.
module SRS.Graph where

import Control.Monad (foldM, forM, unless, when)
import Control.Monad.Except (throwError)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (foldl')
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import SRS.Engine
import SRS.Syntax

type StateId = Int
data Vertex = Vertex { termAt :: Term, outgoing :: [(Rule, StateId)] } deriving Show
type Graph = IM.IntMap Vertex
type Valuation = IM.IntMap (S.Set String)
data Lasso = Lasso [StateId] [StateId] deriving (Show,Eq)

-- BFS in discovery order. The reverse index compares full terms, so equal
-- terms always coalesce and two different states cannot alias via a hash.
explore :: Engine -> Action Graph
explore eng = do
  root <- initialState eng
  when (cap < 1) (throwError (Inconclusive "state limit"))
  loop 0 (M.singleton root 0) (IM.singleton 0 root) IM.empty
  where
    cap = states (limits eng)
    loop i ids queue result = case IM.lookup i queue of
      Nothing -> pure result
      Just state -> do
        options <- successors eng state
        (ids',queue',edges) <- foldM insert (ids,IM.delete i queue,[]) options
        loop (i+1) ids' queue' (IM.insert i (Vertex state (reverse edges)) result)
    insert :: (M.Map Term Int,IM.IntMap Term,[(Rule,Int)]) -> (Rule,Term)
           -> Action (M.Map Term Int,IM.IntMap Term,[(Rule,Int)])
    insert (ids,q,edges) (r,t) = case M.lookup t ids of
      Just k -> pure (ids,q,(r,k):edges)
      Nothing -> do
        let k = M.size ids
        when (k >= cap) (throwError (Inconclusive ("state limit " ++ show cap)))
        pure (M.insert t k ids,IM.insert k t q,(r,k):edges)

atoms :: Formula -> S.Set String
atoms (AP a) = S.singleton a
atoms (Truth _) = S.empty
atoms (Not a) = atoms a
atoms (Next a) = atoms a
atoms (And a b) = atoms a <> atoms b
atoms (Or a b) = atoms a <> atoms b
atoms (Until a b) = atoms a <> atoms b

valuation :: Engine -> Graph -> [String] -> Action Valuation
valuation eng graph names = traverse one graph
  where
    one v = do
      values <- mapM (observe eng (termAt v)) names
      pure (S.fromList [name | (name,True) <- zip names values])

-- Independent LTL semantics on the finite positions of a prefix and a
-- nonempty loop. Strong until is the least fixed point, so a cycle of p
-- alone does not satisfy p U q.
holds :: [S.Set String] -> Int -> Formula -> Bool
holds observations repeatAt f = IS.member 0 (sat f)
  where
    total = length observations
    allPos = IS.fromDistinctAscList [0..total-1]
    prev i = [i-1 | i>0] ++ [total-1 | i==repeatAt]
    sat (AP p) = IS.fromDistinctAscList [i | (i,row) <- zip [0..] observations, S.member p row]
    sat (Truth t) = if t then allPos else IS.empty
    sat (Not a) = allPos IS.\\ sat a
    sat (Next a) = IS.fromList (concatMap prev (IS.toList (sat a)))
    sat (And a b) = IS.intersection (sat a) (sat b)
    sat (Or a b) = IS.union (sat a) (sat b)
    sat (Until a b) = let targets = sat b in reach (sat a) targets (IS.toList targets)
    reach _ seen [] = seen
    reach allow seen (x:xs) =
      let fresh = [i | i <- prev x, i `IS.member` allow, i `IS.notMember` seen]
       in reach allow (foldl' (flip IS.insert) seen fresh) (fresh ++ xs)

-- Replay against the reference engine, even if the graph came from the VM.
-- A state ID alone cannot distinguish parallel edges. Recover the first
-- matching source rule and require an identical edge on re-execution.
replay :: Engine -> Graph -> Formula -> Lasso -> Action [String]
replay engine graph f (Lasso prefix cycleIds) = do
  let eng = engine {apply=reference}
      ids = prefix ++ cycleIds
      bad :: String -> Action a
      bad msg = throwError (Inconclusive ("invalid counterexample: " ++ msg))
      vertex i = maybe (bad "unknown state ID") pure (IM.lookup i graph)
  root <- initialState eng
  case (ids,cycleIds) of
    (0:rest,loop:_) -> do
      first <- vertex 0
      unless (root == termAt first) (bad "wrong initial state")
      let names = S.toAscList (atoms f)
      rows <- forM (zip3 [1::Int ..] ids (rest ++ [loop])) $ \(i,u,v) -> do
        from <- vertex u
        to <- vertex v
        choices <- successors eng (termAt from)
        name <- case [r | (r,w) <- outgoing from, w==v, (r,termAt to) `elem` choices] of
          r:_ -> pure (label r ++ " at " ++ site r)
          [] | u==v, null choices, null (outgoing from) -> pure "terminal stutter"
          _ -> bad "edge not enabled"
        values <- mapM (observe eng (termAt from)) names
        let obs = S.fromList [p | (p,True) <- zip names values]
        pure (obs,show i ++ " [" ++ name ++ "] " ++ render (termAt to))
      when (holds (map fst rows) (length prefix) f) (bad "property still holds")
      pure (("0 " ++ render root) : map snd rows ++ ["repeat from step " ++ show (length prefix)])
    _ -> bad "expected state 0 and a nonempty loop"
