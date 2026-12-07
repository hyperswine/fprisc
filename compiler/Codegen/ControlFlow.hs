-- Shared CFG facts. Dominance includes the defining block itself; natural
-- loops merge every back edge to one header and reject irreducible entries.
module Codegen.ControlFlow (Flow(..),NaturalLoop(..),Shape(..),shapeOf,analyze,analyzeShape,analyzeShapeWithOrder,walkBlocks,incomingEdges,cyclicGroups,cycleBlocks,naturalLoops) where
import Codegen.IR
import Data.List (foldl')
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Flow=Flow
  { successors :: M.Map BId (S.Set BId), predecessors :: M.Map BId (S.Set BId),
    plainJumps :: M.Map BId BId, edgeCounts :: M.Map BId Int, reachable :: S.Set BId, dominators :: M.Map BId (S.Set BId) } deriving (Eq,Show)
data NaturalLoop=NaturalLoop
  { loopHeader :: BId, loopLatches :: S.Set BId, loopBlocks :: S.Set BId,
    loopPreheader :: Maybe BId } deriving (Eq,Show)

-- Block order is significant for clients carrying a summary over edits.
-- Keep edge multiplicity and the unconditional-branch distinction.
data Shape = Shape BId [(BId,Bool,[BId])] deriving Eq

shapeOf :: Fn -> Shape
shapeOf fn = Shape (fnEntry fn)
  [(bId b,plain (bTerm b),map fst (termSuccs (bTerm b))) | b<-fnBlocks fn]
  where plain TBr {} = True
        plain _ = False

incomingEdges :: Fn -> M.Map BId Int
incomingEdges = edgeCounts . analyze

analyze :: Fn -> Flow
analyze = analyzeShape . shapeOf

analyzeShape :: Shape -> Flow
analyzeShape = fst . analyzeShapeWithOrder

-- Follow successors in the supplied order. A missing block is outside the
-- graph (also used for a traversal restricted to one loop).
walkBlocks :: (BId -> Maybe [BId]) -> [BId] -> (S.Set BId,[BId])
walkBlocks next = foldl' visit (S.empty,[])
  where
    visit state@(seen,order) b
      | S.member b seen = state
      | Just targets <- next b =
          let (seen',order') = foldl' visit (S.insert b seen,order) targets
          in (seen',b:order')
      | otherwise = state

analyzeShapeWithOrder :: Shape -> (Flow,[BId])
analyzeShapeWithOrder (Shape entry rows) = (Flow succs preds jumps counts live (fix start),order)
  where
    targetsById=M.fromList [(source,targets) | (source,_,targets)<-rows]
    ids=M.keysSet targetsById
    succs=M.map S.fromList targetsById
    jumps=M.fromList [(source,target) | (source,True,[target])<-rows]
    edges=[(source,target) | (source,_,targets)<-rows,target<-targets]
    preds=M.fromListWith S.union [(t,S.singleton b) | (b,t)<-edges]
    counts=M.fromListWith (+) [(t,1) | (_,t)<-edges]
    start=M.fromSet (\b->if b==entry || S.notMember b live then S.singleton b else live) ids
    -- The greatest fixed point of dom(b) = {b} + the intersection of dom over
    -- b's reachable predecessors. Blocks are swept in reverse postorder and
    -- each reads the sets already updated in the same sweep, so a reducible
    -- graph settles in two sweeps whatever its size; sweeping all blocks from
    -- the previous round's sets took a round per block of the longest path,
    -- and comparing whole maps to find the end was most of what a large
    -- function cost to compile.
    (live,order)=walkBlocks (`M.lookup` targetsById) [entry]
    sweep dm=foldl update (dm,False) order
    update (dm,changed) b
      | b==entry=(dm,changed)
      | otherwise=
          let ps=S.toList (S.intersection live (M.findWithDefault S.empty b preds))
              new=S.insert b (case ps of []->S.empty;p:rest->foldl S.intersection (dm M.! p) [dm M.! q | q<-rest])
          in if S.size new==S.size (dm M.! b) then (dm,changed) else (M.insert b new dm,True)
    fix dm=let (next,changed)=sweep dm in if changed then fix next else next

-- All members of cyclic components of this graph, including self-loops.
-- Fuel placement supplies its graph of uncharged blocks here.
cycleBlocks :: [(BId,[BId])] -> S.Set BId
cycleBlocks = S.fromList . concat . cyclicGroups

cyclicGroups :: [(BId,[BId])] -> [[BId]]
cyclicGroups edges = [bs | CyclicSCC bs <- stronglyConnComp [(n,n,ts) | (n,ts) <- edges]]

naturalLoops :: Flow -> [NaturalLoop]
naturalLoops flow=
  [ NaturalLoop header latches members (preheader header members)
  | (header,latches)<-M.toList backs,let members=walk header (S.singleton header) (S.toList latches),
    all (S.member header . dom) (S.toList members) ]
  where
    dom b=M.findWithDefault S.empty b (dominators flow)
    preds b=M.findWithDefault S.empty b (predecessors flow)
    backs=M.fromListWith S.union [(target,S.singleton source) | (source,ts)<-M.toList (successors flow),
      S.member source (reachable flow),target<-S.toList ts,S.member target (dom source)]
    walk _ seen []=seen
    walk h seen (b:bs)
      | S.member b seen=walk h seen bs
      | otherwise=walk h (S.insert b seen) (S.toList (preds b)++bs)
    preheader h members=case S.toList (preds h S.\\ members) of
      [p] | M.lookup p (plainJumps flow)==Just h->Just p
      _->Nothing
