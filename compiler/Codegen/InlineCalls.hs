-- Codegen.InlineCalls: a call inside a loop becomes the callee's blocks.
--
-- The checked inliner (Core.Typed.Inline) works on expressions, takes small
-- templates and never a recursive one, so a loop that calls a helper, or an
-- inner loop, pays an activation per iteration: the frame, the stack check,
-- the vector views formed again, and every bound the caller knew forgotten.
-- Here the callee is a control-flow graph, and a loop is only a cycle in it,
-- so both cases are one splice: the calling block ends in a jump to a copy
-- of the callee's entry, every `ret` of the copy jumps to the rest of the
-- calling block with the result, and a tail call of the copy becomes a call
-- followed by that jump.
--
-- What is taken: a direct call to a function of this unit, from a block that
-- lies on a cycle of its function, when that call is the only place the
-- program names the callee, the callee is not part of the caller's own
-- recursion, and both fit the budgets below. The callee keeps its
-- definition (an export or another unit may still reach it).
--
-- What is preserved: the order of every effect and trap (the copy runs
-- where the call ran, with the same arguments), and every safepoint of the
-- callee (its entry tick stays, so fuel is charged as before). The callee's
-- stack check goes: the copy lives in the caller's frame, which the
-- caller's own entry checked.
module Codegen.InlineCalls (inlineCalls, InlinePolicy(..), inlineCallsWith, inlineSummaries, inlineGeneratedCalls) where

import Codegen.IR
import Codegen.LoopOptimize (splitInlinedLoop)
import Codegen.Summary
import Data.Graph (SCC (..), stronglyConnComp)
import Data.List (mapAccumL, isPrefixOf, minimumBy)
import Data.Ord (comparing)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- Callees first: a function is expanded against the finished versions of the
-- functions it calls, and never against a member of its own recursion.
inlineCalls :: Program -> Program
inlineCalls = inlineCallsWith LoopCalls

data InlinePolicy = LoopCalls | OwnershipCalls deriving (Eq)

inlineCallsWith :: InlinePolicy -> Program -> Program
inlineCallsWith policy = M.map summaryFn . inlineSummaries policy . M.map summarize

inlineSummaries :: InlinePolicy -> M.Map Name Summary -> M.Map Name Summary
inlineSummaries policy program = foldl component M.empty (stronglyConnComp [(s,n,called (summaryFn s)) | (n,s) <- M.toList program])
  where
    named = M.fromListWith (+) [(n, 1 :: Int) | s <- M.elems program, b <- fnBlocks (summaryFn s),
                                 n <- map calleeName (blockCallees b) ++ [v | Instr _ (OFunValue v) <- bInstrs b]]
    limit n = if M.lookup n named == Just 1 then calleeLimit else 0
    expand = expandWith policy limit
    called f = S.toList (S.fromList [calleeName c | b <- fnBlocks f, c <- blockCallees b, M.member (calleeName c) program])
    name = fnName . summaryFn
    component done scc = case scc of
      AcyclicSCC s -> M.insert (name s) (expand done s) done
      CyclicSCC fs ->
        let expanded = map (expand done) fs
            userFns = filter (not . ("$loop." `isPrefixOf`) . name) expanded
            merged = case userFns of
              (_ : _ : _) ->
                let headSummary = minimumBy (comparing name) userFns
                    peers = M.fromList [(name s,s) | s <- userFns, name s /= name headSummary]
                    result = splitInlinedLoop (expandMutualTail peers headSummary)
                 in [if name s == name headSummary then result else s | s <- expanded]
              _ -> expanded
         in foldl (\d s -> M.insert (name s) s d) done merged

-- Only inspect the kernel's original sites. Calls in a copied callback keep
-- their calling convention, including calls back to the same callback.
inlineGeneratedCalls :: (Callee -> Maybe Summary) -> Summary -> Summary
inlineGeneratedCalls resolve facts = carry facts (fn {fnBlocks = concat blocks})
  where
    fn = summaryFn facts
    (_, blocks) = mapAccumL expand (freshIds facts) (fnBlocks fn)
    expand ids block = spliceSites ids block
      [(k,rs,args,g) | (k,c,rs,args) <- sites (bInstrs block),
                        Generated _ <- [calleeKind c], Just g <- [resolve c], fits c (length rs) g]

-- Helpers

