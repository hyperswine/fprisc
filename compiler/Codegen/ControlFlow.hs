-- Shared CFG facts. Dominance includes the defining block itself; natural
-- loops merge every back edge to one header and reject irreducible entries.
module Codegen.ControlFlow (Flow(..),NaturalLoop(..),analyze,incomingEdges,cycleBlocks,naturalLoops) where
import Codegen.IR
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Flow=Flow
  { successors :: M.Map BId (S.Set BId), predecessors :: M.Map BId (S.Set BId),
    edgeCounts :: M.Map BId Int, reachable :: S.Set BId, dominators :: M.Map BId (S.Set BId) } deriving (Eq,Show)
data NaturalLoop=NaturalLoop
  { loopHeader :: BId, loopLatches :: S.Set BId, loopBlocks :: S.Set BId,
    loopPreheader :: Maybe BId } deriving (Eq,Show)

-- Count edges rather than distinct predecessors: a conditional with equal
-- destinations contributes two argument lists to its destination.
incomingEdges :: Fn -> M.Map BId Int
incomingEdges fn = M.fromListWith (+) [(dst, 1) | b <- fnBlocks fn, (dst, _) <- termSuccs (bTerm b)]

analyze :: Fn -> Flow
analyze fn=Flow succs preds (incomingEdges fn) live (fix start)
  where
    ids=S.fromList (map bId (fnBlocks fn))
    succs=M.fromList [(bId b,S.fromList (map fst (termSuccs (bTerm b)))) | b<-fnBlocks fn]
    preds=M.fromListWith S.union [(t,S.singleton (bId b)) | b<-fnBlocks fn,(t,_)<-termSuccs (bTerm b)]
    walk seen []=seen
    walk seen (b:bs)
      | S.member b seen || S.notMember b ids=walk seen bs
      | otherwise=walk (S.insert b seen) (S.toList (M.findWithDefault S.empty b succs)++bs)
    live=walk S.empty [fnEntry fn]
    start=M.fromSet (\b->if b==fnEntry fn || S.notMember b live then S.singleton b else live) ids
    -- The greatest fixed point of dom(b) = {b} + the intersection of dom over
    -- b's reachable predecessors. Blocks are swept in reverse postorder and
    -- each reads the sets already updated in the same sweep, so a reducible
    -- graph settles in two sweeps whatever its size; sweeping all blocks from
    -- the previous round's sets took a round per block of the longest path,
    -- and comparing whole maps to find the end was most of what a large
    -- function cost to compile.
    order=snd (visit (S.empty,[]) (fnEntry fn))
    visit (seen,out) b
      | S.member b seen || S.notMember b ids=(seen,out)
      | otherwise=let (seen',out')=foldl visit (S.insert b seen,out) (S.toList (M.findWithDefault S.empty b succs))
                  in (seen',b:out')
    sweep dm=foldl update (dm,False) order
    update (dm,changed) b
      | b==fnEntry fn=(dm,changed)
      | otherwise=
          let ps=S.toList (S.intersection live (M.findWithDefault S.empty b preds))
              new=S.insert b (case ps of []->S.empty;p:rest->foldl S.intersection (dm M.! p) [dm M.! q | q<-rest])
          in if S.size new==S.size (dm M.! b) then (dm,changed) else (M.insert b new dm,True)
    fix dm=let (next,changed)=sweep dm in if changed then fix next else next

-- All members of cyclic components of this graph, including self-loops.
-- Fuel placement supplies its graph of uncharged blocks here.
cycleBlocks :: [(BId,[BId])] -> S.Set BId
cycleBlocks edges = S.fromList [b | CyclicSCC bs <- stronglyConnComp [(n,n,ts) | (n,ts) <- edges], b <- bs]

naturalLoops :: Fn -> Flow -> [NaturalLoop]
naturalLoops fn flow=
  [ NaturalLoop header latches members (preheader header members)
  | (header,latches)<-M.toList backs,let members=walk header (S.singleton header) (S.toList latches),
    all (S.member header . dom) (S.toList members) ]
  where
    dom b=M.findWithDefault S.empty b (dominators flow)
    preds b=M.findWithDefault S.empty b (predecessors flow)
    byId=M.fromList [(bId b,b) | b<-fnBlocks fn]
    backs=M.fromListWith S.union [(target,S.singleton source) | (source,ts)<-M.toList (successors flow),
      S.member source (reachable flow),target<-S.toList ts,S.member target (dom source)]
    walk _ seen []=seen
    walk h seen (b:bs)
      | S.member b seen=walk h seen bs
      | otherwise=walk h (S.insert b seen) (S.toList (preds b)++bs)
    preheader h members=case S.toList (preds h S.\\ members) of
      [p] | Just b<-M.lookup p byId,TBr target _<-bTerm b,target==h->Just p
      _->Nothing
