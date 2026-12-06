{-# LANGUAGE LambdaCase #-}
-- Codegen.Interval: difference-bound facts from dominating comparisons,
-- arithmetic steps, non-negative producers, join-block intersections, and
-- monotone loop induction parameters (docs/2026-10-26-PERFORMANCE-PLAN.md
-- step 4.4; docs/2026-11-03-BUILTIN-TYPE-SPEC-AND-INTERVAL.md).
--
-- A comparison's edge fact x - y <= c is known at every block the edge's
-- target dominates when every path there crossed the edge, or when every
-- incoming edge of an acyclic join establishes a bound on x - y.
-- Completed arithmetic steps (v = x + k, v = x - k) contribute exact
-- difference facts (v - x <= k and x - v <= -k) to strictly dominated
-- instructions and blocks without circularly justifying their own overflow
-- check. Non-negative producers (OStrLen, non-negative BAnd masks) and
-- monotone loop induction parameters supply lower and upper bounds.
--
-- A tagged Int may be a big integer, so it has no range of its own. Facts
-- still bound it: a comparison against a literal, or an assumption the
-- precondition pass left (docs/2026-12-01-ASSUME-FACTS.md). An exact step
-- (v = x + k on tagged Ints never wraps) is a fact as it stands. When both
-- operands of an exact operation are bounded inside the small-Int range and
-- the result is proved to stay there, the operation is done on raw words
-- with no slow path, and an exact comparison of two such values is a raw
-- one. An inequality against zero is a fact about the divisor it guards.
module Codegen.Interval (discharge, dischargeWith) where

import Codegen.IR
import Codegen.ControlFlow
import Codegen.Summary
import Codegen.StringRead (stringTypeId, stringLengthOffset, lengthEntry)
import Data.List (foldl', isPrefixOf, mapAccumL)
import Data.Maybe (catMaybes)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- a fact (a, b, c): a - b <= c holds
type Fact = (VId, VId, Integer)

negateCmp :: CmpOp -> CmpOp
negateCmp = \case Lt -> Ge; Le -> Gt; Gt -> Le; Ge -> Lt; Eq -> Ne; Ne -> Eq

factsOf :: CmpOp -> VId -> VId -> [Fact]
factsOf o x y = case o of
  Lt -> [(x, y, -1)]
  Le -> [(x, y, 0)]
  Gt -> [(y, x, -1)]
  Ge -> [(y, x, 0)]
  Eq -> [(x, y, 0), (y, x, 0)]
  Ne -> []

-- a fact a - b <= c as the edge a -> b of weight c, and reversed
forward, backward :: [Fact] -> M.Map VId [(VId, Integer)]
forward fs = edgesOf [(a, b, c) | (a, b, c) <- fs]
backward fs = edgesOf [(b, a, c) | (a, b, c) <- fs]

edgesOf :: [Fact] -> M.Map VId [(VId, Integer)]
edgesOf fs = M.fromListWith (++)
  [(a, [(b, c)]) | ((a, b), c) <- M.toList (M.fromListWith min [((a, b), c) | (a, b, c) <- fs, a /= b])]

-- Shortest walk sums from src (src itself at 0). Relaxation runs from the
-- nodes that improved last round and stops at a fixed point, or after as
-- many rounds as there are nodes when contradictory facts make a negative
-- cycle (an unreachable block, where every bound is vacuously sound).
distances :: M.Map VId [(VId, Integer)] -> VId -> M.Map VId Integer
distances adj src = go (M.size adj + 1) (M.singleton src 0) [src]
  where
    go :: Int -> M.Map VId Integer -> [VId] -> M.Map VId Integer
    go 0 d _ = d
    go _ d [] = d
    go n d frontier =
      let offers = M.fromListWith min
            [ (w, dv + c) | v <- frontier, Just dv <- [M.lookup v d], (w, c) <- M.findWithDefault [] v adj ]
          better = M.filterWithKey (\w nd -> maybe True (nd <) (M.lookup w d)) offers
       in go (n - 1) (M.union better d) (M.keys better)

discharge :: Width -> Fn -> Fn
discharge width = dischargeWith width . summarize

-- with the function's shared facts (Codegen.Summary)
dischargeWith :: Width -> Summary -> Fn
dischargeWith width summary
  | not changed = fn
  | otherwise = sweep rewritten
  where
    fn = summaryFn summary
    (lo, hi) = intBounds width
    flow = summaryFlow summary
    doms = dominators flow
    liveBlocks = reachable flow
    byId = M.fromList [(bId b, b) | b <- fnBlocks fn]
    instrs = [i | b <- fnBlocks fn, S.member (bId b) liveBlocks, i <- bInstrs b]
    rawDefs = M.fromList [(v, op) | Instr (Just (v, _)) op <- instrs]
    -- Single-edge block parameters (such as splitEntryValues copies) denote
    -- the exact value passed on that unique dominating edge.
    inEdgesMap = M.fromListWith (++)
      [ (target, [(bId b, args)])
      | b <- fnBlocks fn
      , S.member (bId b) liveBlocks
      , (target, args) <- termSuccs (bTerm b) ]
    aliasesWith pre = M.fromList
      [ (param, arg)
      | b <- fnBlocks fn
      , bId b /= fnEntry fn
      , Just edges <- [M.lookup (bId b) inEdgesMap]
      , not (null edges)
      , all ((== length (bParams b)) . length . snd) edges
      , (idx, (param, _)) <- zip [0 ..] (bParams b)
      , [arg] <- [S.toList (S.delete param (S.fromList [pre (args !! idx) | (_, args) <- edges]))] ]
    follow aliases = go S.empty
      where
        go seen v
          | S.member v seen = v
          | Just w <- M.lookup v aliases, w /= v = go (S.insert v seen) w
          | otherwise = v
    resolveParam0 = follow (aliasesWith id)
    -- Every read of one String's byte length is one value: a String does
    -- not change. The reads are the flat OStrLen, the header load of a
    -- length or element fragment (Codegen.StringRead: the block entered
    -- only when the header test on that String passed), and the C entry's
    -- answer on the fragment's miss. So the fragment's join is that value
    -- too, and a bound on one read (an assumption, a guard) holds for the
    -- next read's own range test.
    lengthOf :: M.Map VId VId
    lengthOf = M.fromList (
      [ (v, resolveParam0 s) | Instr (Just (v, TInt)) (OStrLen s) <- instrs ]
      ++ [ (v, resolveParam0 s)
         | b <- fnBlocks fn
         , S.member (bId b) liveBlocks
         , [(p, _)] <- [M.findWithDefault [] (bId b) inEdgesMap]
         , Just pb <- [M.lookup p byId]
         , TCondBr q yes _ no _ <- [bTerm pb]
         , yes == bId b, yes /= no
         , Just (OVariantTest t 0 s') <- [M.lookup q rawDefs]
         , t == stringTypeId
         , Instr (Just (v, TInt)) (OLoad TInt a off) <- bInstrs b
         , off == stringLengthOffset
         , Just (OAddress s) <- [M.lookup a rawDefs]
         , resolveParam0 s == resolveParam0 s' ]
      ++ [ (v, resolveParam0 s)
         | Instr (Just (v, TInt)) (OUntag r) <- instrs
         , Just (OCall c [s]) <- [M.lookup r rawDefs]
         , calleeKind c == lengthEntry ])
    lengthRep = M.fromListWith min [(s, v) | (v, s) <- M.toList lengthOf]
    lengthAlias = M.fromList [(v, r) | (v, s) <- M.toList lengthOf, Just r <- [M.lookup s lengthRep], r /= v]
    paramAliases
      | M.null lengthOf = aliasesWith id
      | otherwise = M.union lengthAlias (aliasesWith (\v -> let w = resolveParam0 v in M.findWithDefault w w lengthAlias))
    resolveParam = follow paramAliases
    -- A pure operation repeated across blocks is the same value: resolve
    -- every such definition to one representative so a comparison's fact
    -- reaches an operation whose operand was untagged or projected again.
    shareable op = case op of
      OConstInt {} -> True; ONullary {} -> True; OBits {} -> True
      OAddress {} -> True; OIndex {} -> True; OIndexByte {} -> True; OVectorView {} -> True
      OField {} -> True; OTag {} -> True; OUntag {} -> True
      OTruth {} -> True; OBoolOf {} -> True; ONot {} -> True; OIsInt {} -> True
      OTagTest {} -> True; OVariantTest {} -> True; OVariantOf {} -> True
      OSymbol {} -> True; OFunValue {} -> True; OArithU {} -> True; OBit {} -> True; OCmp {} -> True
      _ -> False
    normOp = mapOpUses resolveParam
    reps = M.fromListWith (\a _ -> a) [(normOp op, v) | Instr (Just (v, _)) op <- instrs, shareable op]
    repOf = M.fromList [(v, r) | Instr (Just (v, _)) op <- instrs, shareable op, Just r <- [M.lookup (normOp op) reps]]
    resolve v =
      let v' = resolveParam v
       in M.findWithDefault v' v' repOf
    -- An exact comparison of tagged Ints is a fact about the same integers:
    -- the walks use it like a raw one. A tagged node has no bound of its own
    -- (it may be a bignum), so it bounds nothing through the domain's range.
    cmps = M.fromList ([(resolve v, (o, resolve a, resolve b)) | Instr (Just (v, TPred)) (OCmp o a b) <- instrs]
                       ++ [(resolve v, (o, resolve a, resolve b)) | Instr (Just (v, TPred)) (OCmpVal o a b) <- instrs])
    tagged = S.fromList ([v | Instr (Just (v, TVal)) _ <- instrs] ++ [v | b <- fnBlocks fn, (v, TVal) <- bParams b])
    -- a tag of a raw Int is that Int (an identity, true wherever both exist)
    tagFacts = concat [[(rv, rx, 0), (rx, rv, 0)] | Instr (Just (v, TVal)) (OTag x) <- instrs, let rv = resolve v, let rx = resolve x, rv /= rx]
    domHi v = if S.member v tagged then Nothing else Just hi
    domLo v = if S.member v tagged then Nothing else Just lo
    rawConsts = M.fromList [(resolve v, n) | Instr (Just (v, TInt)) (OConstInt n) <- instrs]
    -- a tagged literal is that literal too
    consts = M.union rawConsts (M.fromList [(resolve v, n) | Instr (Just (v, TVal)) (OTag x) <- instrs, Just n <- [M.lookup (resolve x) rawConsts]])
    -- Direct producer bounds: constants, string byte lengths (>= 0), byte reads
    -- (0..255), and bitwise AND with a non-negative constant mask (in 0..mask).
    -- Values statically known to be non-zero: bitwise OR with any non-zero
    -- constant always has at least one bit set, regardless of the other operand.
    nonZero :: S.Set VId
    nonZero = S.union rawNonZero taggedNonZero
      where
        rawNonZero = S.fromList
          [ resolve v
          | Instr (Just (v, TInt)) (OBit BOr a b) <- instrs
          , maybe False (/= 0) (M.lookup (resolve a) consts) || maybe False (/= 0) (M.lookup (resolve b) consts) ]
        taggedNonZero = S.fromList
          [ resolve v
          | Instr (Just (v, TVal)) (OTag x) <- instrs
          , S.member (resolve x) rawNonZero ]
    producerBounds :: M.Map VId (Integer, Integer)
    producerBounds = M.fromListWith (\(l1, u1) (l2, u2) -> (max l1 l2, min u1 u2)) $ [(capNode, (capValue, capValue)) | capped] ++ [(resolve v, (0, hi)) | v <- M.keys lengthOf] ++ concat
      [ case op of
          OConstInt n -> [(resolve v, (n, n))]
          OVectorView part _ | capped, lengthPart part -> [(resolve v, (0, capValue))]
          OLoadByte _ _ -> [(resolve v, (0, 255))]
          OCharAt _ _ -> [(resolve v, (0, 255))]
          OBit BAnd a b
            | Just m <- M.lookup (resolve b) consts, m >= 0 -> [(resolve v, (0, min hi m))]
            | Just m <- M.lookup (resolve a) consts, m >= 0 -> [(resolve v, (0, min hi m))]
          _ -> []
      | Instr (Just (v, TInt)) op <- instrs ]
    -- Difference facts established after an arithmetic instruction completes
    -- without trapping: v = x + k => v - x <= k and x - v <= -k.
    instrFacts :: Instr -> [Fact]
    instrFacts = \case
      Instr (Just (v, TInt)) (OArith o x y) -> stepFacts o v x y
      Instr (Just (v, TInt)) (OArithU o x y) -> stepFacts o v x y
      -- exact Int arithmetic never wraps: the step holds as written
      Instr (Just (v, TVal)) (OArithVal o x y) -> stepFacts o v x y
      Instr (Just (v, TInt)) (OVectorView part _) | capped, lengthPart part -> [(resolve v, capNode, 0)]
      Instr _ (OCall c (a : _))
        | capped, Foreign _ <- calleeKind c, vectorEntry (calleeName c), Just (OTag x) <- M.lookup a rawDefs ->
            [(resolve x, capNode, -1), (capNode, resolve x, capValue)]
      _ -> []
    -- No vector holds more than 2^57 elements on a 64-bit target: no
    -- 64-bit target maps more than 2^57 bytes of virtual addresses, and
    -- every element takes at least one byte of its column (runtime/vec.c
    -- keeps each in a word slot). A column only grows by allocating its
    -- whole new size first (col_grow, h_range, col_copy, mm_cols), and an
    -- allocation that large fails visibly ("allocation size overflow" or
    -- fpr_exhausted) before any length is stored, so this adds no trap and
    -- no runtime cap. So a flat view's length is at most 2^57,
    -- and a vector C entry that returns was given an index in [0, 2^57):
    -- h_get, h_peek_get, h_at, h_set and h_put trap otherwise. Both facts
    -- relate to one constant node (capNode, exactly 2^57), so a join of a
    -- view's fast path and the C slow path keeps the index's upper bound
    -- and `i + 1` after either is proven not to overflow (C6 stage 2).
    capped = width == W64
    capValue = 2 ^ (57 :: Int) :: Integer
    capNode = VId (1 + maximum (0 : [n | b <- fnBlocks fn, (VId n, _) <- bParams b] ++ [n | b <- fnBlocks fn, Instr (Just (VId n, _)) _ <- bInstrs b]))
    lengthPart part = part `elem` [ViewLength, ViewIntLength, ViewFloatLength]
    vectorEntry n = any (`isPrefixOf` n) ["$vec.get", "$vec.at", "$vec.set", "$vec.put"] || n `elem` ["Vec.get", "Vec.at", "Vec.set", "Vec.put"]
    stepFacts o v x y =
      let rv = resolve v; rx = resolve x; ry = resolve y
       in case o of
            Add
              | Just k <- M.lookup ry consts, rv /= rx -> [(rv, rx, k), (rx, rv, negate k)]
              | Just k <- M.lookup rx consts, rv /= ry -> [(rv, ry, k), (ry, rv, negate k)]
            Sub
              | Just k <- M.lookup ry consts, rv /= rx -> [(rv, rx, negate k), (rx, rv, k)]
            _ -> []
    blockInstrFacts :: M.Map BId [Fact]
    blockInstrFacts = M.fromList [(bId b, concatMap instrFacts (bInstrs b)) | b <- fnBlocks fn]
    edgeFacts = M.fromListWith (++) (
      [ ((bId b, target), facts)
      | b <- fnBlocks fn
      , S.member (bId b) liveBlocks
      , TCondBr p yes _ no _ <- [bTerm b]
      -- A single predecessor BLOCK does not imply a single incoming EDGE:
      -- when both outcomes converge here, neither condition is established.
      , yes /= no
      , Just (o, x, y) <- [M.lookup (resolve p) cmps]
      , (target, o') <- [(yes, o), (no, negateCmp o)]
      , let facts = factsOf o' x y
      , not (null facts) ]
      ++ [ (edge, [(x, y, 0), (y, x, 0)])
         | (edge, (True, x, y)) <- eqEdges
         , M.member x consts || M.member y consts ])
    -- Equality tests. Structural equality with a literal Int is equality
    -- of Ints; an inequality with zero says the other side is not zero.
    eqTests :: M.Map VId (Bool, VId, VId)
    eqTests = M.fromList ([(resolve v, (e, resolve a, resolve b)) | Instr (Just (v, TPred)) (OEqVal e a b) <- instrs]
                          ++ [(v, (o == Eq, a, b)) | (v, (o, a, b)) <- M.toList cmps, o `elem` [Eq, Ne]])
    eqEdges :: [((BId, BId), (Bool, VId, VId))]
    eqEdges =
      [ ((bId b, target), (equal, x, y))
      | b <- fnBlocks fn
      , S.member (bId b) liveBlocks
      , TCondBr p yes _ no _ <- [bTerm b]
      , yes /= no
      , Just (e, x, y) <- [M.lookup (resolve p) eqTests]
      , (target, equal) <- [(yes, e), (no, not e)] ]
    edgeNonZero :: M.Map (BId, BId) (S.Set VId)
    edgeNonZero = M.fromListWith S.union
      [ (edge, S.singleton v)
      | (edge, (False, x, y)) <- eqEdges
      , v <- [x | M.lookup y consts == Just 0] ++ [y | M.lookup x consts == Just 0] ]
    -- the values known not to be zero in a block: every path to it crossed
    -- an edge that said so
    nonZeroAt :: BId -> S.Set VId
    nonZeroAt bid = S.unions (nonZero : [ M.findWithDefault S.empty (p, s) edgeNonZero
                                         | s <- S.toList (M.findWithDefault S.empty bid doms)
                                         , [(p, _)] <- [M.findWithDefault [] s inEdgesMap] ])
    -- Single-incoming-edge facts and strictly-dominating instruction facts.
    singleEdgeFacts s = case M.findWithDefault [] s inEdgesMap of
      [(p, _)] -> M.findWithDefault [] (p, s) edgeFacts
      _ -> []
    baseBlockFacts :: M.Map BId [Fact]
    baseBlockFacts = M.fromList
      [ (bid, edgeEntered ++ domInstrEntered)
      | b <- fnBlocks fn
      , let bid = bId b
      , let domSet = M.findWithDefault S.empty bid doms
      , let edgeEntered = concat [singleEdgeFacts s | s <- S.toList domSet]
      , let domInstrEntered = concat [M.findWithDefault [] s blockInstrFacts | s <- S.toList domSet, s /= bid] ]
    -- One-step transitive closure so join intersection sees chained bounds
    -- such as (i <= v1 - 1 && v1 <= n) alongside direct (i <= n - 1).
    closeOnce :: [Fact] -> [Fact]
    closeOnce fs =
      let m0 = M.fromListWith min [((a, b), c) | (a, b, c) <- fs, a /= b]
          out = M.fromListWith (++) [(a, [(b, c)]) | ((a, b), c) <- M.toList m0]
          m1 = M.fromListWith min
            [ ((a, c), k1 + k2)
            | ((a, b), k1) <- M.toList m0
            , (c, k2) <- M.findWithDefault [] b out
            , a /= c ]
       in [ (a, b, c) | ((a, b), c) <- M.toList (M.unionWith min m0 m1) ]
    endFactsOf p = M.findWithDefault [] p baseBlockFacts ++ M.findWithDefault [] p blockInstrFacts
    outFactsOnEdge p s = closeOnce (endFactsOf p ++ M.findWithDefault [] (p, s) edgeFacts)
    -- Multi-predecessor acyclic join facts: a bound (a - b <= c_i) established
    -- on every incoming edge to s holds with max_i c_i at s.
    joinOwnFacts :: M.Map BId [Fact]
    joinOwnFacts = M.fromList
      [ (bid, common)
      | b <- fnBlocks fn
      , let bid = bId b
      , bid /= fnEntry fn
      , let edges = M.findWithDefault [] bid inEdgesMap
      , length edges >= 2
      , all (\(p, _) -> S.notMember bid (M.findWithDefault S.empty p doms)) edges
      , let edgeMaps = [M.fromListWith min [((x, y), c) | (x, y, c) <- outFactsOnEdge p bid] | (p, _) <- edges]
      , let common = case edgeMaps of
              m : ms -> [(x, y, c) | ((x, y), c) <- M.toList (foldl' (M.intersectionWith max) m ms)]
              [] -> [] ]
    preLoopFacts :: M.Map BId [Fact]
    preLoopFacts = M.fromList
      [ (bid, M.findWithDefault [] bid baseBlockFacts ++ concat [M.findWithDefault [] s joinOwnFacts | s <- S.toList (M.findWithDefault S.empty bid doms)])
      | b <- fnBlocks fn, let bid = bId b ]
    -- Bounds under a given fact set and optional extra lower/upper maps.
    -- ub x = min over walks x -> v of (sum + v's own upper bound), and lb
    -- the mirror over reversed facts. Any walk's sum is a valid bound, so
    -- shortest distances give the same answers the old search over every
    -- simple path did, in polynomial time: on a function of many diamonds
    -- (QOS's guishell main) the path search never finished.
    ubWith extraUB fs x = minimum'
      [ d + o | (v, d) <- M.toList (distances (forward fs) x), Just o <- [own v] ]
      where
        own v = minimum' (catMaybes [snd <$> M.lookup v producerBounds, M.lookup v extraUB, domHi v])
    lbWith extraLB fs x = maximum'
      [ o - d | (v, d) <- M.toList (distances (backward fs) x), Just o <- [own v] ]
      where
        own v = maximum' (catMaybes [fst <$> M.lookup v producerBounds, M.lookup v extraLB, domLo v])
    minimum' xs = if null xs then Nothing else Just (minimum xs)
    maximum' xs = if null xs then Nothing else Just (maximum xs)
    diffUBWith extraLB extraUB fs a b =
      minimum' (catMaybes (walk : [Just (u - l) | Just u <- [ubWith extraUB fs a], Just l <- [lbWith extraLB fs b]]))
      where
        walk = M.lookup b (distances (forward fs) a)
    leq :: Maybe Integer -> Integer -> Bool
    leq (Just n) c = n <= c
    leq Nothing _ = False
    -- Natural-loop / self-loop monotone induction bounds at header h:
    -- when every back-edge step is non-decreasing (r >= u), u >= entry arg;
    -- when every back-edge step is non-increasing (r <= u), u <= entry arg.
    loopHeaderResults :: M.Map BId ([Fact], M.Map VId Integer, M.Map VId Integer)
    loopHeaderResults = M.fromList
      [ (hid, (concat fss, M.unions lbs, M.unions ubs))
      | h <- fnBlocks fn
      , let hid = bId h
      , hid /= fnEntry fn
      , S.member hid liveBlocks
      , let edges = M.findWithDefault [] hid inEdgesMap
      , let (backEdges, entryEdges) = spanPartition (\(p, _) -> S.member hid (M.findWithDefault S.empty p doms)) edges
      , not (null backEdges) && not (null entryEdges)
      , let results = [inductParam h entryEdges backEdges idx param | (idx, param) <- zip [0 ..] (bParams h)]
      , let fss = [f | (f, _, _) <- results]
      , let lbs = [l | (_, l, _) <- results]
      , let ubs = [u | (_, _, u) <- results] ]
    spanPartition p xs = ([x | x <- xs, p x], [x | x <- xs, not (p x)])
    inductParam h entryEdges backEdges idx (param, paramTy) = case loopIntVar of
      Nothing -> ([], M.empty, M.empty)
      Just u ->
        let backInts = [(latch, argInt u (args !! idx)) | (latch, args) <- backEdges]
            entryInts = [(e, argInt u (args !! idx)) | (e, args) <- entryEdges]
            latchFacts l = M.findWithDefault [] l preLoopFacts ++ M.findWithDefault [] l blockInstrFacts
            nonDecreasing = all (\(l, mr) -> case mr of
              Just r -> r == u || leq (diffUBWith M.empty M.empty (latchFacts l) u r) 0
              Nothing -> False) backInts
            nonIncreasing = all (\(l, mr) -> case mr of
              Just r -> r == u || leq (diffUBWith M.empty M.empty (latchFacts l) r u) 0
              Nothing -> False) backInts
            relLB = case entryInts of
              [(_, Just a0)] | nonDecreasing && a0 /= u -> [(a0, u, 0)]
              _ -> []
            relUB = case entryInts of
              [(_, Just a0)] | nonIncreasing && a0 /= u -> [(u, a0, 0)]
              _ -> []
            entryLBs = [l | (e, Just ae) <- entryInts, Just l <- [lbWith M.empty (outFactsOnEdge e (bId h)) ae]]
            entryUBs = [u' | (e, Just ae) <- entryInts, Just u' <- [ubWith M.empty (outFactsOnEdge e (bId h)) ae]]
            entryMin = minimum entryLBs
            entryMax = maximum entryUBs
            -- Even when a back-edge step is not a constant add/sub (e.g.,
            -- `r = u * 10 - d` with `u <= 0` and `d >= 0`), if assuming the
            -- entry bound `u <= entryMax` (or `u >= entryMin`) implies every
            -- back-edge value `r` also satisfies `r <= entryMax` (or `r >= entryMin`),
            -- the bound holds inductively on every iteration.
            inductiveLB = length entryLBs == length entryInts && (nonDecreasing || all (\(l, mr) -> case mr of
              Just r -> r == u || maybe False (>= entryMin) (varLB (M.singleton u entryMin) M.empty (latchFacts l) r)
              Nothing -> False) backInts)
            inductiveUB = length entryUBs == length entryInts && (nonIncreasing || all (\(l, mr) -> case mr of
              Just r -> r == u || maybe False (<= entryMax) (varUB M.empty (M.singleton u entryMax) (latchFacts l) r)
              Nothing -> False) backInts)
            extraLB = if inductiveLB then M.singleton u entryMin else M.empty
            extraUB = if inductiveUB then M.singleton u entryMax else M.empty
         in (relLB ++ relUB, extraLB, extraUB)
      where
        loopIntVar = case paramTy of
          TInt -> Just (resolve param)
          TVal -> case [resolve w | b <- fnBlocks fn, S.member (bId h) (M.findWithDefault S.empty (bId b) doms),
                                    Instr (Just (w, TInt)) (OUntag p') <- bInstrs b, p' == param] of
            w : _ -> Just w
            [] -> Nothing
          _ -> Nothing
        argInt u arg = case paramTy of
          TInt -> Just (resolve arg)
          TVal
            | arg == param -> Just u
            | Just (OTag x) <- M.lookup arg rawDefs -> Just (resolve x)
            | otherwise -> Nothing
          _ -> Nothing
    blockFacts0 :: M.Map BId ([Fact], M.Map VId Integer, M.Map VId Integer)
    blockFacts0 = M.fromList
      [ (bid, (base ++ loopFs, loopLB, loopUB))
      | b <- fnBlocks fn
      , let bid = bId b
      , let domSet = M.findWithDefault S.empty bid doms
      , let base = tagFacts ++ M.findWithDefault [] bid preLoopFacts
      , let loopFs = concat [fs | s <- S.toList domSet, Just (fs, _, _) <- [M.lookup s loopHeaderResults]]
      , let loopLB = M.unionsWith max [l | s <- S.toList domSet, Just (_, l, _) <- [M.lookup s loopHeaderResults]]
      , let loopUB = M.unionsWith min [u | s <- S.toList domSet, Just (_, _, u) <- [M.lookup s loopHeaderResults]] ]
    -- The word of a tagged Int the facts keep inside the small range is
    -- that Int: its untagging is the same integer (true wherever both
    -- exist). A big integer's word is a pointer, so the identity needs the
    -- bounds, taken from the facts at the start of the untagging block.
    untagFacts :: M.Map BId [Fact]
    untagFacts = M.fromList
      [ (bId b, fs')
      | b <- fnBlocks fn
      , let (fs, elb, eub) = M.findWithDefault ([], M.empty, M.empty) (bId b) blockFacts0
      , let mentioned = S.fromList (concat [[x, y] | (x, y, _) <- fs])
      , let fs' = concat
              [ [(rv, rx, 0), (rx, rv, 0)]
              | Instr (Just (v, TInt)) (OUntag x) <- bInstrs b
              , let rv = resolve v
              , let rx = resolve x
              , rv /= rx
              , S.member rx tagged
              , S.member rx mentioned
              , Just l <- [varLB elb eub fs rx], l >= lo
              , Just u <- [varUB elb eub fs rx], u <= hi ]
      , not (null fs') ]
    blockFacts :: M.Map BId ([Fact], M.Map VId Integer, M.Map VId Integer)
    blockFacts
      | M.null untagFacts = blockFacts0
      | otherwise = M.mapWithKey (\bid (fs, l, u) ->
          (fs ++ concat [M.findWithDefault [] s untagFacts | s <- S.toList (M.findWithDefault S.empty bid doms)], l, u)) blockFacts0
    factsAt d = M.findWithDefault ([], M.empty, M.empty) d blockFacts
    -- a comparison holds by a difference walk, or by the two values' own
    -- ranges (a product or a sum of bounded values has a range and no walk:
    -- `7 * i + 3 >= 0` under `0 <= i`, the lower half of a bounds test)
    cmpHolds nz extraLB extraUB fs o a b = cmpWalk extraLB extraUB fs o a b || cmpRange extraLB extraUB fs o (resolve a) (resolve b) || cmpNonZero nz o (resolve a) (resolve b)
    cmpNonZero nz Ne x y = (S.member x nz && M.lookup y consts == Just 0) || (S.member y nz && M.lookup x consts == Just 0)
    cmpNonZero _ _ _ _ = False
    cmpRange extraLB extraUB fs o a b =
      let below x y c = case (varUB extraLB extraUB fs x, varLB extraLB extraUB fs y) of
            (Just u, Just l) -> u - l <= c
            _ -> False
       in case o of
            Lt -> below a b (-1)
            Le -> below a b 0
            Gt -> below b a (-1)
            Ge -> below b a 0
            Eq -> below a b 0 && below b a 0
            Ne -> below a b (-1) || below b a (-1)
    cmpWalk extraLB extraUB fs o a b = case o of
      Lt -> leq (diffUBWith extraLB extraUB fs (resolve a) (resolve b)) (-1)
      Le -> leq (diffUBWith extraLB extraUB fs (resolve a) (resolve b)) 0
      Gt -> leq (diffUBWith extraLB extraUB fs (resolve b) (resolve a)) (-1)
      Ge -> leq (diffUBWith extraLB extraUB fs (resolve b) (resolve a)) 0
      Eq -> leq (diffUBWith extraLB extraUB fs (resolve a) (resolve b)) 0
         && leq (diffUBWith extraLB extraUB fs (resolve b) (resolve a)) 0
      Ne -> leq (diffUBWith extraLB extraUB fs (resolve a) (resolve b)) (-1)
         || leq (diffUBWith extraLB extraUB fs (resolve b) (resolve a)) (-1)
    -- the no-overflow proof for x + k / x - k: one side is the domain's,
    -- the other must come from the facts
    fitsAdd extraLB extraUB fs x k
      | k > 0 = maybe False (\u -> u + k <= hi) (ubWith extraUB fs x)
      | k < 0 = maybe False (\l -> l + k >= lo) (lbWith extraLB fs x)
      | otherwise = True
    -- When a comparison establishes `x >= y` where `y = (a + b) / d` (with
    -- `d > 0` and `a + b <= 0`), we have `x * d >= a + b - (d - 1)`; similarly
    -- `x <= (a + b) / d` (with `d > 0` and `a + b >= 0`) implies
    -- `x * d <= a + b + (d - 1)`. This discharges the `acc * 10 - d` steps in
    -- decimal parsers guarded by `acc < (intMin + d) / 10` or `acc <= (intMax - d) / 10`.
    divMulLB extraLB extraUB fs x k = minimum'
      [ lab - (k - 1) + c * k
      | (q, x', c) <- fs
      , x' == x
      , Just (ab, d) <- [divOf q]
      , Just dv <- [M.lookup (resolve d) consts]
      , dv == k
      , Just uab <- [ubWith extraUB fs (resolve ab)]
      , uab <= 0
      , Just lab <- [lbWith extraLB fs (resolve ab)] ]
    divMulUB extraLB extraUB fs x k = maximum'
      [ uab + (k - 1) + c * k
      | (x', q, c) <- fs
      , x' == x
      , Just (ab, d) <- [divOf q]
      , Just dv <- [M.lookup (resolve d) consts]
      , dv == k
      , Just lab <- [lbWith extraLB fs (resolve ab)]
      , lab >= 0
      , Just uab <- [ubWith extraUB fs (resolve ab)] ]
    -- Exact `x * d - a >= -(d - 1)` when `x >= a / d` and `a <= 0`: even when
    -- `x * d` alone only satisfies `x * d >= intMin` (when `a = intMin + r`
    -- with `0 <= r < d`), subtracting `r` satisfies `x * d - r >= a - (d - 1) - r = intMin - (d - 1)`?
    -- Wait: when `a = m + r` (`m = intMin`, `0 <= r <= d - 1`), for any `r` in `0..d-1`:
    -- if `x >= (m + r) `quot` d`, does `x * d - r >= m` ALWAYS hold?
    -- Proof: let `m = q0 * d - rem0` where `0 <= rem0 < d` (since `m < 0`, `m `quot` d = q0` when `rem0 == 0` or `q0` with `m = q0 * d - rem0`).
    -- Since `0 <= r < d`:
    --   * If `r <= rem0`: `m + r <= q0 * d < 0`, so `(m + r) `quot` d = q0`.
    --     Then `x >= q0` implies `x * d - r >= q0 * d - r >= q0 * d - rem0 = m`!
    --   * If `r > rem0`: `m + r = q0 * d + (r - rem0) = (q0 + 1) * d - (d - (r - rem0))`,
    --     and since `0 < d - (r - rem0) < d` (as `1 <= r - rem0 < d`), `(m + r) `quot` d = q0 + 1`!
    --     Then `x >= q0 + 1` implies `x * d - r >= (q0 + 1) * d - r = q0 * d + (d - r) > q0 * d - rem0 = m`!
    -- Q.E.D.! Whenever `x >= (m + r) `quot` d` with `m <= 0` and `0 <= r < d`,
    -- `x * d - r >= m` holds EXACTLY for EVERY integer `m <= 0` and `0 <= r < d`!
    quotSubSafe extraLB extraUB fs prod r = case M.lookup prod rawDefs of
      Just op | Just (a, b) <- mulPair op ->
        let ra = resolve a; rb = resolve b
            check x k = k > 0 && or
              [ lm >= lo
              | (q, x', 0) <- fs
              , x' == x
              , Just (ab, d) <- [divOf q]
              , M.lookup (resolve d) consts == Just k
              , Just (m, r') <- [addPair (resolve ab)]
              , r' == r
              , Just lr <- [lbWith extraLB fs r]
              , Just ur <- [ubWith extraUB fs r]
              , lr >= 0 && ur < k
              , Just um <- [ubWith extraUB fs m]
              , um <= 0
              , Just lm <- [lbWith extraLB fs m] ]
         in case (M.lookup ra consts, M.lookup rb consts) of
              (_, Just k) -> check ra k
              (Just k, _) -> check rb k
              _ -> False
      _ -> False
    quotAddSafe extraLB extraUB fs prod r = case M.lookup prod rawDefs of
      Just op | Just (a, b) <- mulPair op ->
        let ra = resolve a; rb = resolve b
            check x k = k > 0 && or
              [ um <= hi
              | (x', q, 0) <- fs
              , x' == x
              , Just (ab, d) <- [divOf q]
              , M.lookup (resolve d) consts == Just k
              , Just (m, r') <- [subPair (resolve ab)]
              , r' == r
              , Just lr <- [lbWith extraLB fs r]
              , Just ur <- [ubWith extraUB fs r]
              , lr >= 0 && ur < k
              , Just lm <- [lbWith extraLB fs m]
              , lm >= 0
              , Just um <- [ubWith extraUB fs m] ]
         in case (M.lookup ra consts, M.lookup rb consts) of
              (_, Just k) -> check ra k
              (Just k, _) -> check rb k
              _ -> False
      _ -> False
    addPair v = case M.lookup v rawDefs of
      Just (OArith Add a b) -> Just (resolve a, resolve b)
      Just (OArithU Add a b) -> Just (resolve a, resolve b)
      Just (OArithVal Add a b) -> Just (resolve a, resolve b) -- exact: the same sum
      _ -> Nothing
    subPair v = case M.lookup v rawDefs of
      Just (OArith Sub a b) -> Just (resolve a, resolve b)
      Just (OArithU Sub a b) -> Just (resolve a, resolve b)
      Just (OArithVal Sub a b) -> Just (resolve a, resolve b) -- exact: the same sum
      _ -> Nothing
    divOf v = case M.lookup v rawDefs of
      Just (OArith Div a b) -> Just (a, b)
      Just (OArithU Div a b) -> Just (a, b)
      _ -> Nothing
    mulBounds extraLB extraUB fs v = case M.lookup v rawDefs of
      Just op | Just (a, b) <- mulPair op ->
        let ra = resolve a; rb = resolve b
            direct = case (lbWith extraLB fs ra, ubWith extraUB fs ra, lbWith extraLB fs rb, ubWith extraUB fs rb) of
              (Just lx, Just ux, Just ly, Just uy) ->
                let ps = [lx * ly, lx * uy, ux * ly, ux * uy]
                 in Just (minimum ps, maximum ps)
              _ -> Nothing
            fromDiv x k | k > 0 =
              let l = maximum' (catMaybes [fmap fst direct, divMulLB extraLB extraUB fs x k])
                  u = minimum' (catMaybes [fmap snd direct, divMulUB extraLB extraUB fs x k])
               in case (l, u) of (Just lv, Just uv) -> Just (lv, uv); _ -> direct
            fromDiv _ _ = direct
         in case (M.lookup ra consts, M.lookup rb consts) of
              (_, Just k) -> fromDiv ra k
              (Just k, _) -> fromDiv rb k
              _ -> direct
      _ -> Nothing
    mulPair (OArith Mul a b) = Just (a, b)
    mulPair (OArithU Mul a b) = Just (a, b)
    mulPair (OArithVal Mul a b) = Just (a, b)
    mulPair _ = Nothing
    varLB :: M.Map VId Integer -> M.Map VId Integer -> [Fact] -> VId -> Maybe Integer
    varLB = varLBDepth 3
    varUB :: M.Map VId Integer -> M.Map VId Integer -> [Fact] -> VId -> Maybe Integer
    varUB = varUBDepth 3
    varLBDepth :: Int -> M.Map VId Integer -> M.Map VId Integer -> [Fact] -> VId -> Maybe Integer
    varLBDepth 0 extraLB _ fs v = lbWith extraLB fs v
    varLBDepth d extraLB extraUB fs v = maximum' (catMaybes [lbWith extraLB fs v, fst <$> mulBounds extraLB extraUB fs v, fst <$> subBounds (d - 1) extraLB extraUB fs v, fst <$> addBounds (d - 1) extraLB extraUB fs v])
    varUBDepth :: Int -> M.Map VId Integer -> M.Map VId Integer -> [Fact] -> VId -> Maybe Integer
    varUBDepth 0 _ extraUB fs v = ubWith extraUB fs v
    varUBDepth d extraLB extraUB fs v = minimum' (catMaybes [ubWith extraUB fs v, snd <$> mulBounds extraLB extraUB fs v, snd <$> subBounds (d - 1) extraLB extraUB fs v, snd <$> addBounds (d - 1) extraLB extraUB fs v])
    subBounds d extraLB extraUB fs v = case subPair v of
      Just (a, b) -> case (varLBDepth d extraLB extraUB fs a, varUBDepth d extraLB extraUB fs a, varLBDepth d extraLB extraUB fs b, varUBDepth d extraLB extraUB fs b) of
        (Just lx, Just ux, Just ly, Just uy) -> Just (lx - uy, ux - ly)
        _ -> Nothing
      Nothing -> Nothing
    addBounds d extraLB extraUB fs v = case addPair v of
      Just (a, b) -> case (varLBDepth d extraLB extraUB fs a, varUBDepth d extraLB extraUB fs a, varLBDepth d extraLB extraUB fs b, varUBDepth d extraLB extraUB fs b) of
        (Just lx, Just ux, Just ly, Just uy) -> Just (lx + ly, ux + uy)
        _ -> Nothing
      Nothing -> Nothing
    fitsRange extraLB extraUB fs x y o = case (varLB extraLB extraUB fs x, varUB extraLB extraUB fs x, varLB extraLB extraUB fs y, varUB extraLB extraUB fs y) of
      (Just lx, Just ux, Just ly, Just uy) -> case o of
        Add -> lx + ly >= lo && ux + uy <= hi
        Sub -> lx - uy >= lo && ux - ly <= hi
        Mul ->
          let ps = [lx * ly, lx * uy, ux * ly, ux * uy]
           in minimum ps >= lo && maximum ps <= hi
        _ -> False
      _ -> False
    arithProof nz extraLB extraUB fs o x y =
      let rx = resolve x; ry = resolve y
       in case o of
            Add -> case (M.lookup rx consts, M.lookup ry consts) of
              (_, Just k) | fitsAdd extraLB extraUB fs rx k -> True
              (Just k, _) | fitsAdd extraLB extraUB fs ry k -> True
              _
                | Just lx <- varLB extraLB extraUB fs rx, Just ly <- varLB extraLB extraUB fs ry, lx + ly >= lo, quotAddSafe extraLB extraUB fs rx ry -> True
                | Just lx <- varLB extraLB extraUB fs rx, Just ly <- varLB extraLB extraUB fs ry, lx + ly >= lo, quotAddSafe extraLB extraUB fs ry rx -> True
                | otherwise -> fitsRange extraLB extraUB fs rx ry Add
            Sub
              | Just k <- M.lookup ry consts, fitsAdd extraLB extraUB fs rx (negate k) -> True
              | Just ux <- varUB extraLB extraUB fs rx, Just ly <- varLB extraLB extraUB fs ry, ux - ly <= hi, quotSubSafe extraLB extraUB fs rx ry -> True
              | otherwise -> fitsRange extraLB extraUB fs rx ry Sub
            Mul -> case (M.lookup rx consts, M.lookup ry consts) of
              (_, Just k) | k > 0, Just l <- divMulLB extraLB extraUB fs rx k, Just u <- varUB extraLB extraUB fs rx, l >= lo && u * k <= hi -> True
              (_, Just k) | k > 0, Just u <- divMulUB extraLB extraUB fs rx k, Just l <- varLB extraLB extraUB fs rx, l * k >= lo && u <= hi -> True
              (Just k, _) | k > 0, Just l <- divMulLB extraLB extraUB fs ry k, Just u <- varUB extraLB extraUB fs ry, l >= lo && u * k <= hi -> True
              (Just k, _) | k > 0, Just u <- divMulUB extraLB extraUB fs ry k, Just l <- varLB extraLB extraUB fs ry, l * k >= lo && u <= hi -> True
              _ -> fitsRange extraLB extraUB fs rx ry Mul
            Div ->
              let divisorNonZero =
                    S.member ry nz
                      || maybe False (> 0) (varLB extraLB extraUB fs ry)
                      || maybe False (< 0) (varUB extraLB extraUB fs ry)
                  noMinNegOne =
                    maybe False (> lo) (varLB extraLB extraUB fs rx)
                      || maybe False (/= (-1)) (M.lookup ry consts)
                      || maybe False (>= 0) (varLB extraLB extraUB fs ry)
                      || maybe False (< (-1)) (varUB extraLB extraUB fs ry)
               in divisorNonZero && noMinNegOne
    -- Walk instructions top-down so a checked arithmetic instruction is
    -- proven only from facts established BEFORE it, then contributes its
    -- post-fact (v = x +/- k) to subsequent instructions and the terminator.
    rewrite next b = (next', (bInstrs' /= bInstrs b || term' /= bTerm b, b {bInstrs = bInstrs', bTerm = term'}))
      where
        (fs0, extraLB, extraUB) = factsAt (bId b)
        nz = nonZeroAt (bId b)
        ((next', fsEnd), revInstrs) = foldl' stepInstr ((next, fs0), []) (bInstrs b)
        bInstrs' = reverse revInstrs
        -- a tagged Int the facts keep inside the small range is not a big
        -- integer: its word can be untagged
        small fs v = case (varLB extraLB extraUB fs (resolve v), varUB extraLB extraUB fs (resolve v)) of
          (Just l, Just u) -> l >= lo && u <= hi
          _ -> False
        stepInstr ((n, fs), acc) i = case i of
          Instr (Just (v, TInt)) (OArith o x y)
            | o `elem` [Add, Sub, Mul, Div], arithProof nz extraLB extraUB fs o x y ->
                let i' = Instr (Just (v, TInt)) (OArithU o x y) in ((n, fs ++ instrFacts i'), i' : acc)
          Instr (Just (v, TVal)) (OArithVal o x y)
            | o `elem` [Add, Sub, Mul, Div], small fs x, small fs y, arithProof nz extraLB extraUB fs o x y ->
                let (a, b', r) = (VId n, VId (n + 1), VId (n + 2))
                    raw = [ Instr (Just (a, TInt)) (OUntag x), Instr (Just (b', TInt)) (OUntag y),
                            Instr (Just (r, TInt)) (OArithU o a b'), Instr (Just (v, TVal)) (OTag r) ]
                 in ((n + 3, fs ++ instrFacts i), reverse raw ++ acc)
          Instr (Just (v, TPred)) (OCmpVal o x y)
            | small fs x, small fs y ->
                let (a, b') = (VId n, VId (n + 1))
                    raw = [ Instr (Just (a, TInt)) (OUntag x), Instr (Just (b', TInt)) (OUntag y),
                            Instr (Just (v, TPred)) (OCmp o a b') ]
                 in ((n + 2, fs), reverse raw ++ acc)
          _ -> ((n, fs ++ instrFacts i), i : acc)
        term' = case bTerm b of
          TCondBr p yes ys no ns
            | Just (o, a, b') <- M.lookup (resolve p) cmps
            , cmpHolds nz extraLB extraUB fsEnd o a b' -> TBr yes ys
            | Just (o, a, b') <- M.lookup (resolve p) cmps
            , cmpHolds nz extraLB extraUB fsEnd (negateCmp o) a b' -> TBr no ns
            -- an equality test the facts decide: a value known not to be
            -- zero, or two values the bounds separate
            | Just (e, a, b') <- M.lookup (resolve p) eqTests
            , M.notMember (resolve p) cmps
            , cmpHolds nz extraLB extraUB fsEnd Ne a b' -> if e then TBr no ns else TBr yes ys
            -- a raw-Int copy's fit test (Codegen.RawInts): the exact result
            -- stays small when the operands' bounds say so
            | Just (OArithFits o x y) <- M.lookup p rawDefs
            , o `elem` [Add, Sub, Mul, Div]
            , arithProof nz extraLB extraUB fsEnd o x y -> TBr yes ys
          t -> t
    -- new values are numbered after every existing one and the cap node
    firstNew = let VId top = capNode in top + 1
    results = snd (mapAccumL rewrite firstNew (fnBlocks fn))
    changed = any fst results
    rewritten = fn {fnBlocks = map snd results}
    -- threading a branch can orphan its untaken arm's blocks
    sweep f =
      let live = reachable (summaryFlow (carry summary f))
          kept = [b | b <- fnBlocks f, S.member (bId b) live]
       in if length kept == length (fnBlocks f) then f else sweep f {fnBlocks = kept}