-- The largest callee taken (instructions) and the size a caller may reach.
-- Only a callee the program names in this one place is taken: it moves
-- rather than multiplies. Taking small shared callees too was measured: the
-- compiler allocated 6% to 14% more on the prelude alone (every loop of
-- every program grows by its helpers) for nothing on the benchmarks at 12
-- instructions, and a few percent on three of them at 24.
calleeLimit, callerLimit, mutualLimit :: Int
calleeLimit = 400
callerLimit = 450
mutualLimit = 80

size :: Fn -> Int
size = sum . map (length . bInstrs) . fnBlocks

expandWith :: InlinePolicy -> (Name -> Int) -> M.Map Name Summary -> Summary -> Summary
expandWith policy limit done = go
  where
    go facts = maybe facts (go . carry facts) (firstSite facts)
    firstSite facts =
      let fn = summaryFn facts
          cyclic = summaryCycleBlocks facts
          room = callerLimit - size fn
          -- Ownership lowering introduces small field accessors shared by
          -- many callers. Their straight-line effects can live at the call site.
          small callee = let g = summaryFn callee in policy == OwnershipCalls && size g + length (fnBlocks g) <= 40
            && all (all ((/= Local) . calleeKind) . blockCallees) (fnBlocks g)
            && S.null (summaryCycleBlocks callee)
          candidates b = [splice facts b k results args factsG
                         | (k,c,results,args) <- sites (bInstrs b),
                           calleeKind c == Local, Just factsG <- [M.lookup (calleeName c) done], let g = summaryFn factsG,
                           size g <= room, fits c (length results) factsG,
                           small factsG || (S.member (bId b) cyclic && size g <= limit (calleeName c))]
                       ++ [spliceTail facts b factsG
                         | policy == OwnershipCalls, TTailCall c _ <- [bTerm b], calleeKind c == Local,
                           Just factsG <- [M.lookup (calleeName c) done], let g = summaryFn factsG, small factsG, size g <= room,
                           fnResult fn == calleeResult c,
                           let n = case calleeResult c of TProduct w -> w; _ -> 1,
                           fits c n factsG]
       in case concatMap candidates (fnBlocks fn) of
            fn' : _ -> Just fn'
            [] -> Nothing

-- the calls of a block: where each is, what it calls, the values it defines
-- (one word, or the words of a product: the call and the results after it)
sites :: [Instr] -> [(Int, Callee, [VId], [VId])]
sites = go 0
  where
    go _ [] = []
    go k (Instr d op : rest) = case (d,op) of
      (Just (r,TVal), OCall c args) | calleeResult c == TVal ->
        (k,c,[r],args) : go (k+1) rest
      (_, OCallProduct c args) | Right (rs,more) <- productCallResults c d rest ->
        (k,c,rs,args) : go (k+length rs) more
      _ -> go (k+1) rest

-- the call passes what the entry takes, and every way out of the callee
-- answers what the call defines: one word, or the n words of a product
fits :: Callee -> Int -> Summary -> Bool
fits c n facts = summaryEntrySignature facts == Just (calleeParams c,answers)
  && all (way . bTerm) (fnBlocks (summaryFn facts))
  where
    answers = calleeResult c
    way term = case term of
      TRet _ -> n == 1 && answers == TVal
      TRetProduct vs -> answers == TProduct n && length vs == n
      TTailCall h _ -> calleeResult h == answers
      _ -> True

-- Replace the call at instruction k of block b, which defines `results`, by
-- the callee.
splice :: Summary -> Block -> Int -> [VId] -> [VId] -> Summary -> Fn
splice facts b k results args factsG = fn {fnBlocks = concatMap replace (fnBlocks fn)}
  where
    fn = summaryFn facts
    replace x | bId x == bId b = snd (spliceSites (freshIds facts) x [(k,results,args,factsG)])
              | otherwise = [x]

freshIds :: Summary -> (Int,Int)
freshIds s = (nextValue s,nextBlock s)

-- Split the original instruction stream at each selected call. The join
-- receives the original result IDs, including every word of a product.
spliceSites :: (Int,Int) -> Block -> [(Int,[VId],[VId],Summary)] -> ((Int,Int),[Block])
spliceSites ids block = go ids 0 block
  where
    go supply _ current [] = (supply,[current])
    go supply offset current ((k,results,args,g):more) =
      let (before,called) = splitAt (k-offset) (bInstrs current)
          n = length results
          (next,entry,copies,join) = cloneForCall supply n args g
          prefix = current {bInstrs = before, bTerm = entry}
          suffix = Block join [(r,TVal) | r <- results] (drop n called) (bTerm current)
          (end,rest) = go next (k+n) suffix more
      in (end,prefix : copies ++ rest)

cloneForCall :: (Int,Int) -> Int -> [VId] -> Summary -> ((Int,Int),Term,[Block],BId)
cloneForCall (firstV,firstB) n args facts =
  ((firstAnswer + blockCount*n, joinId+1), TBr (label (fnEntry g)) args, map (cloneBlock value label exit) (entryFirst g), rest)
  where
    g = summaryFn facts
    (valueCount,blockCount) = freshIds facts
    firstAnswer = firstV + valueCount
    joinId = firstB + blockCount
    rest = BId joinId
    value (VId i) = VId (i + firstV)
    label (BId i) = BId (i + firstB)
    answer (BId i) j = VId (firstAnswer + i*n+j)
    exit x term = case term of
      TRet v -> ([], TBr rest [v])
      TRetProduct vs -> ([], TBr rest vs)
      TTailCall h as ->
        let vs = map (answer (bId x)) [0 .. n - 1]
            call = if n == 1 then [Instr (Just (answer (bId x) 0, TVal)) (OCall h as)]
                   else Instr (Just (answer (bId x) 0, TVal)) (OCallProduct h as)
                          : [Instr (Just (answer (bId x) j, TVal)) (OResult j) | j <- [1 .. n - 1]]
         in (call, TBr rest vs)
      other -> ([], other)

entryFirst :: Fn -> [Block]
entryFirst fn = [b | b <- fnBlocks fn, bId b == fnEntry fn] ++ [b | b <- fnBlocks fn, bId b /= fnEntry fn]

cloneBlock :: (VId -> VId) -> (BId -> BId) -> (Block -> Term -> ([Instr],Term)) -> Block -> Block
cloneBlock value label exit b = Block (label (bId b)) (map rename (bParams b)) (body ++ extra) end
  where
    rename (v,ty) = (value v,ty)
    body = [Instr (fmap rename d) (mapOpUses value op) | Instr d op <- bInstrs b, op /= OStackCheck]
    (extra,end) = case mapTermUses value (bTerm b) of
      TBr t as -> ([], TBr (label t) as)
      TCondBr p t as e bs -> ([], TCondBr p (label t) as (label e) bs)
      other -> exit b other

-- Break small mutual tail-recursion cycles (e.g. ev <-> od) into a direct
-- self-loop in the canonical SCC member so self-loop formation and RawInts
-- apply. Each peer is spliced at most once, preserving every safepoint.
expandMutualTail :: M.Map Name Summary -> Summary -> Summary
expandMutualTail peers = go S.empty
  where
    go seen facts =
      let fn = summaryFn facts
          room = callerLimit - size fn
       in case [ (b, factsG)
               | b <- fnBlocks fn,
                 TTailCall c args <- [bTerm b],
                 calleeKind c == Local,
                 S.notMember (calleeName c) seen,
                 Just factsG <- [M.lookup (calleeName c) peers], let g = summaryFn factsG,
                 size g <= mutualLimit, size g <= room,
                 summaryEntrySignature factsG == Just (calleeParams c,fnResult fn),
                 length args == length (calleeParams c) ] of
            (b, factsG) : _ -> go (S.insert (fnName (summaryFn factsG)) seen) (carry facts (spliceTail facts b factsG))
            [] -> facts

spliceTail :: Summary -> Block -> Summary -> Fn
spliceTail facts b factsG = fn {fnBlocks = concatMap place (fnBlocks fn)}
  where
    fn = summaryFn facts
    g = summaryFn factsG
    (firstV,firstB) = freshIds facts
    value (VId i) = VId (i + firstV)
    label (BId i) = BId (i + firstB)
    selfTys = fst <$> summaryEntrySignature facts
    place x
      | bId x /= bId b = [x]
      | TTailCall _ args <- bTerm b =
          [b {bTerm = TBr (label (fnEntry g)) args}] ++ map (cloneBlock value label exit) (entryFirst g)
      | otherwise = [x]
    exit _ (TTailCall h as)
      | calleeKind h == Local, calleeName h == fnName fn, Just (calleeParams h) == selfTys = ([], TBr (fnEntry fn) as)
    exit _ term = ([],term)
