{-# LANGUAGE LambdaCase, TupleSections #-}
-- Codegen.RawInts: raw machine words for the Ints of a loop, by versioning
-- (docs/2026-11-22-RAW-INTS.md; v1.0 core spec §1.2: raw words only for
-- locals proven small).
--
-- Exact Int lowers every + - * / and ordering to OArithVal / OCmpVal on
-- tagged words, with a bignum slow path; a running value is retagged at
-- every step because that path may have made a bignum. Here a loop's region
-- (its header and every block the header dominates) is copied once. In the
-- copy the Int values the loop computes with are raw TInt words:
--
--  * a value tagged from a raw Int is that Int;
--  * + - * of two raw values is `OArithFits` then `OArithU`: the fit test
--    branches away when the exact result leaves the small range, and
--    Codegen.Interval removes the test where the operands' bounds prove
--    the result fits (the old no-overflow proof, which sees TInt again);
--  * any other Int the copy uses (a division, a call's answer, a load, an
--    operation on a value not known small) is computed as before and tested
--    with `OIsInt`, then untagged;
--  * comparisons and equality of two raw values are OCmp on the words;
--  * a header parameter or a value from outside the region is tested once,
--    on the way in; any failure enters the original loop instead.
--
-- A failed test leaves the copy in the middle of an iteration. Each test
-- point splits the original block right after the same instruction, and
-- the exit jumps there with every live value retagged (the failing
-- operation's exact result computed on the generic path), so the original
-- loop carries on from that point: exact semantics, only slower. The
-- original blocks a split point reaches without passing the header take
-- their live values as block parameters, so SSA dominance holds on the
-- new edges.
--
-- Soundness rests on one rule: a value is raw in the copy only when it is
-- an Int that is small at run time. A tag of a TInt is (TInt values are
-- small); a fit-tested or tag-tested result is; a parameter is when every
-- edge into it passes a raw value (induction around the loop). Which TVal
-- values are Ints is inferred from their uses; a wrong guess fails a
-- tag test and runs the original loop, never a wrong answer.
module Codegen.RawInts (versionRawInts, versionRawIntsWith, versionRawIntsOn, sinkScalars) where

import Codegen.ControlFlow
import Codegen.LoopOptimize (rawLoopEntry)
import qualified Codegen.ValueLiveness as VL
import Codegen.Summary
import Codegen.IR
import Control.Monad (forM, forM_, replicateM, unless, zipWithM)
import Control.Monad.State.Strict
import Data.Containers.ListUtils (nubOrd)
import Data.List (foldl')
import qualified Data.Map.Strict as M
import qualified Data.Set as S

versionRawInts :: Fn -> Fn
versionRawInts = versionRawIntsWith True

-- floats: the target converts an Int to an F64 inline (OFloatOfInt), so the
-- copy's `F64.ofInt` of a raw word is that one instruction instead of the
-- runtime entry
versionRawIntsWith :: Bool -> Fn -> Fn
versionRawIntsWith floats = versionRawIntsOn floats . summarize

-- with the function's shared facts (Codegen.Summary); the new entry and
-- each copy are edits the summary is carried over
versionRawIntsOn :: Bool -> Summary -> Fn
versionRawIntsOn floats summary
  | not (any exact [op | b <- fnBlocks fn0, Instr _ op <- bInstrs b]) = fn0
  | otherwise =
      let current = maybe summary (carry summary) (rawLoopEntry summary)
          fn = summaryFn current
          out = versionTops floats current
       in if summaryFn out == fn then fn0 else sinkScalarsWith out
  where
    fn0 = summaryFn summary
    exact = \case OArithVal {} -> True; OCmpVal {} -> True; OBitVal {} -> True; _ -> False

-- Scalar work into the branch that needs it. A copy computes raw words in
-- the order the source evaluated them: `both (isSmall i) (isSmall (i / 3))`
-- divides, masks and compares for the second test before branching on the
-- first, where `p and q` does it only on the branch that reaches q. An
-- instruction that cannot trap, call or touch memory (raw arithmetic proven
-- not to trap, band/bor/bxor, comparisons, tags, conversions), whose every
-- use is in the part of the function one successor of its block dominates
-- (that successor entered only from this block), moves to that successor,
-- before its first use there. Blocks go dominators first, so a chain moves
-- on through the next branch. The same values on every path that uses
-- them: only the paths that do not use them stop computing them.
sinkScalars :: Fn -> Fn
sinkScalars = sinkScalarsWith . summarize

-- Helpers

-- a region larger than this is not copied (the copy and the split
-- original together are a little over twice its size)
regionLimit :: Int
regionLimit = 1200

versionTops :: Bool -> Summary -> Summary
versionTops floats summary = foldl' (\s h -> maybe s (carry s) (versionAt floats s h)) summary tops
  where
    fn = summaryFn summary
    doms = dominators (summaryFlow summary)
    headers = [loopHeader l | l <- summaryLoops summary, loopHeader l /= fnEntry fn]
    dominates a b = S.member a (M.findWithDefault S.empty b doms)
    -- the outermost loops: their regions are disjoint, and an inner loop
    -- is copied with its outer loop's region
    tops = nubOrd [h | h <- headers, not (any (\g -> g /= h && dominates g h) headers)]

-- how the copy holds an original value
data Rep = Same VId | Raw VId | Both VId VId -- raw word, and its tagged word

data St = St
  { stV :: !Int,
    stB :: !Int,
    stCv :: M.Map VId Rep,
    stTags :: M.Map VId VId, -- tags made in the current original block
    stCur :: BId,
    stParams :: [(VId, Ty)],
    stAcc :: [Instr],
    stOut :: [Block]
  }

type Build = State St

data RawIntsPlan = RawIntsPlan
  { rpFloats :: Bool,
    rpFn :: Fn,
    rpById :: M.Map BId Block,
    rpHeader :: BId,
    rpHeaderBlock :: Block,
    rpRegion :: S.Set BId,
    rpRegionBlocks :: [Block],
    rpDefTy :: M.Map VId Ty,
    rpRegionDefs :: S.Set VId,
    rpRawSet :: S.Set VId,
    rpUntested :: S.Set VId,
    rpGuardedOutside :: [VId],
    rpChecks :: M.Map BId [Int],
    rpRpo :: [Block],
    rpNextV :: Int,
    rpNextB :: Int
  }

rpTyOf :: RawIntsPlan -> VId -> Ty
rpTyOf plan v = M.findWithDefault TVal v (rpDefTy plan)

rpInRegion :: RawIntsPlan -> BId -> Bool
rpInRegion plan b = S.member b (rpRegion plan)

rpRaw :: RawIntsPlan -> VId -> Bool
rpRaw plan v = S.member v (rpRawSet plan)

freshV :: Build VId
freshV = state (\s -> (VId (stV s), s {stV = stV s + 1}))

freshB :: Build BId
freshB = state (\s -> (BId (stB s), s {stB = stB s + 1}))

emit :: Ty -> Op -> Build VId
emit t op = do
  v <- freshV
  modify (\s -> s {stAcc = Instr (Just (v, t)) op : stAcc s})
  pure v

emitBare :: Op -> Build ()
emitBare op = modify (\s -> s {stAcc = Instr Nothing op : stAcc s})

openBlock :: BId -> [(VId, Ty)] -> Build ()
openBlock b ps = modify (\s -> s {stCur = b, stParams = ps, stAcc = []})

closeBlock :: Term -> Build ()
closeBlock t = modify (\s -> s {stOut = Block (stCur s) (stParams s) (reverse (stAcc s)) t : stOut s})

setCv :: VId -> Rep -> Build ()
setCv v r = modify (\s -> s {stCv = M.insert v r (stCv s)})

-- F64.ofInt's runtime entry (Codegen.Expression: an operand not statically TInt)
ofIntCall :: Bool -> Op -> Maybe VId
ofIntCall True (OCall (Callee _ (Foreign "fpr_prim_fn_F64_x2eofInt") _ _) [a]) = Just a
ofIntCall _ _ = Nothing

versionAt :: Bool -> Summary -> BId -> Maybe Fn
versionAt floats summary h = do
  plan <- planRawInts floats summary h
  pure (evalState (buildRawInts plan) (St (rpNextV plan) (rpNextB plan) M.empty M.empty h [] [] []))

planRawInts :: Bool -> Summary -> BId -> Maybe RawIntsPlan
planRawInts floats summary h
  | h == fnEntry fn || M.notMember h byId = Nothing
  | regionSize > regionLimit = Nothing
  | null outsideEdges = Nothing
  | not gain = Nothing
  | otherwise = Just RawIntsPlan
      { rpFloats = floats,
        rpFn = fn,
        rpById = byId,
        rpHeader = h,
        rpHeaderBlock = hBlock,
        rpRegion = region,
        rpRegionBlocks = regionBlocks,
        rpDefTy = defTy,
        rpRegionDefs = regionDefs,
        rpRawSet = rawSet,
        rpUntested = untestedSet,
        rpGuardedOutside = guardedOutside,
        rpChecks = checks,
        rpRpo = rpo,
        rpNextV = nextValue summary,
        rpNextB = nextBlock summary
      }
  where
    fn = summaryFn summary
    flow = summaryFlow summary
    doms = dominators flow
    live = reachable flow
    dom a b = S.member a (M.findWithDefault S.empty b doms)
    byId = summaryBlocks summary
    hBlock = byId M.! h
    region = S.fromList [bId b | b <- fnBlocks fn, S.member (bId b) live, dom h (bId b)]
    inRegion b = S.member b region
    regionBlocks = [b | b <- fnBlocks fn, inRegion (bId b)]
    regionSize = sum [length (bInstrs b) + 1 | b <- regionBlocks]
    defBlock = definitionBlocks summary
    defTy = valueTypes summary
    defOp = instructionDefs summary
    tyOf v = M.findWithDefault TVal v defTy
    inR v = maybe False inRegion (M.lookup v defBlock)
    incoming = liveIncomingArguments summary
    outsideEdges = filter (not . inRegion . fst) (M.findWithDefault [] h incoming)
    -- every edge's arguments, by the parameter they bind
    argsOf = M.fromListWith (++)
      [ (p, [(source, a)])
      | (t, edges) <- M.toList incoming, (source, as) <- edges
      , Just tb <- [M.lookup t byId], ((p, _), a) <- zip (bParams tb) as ]
    paramBlock = M.fromList [(p, bId b) | b <- fnBlocks fn, (p, _) <- bParams b]
    intVals = inferIntVals floats fn tyOf argsOf
    isInt v = tyOf v == TVal && S.member v intVals
    wanted = collectWanted floats regionBlocks inRegion tyOf isInt paramBlock argsOf
    taggedResults = S.fromList
      [v | b <- regionBlocks, Instr (Just (v, TVal)) op <- bInstrs b, case op of OArithVal {} -> True; OBitVal {} -> True; OTag {} -> True; _ -> False]
    -- a product's results are one packet: no test may split it
    testable v = not (inR v) || case M.lookup v defOp of
      Just (OCallProduct {}) -> False
      Just (OResult {}) -> False
      _ -> True
    candidates = S.union (S.filter testable wanted) taggedResults
    regionDefs = S.fromList [v | b <- regionBlocks, (v, _) <- blockDefs b]
    rawSet = settleRawSet regionBlocks regionDefs inRegion tyOf defOp paramBlock argsOf candidates
    untestedSet = S.filter (untestedIn defOp rawSet) rawSet
    guardedOutside = [v | v <- S.toList rawSet, not (inR v)]
    cheapSet = computeCheapSet defOp rawSet
    gain = hasRegionGain floats hBlock regionBlocks inRegion defOp paramBlock argsOf rawSet cheapSet
    checks = M.fromList
      [ (bId b, [k | (k, Instr (Just (v, _)) op) <- zip [0 ..] (bInstrs b), S.member v rawSet, S.notMember v untestedSet, case op of OTag {} -> False; _ -> True])
      | b <- regionBlocks ]
    -- the region's blocks in reverse postorder from the header
    rpo = map (byId M.!) (snd (walkBlocks next [h]))
      where
        next b | inRegion b = map fst . termSuccs . bTerm <$> M.lookup b byId
               | otherwise = Nothing

-- Which tagged words are Ints: the operands and results of the exact
-- operations, tags of raw Ints, untagged words, and what flows into or
-- out of a parameter with them or is compared equal to one.
inferIntVals :: Bool -> Fn -> (VId -> Ty) -> M.Map VId [(BId, VId)] -> S.Set VId
inferIntVals floats fn tyOf argsOf = grow S.empty (S.toList seeds)
  where
    seeds = S.fromList (concat [intSeeds d op | b <- fnBlocks fn, Instr d op <- bInstrs b])
    intSeeds d op = case op of
      OArithVal _ a b -> a : b : res d
      OBitVal _ a b -> a : b : res d
      OCmpVal _ a b -> [a, b]
      OUntag a -> [a]
      OTag _ -> res d
      _ | Just a <- ofIntCall floats op -> [a]
      _ -> []
    res (Just (v, TVal)) = [v]
    res _ = []
    pairs = [(a, b) | blk <- fnBlocks fn, Instr _ (OEqVal _ a b) <- bInstrs blk]
      ++ [(p, a) | (p, as) <- M.toList argsOf, tyOf p == TVal, (_, a) <- as, tyOf a == TVal]
    links = M.fromListWith (++) (concat [[(a, [b]), (b, [a])] | (a, b) <- pairs])
    grow seen [] = seen
    grow seen (x : xs)
      | S.member x seen = grow seen xs
      | otherwise = grow (S.insert x seen) (M.findWithDefault [] x links ++ xs)

-- the Ints the region computes with, and everything flowing into them
-- around the region (a header parameter's entry value is tested as the
-- parameter, so that edge is not followed)
collectWanted ::
  Bool ->
  [Block] ->
  (BId -> Bool) ->
  (VId -> Ty) ->
  (VId -> Bool) ->
  M.Map VId BId ->
  M.Map VId [(BId, VId)] ->
  S.Set VId
collectWanted floats regionBlocks inRegion tyOf isInt paramBlock argsOf =
  grow S.empty [u | b <- regionBlocks, Instr _ op <- bInstrs b, u <- intUses op, tyOf u == TVal]
  where
    intUses = \case
      OArithVal _ a b -> [a, b]
      OBitVal _ a b -> [a, b]
      OCmpVal _ a b -> [a, b]
      OUntag a -> [a]
      OEqVal _ a b | isInt a || isInt b -> [a, b]
      o | Just a <- ofIntCall floats o -> [a]
      _ -> []
    grow seen [] = seen
    grow seen (x : xs)
      | S.member x seen = grow seen xs
      | otherwise = grow (S.insert x seen) (more x ++ xs)
    more x = case M.lookup x paramBlock of
      Just pb | inRegion pb -> [a | (src, a) <- M.findWithDefault [] x argsOf, inRegion src, tyOf a == TVal]
      _ -> []

-- results the copy computes on raw words with no test, so they are no
-- test point and split nothing: band/bor/bxor of two small Ints, and a
-- division by a literal other than 0 and -1 of a small Int
-- (|q| <= |x|, no zero divisor; Simplify.foldDivisors' rule, and `%` is
-- that Div, Mul and Sub)
untestedIn :: M.Map VId Op -> S.Set VId -> VId -> Bool
untestedIn defOp s v = case M.lookup v defOp of
  Just (OBitVal _ a c) -> S.member a s && S.member c s
  Just (OArithVal Div a c) | litDivisor c -> S.member a s && S.member c s
  _ -> False
  where
    litDivisor c = case M.lookup c defOp of
      Just (OTag x) | Just (OConstInt n) <- M.lookup x defOp -> n /= 0 && n /= -1
      _ -> False

settleRawSet ::
  [Block] ->
  S.Set VId ->
  (BId -> Bool) ->
  (VId -> Ty) ->
  M.Map VId Op ->
  M.Map VId BId ->
  M.Map VId [(BId, VId)] ->
  S.Set VId ->
  S.Set VId
settleRawSet regionBlocks regionDefs inRegion tyOf defOp paramBlock argsOf = settle
  where
    -- where each tested value's test splits its block
    positions = M.fromList
      [ (v, (b, k))
      | b <- regionBlocks, (k, Instr (Just (v, TVal)) op) <- zip [0 ..] (bInstrs b)
      , case op of OTag {} -> False; _ -> True ]
    liveIn0 = VL.liveIns (`S.member` regionDefs) regionBlocks
    liveAfter b k = VL.liveFrom (`S.member` regionDefs) b (k + 1) (VL.liveOut liveIn0 b)
    -- a split carries the live values as parameters: tagged and raw words
    -- and predicates (a test before the branch on an earlier comparison, as
    -- when both arguments of `both (p x) (q x)` are evaluated first); no
    -- derived address crosses a new edge
    splittable b k = all (\x -> tyOf x `elem` [TVal, TInt, TPred]) (S.toList (liveAfter b k))
    keep s v
      | untestedIn defOp s v = True -- no test, no split
      | Just pb <- M.lookup v paramBlock, inRegion pb =
          all (\(src, a) -> not (inRegion src) || S.member a s) (M.findWithDefault [] v argsOf)
      | Just (b, k) <- M.lookup v positions = splittable b k
      | otherwise = True
    settle s = let s' = S.filter (keep s) s in if s' == s then s else settle s'

computeCheapSet :: M.Map VId Op -> S.Set VId -> S.Set VId
computeCheapSet defOp rawSet = grow (S.filter (\v -> S.member v rawSet && seed v) rawSet)
  where
    seed v = case M.lookup v defOp of
      Nothing -> True -- a parameter, or a value tested on the way in
      Just (OTag _) -> True
      _ -> False
    grow c =
      let c' = S.union c (S.fromList
            [ v
            | v <- S.toList rawSet
            , Just (a, b) <- [case M.lookup v defOp of Just (OArithVal _ x y) -> Just (x, y); Just (OBitVal _ x y) -> Just (x, y); _ -> Nothing]
            , S.member a c, S.member b c
            ])
       in if c' == c then c else grow c'

-- worth a copy: some exact operation sees two operands that are raw without a
-- tag test of their own: tags of raw words (a counter, an index, a column of
-- raw Ints), parameters and values tested once on the way in, and results
-- computed from those. A loop whose Ints only come and go through tagged
-- memory (read a field, add, store) runs as fast on tagged words, and its copy
-- would only cost code. An accumulator also qualifies (`accumulates` below).
hasRegionGain ::
  Bool ->
  Block ->
  [Block] ->
  (BId -> Bool) ->
  M.Map VId Op ->
  M.Map VId BId ->
  M.Map VId [(BId, VId)] ->
  S.Set VId ->
  S.Set VId ->
  Bool
hasRegionGain floats hBlock regionBlocks inRegion _defOp paramBlock argsOf rawSet cheapSet =
  pairGain || accumulates || chainedOrReused
  where
    cheap v = S.member v cheapSet
    raw v = S.member v rawSet
    pairGain = or
      [ cheap a && cheap b
      | b' <- regionBlocks, Instr _ op <- bInstrs b'
      , (a, b) <- case op of
          OArithVal _ x y -> [(x, y)]
          OBitVal _ x y -> [(x, y)]
          OCmpVal _ x y -> [(x, y)]
          OEqVal _ x y -> [(x, y)]
          _ -> [] ]
    -- also worth a copy: an accumulator, a + - * whose result goes around
    -- the loop into a raw header parameter with one cheap operand (that
    -- parameter, a counter, an invariant). The other operand may be tested
    -- on the way (a list element, a field): the running value stays raw
    -- from one iteration to the next instead of being untagged, retagged
    -- and tag-tested at every step. This is std List.fold's monomorphised
    -- worker (`a + x * k`, `a + x`, `a * x` over list cells), which has no
    -- operation with two cheap operands and ran tagged
    -- (docs/2026-11-22-RAW-INTS.md, "Accumulators")
    accumulates = or
      [ cheap a || cheap c
      | b' <- regionBlocks, Instr (Just (v, _)) (OArithVal o a c) <- bInstrs b'
      , o `elem` [Add, Sub, Mul], raw v, raw a, raw c, S.member v carried ]
    -- Intent: unbox HostedBase container payloads ([Int] map/filter loops,
    -- Map Int v lookup/insert/delete loops) when a loaded Int is reused in
    -- >= 2 exact ops or when exact ops chain raw intermediates without retagging.
    exactOperands = concat
      [ case op of
          OArithVal _ x y -> [x, y]
          OBitVal _ x y -> [x, y]
          OCmpVal _ x y -> [x, y]
          OEqVal _ x y -> [x, y]
          _ | Just a <- ofIntCall floats op -> [a]
          _ -> []
      | b' <- regionBlocks, Instr _ op <- bInstrs b' ]
    useCounts = foldl' (\m v -> M.insertWith (+) v (1 :: Int) m) M.empty exactOperands
    reusedPayload = any (\(v, n) -> n >= 2 && raw v && not (cheap v)) (M.toList useCounts)
    chainedPayload = or
      [ raw v && not (cheap v) && M.findWithDefault 0 v useCounts >= 1
      | b' <- regionBlocks, Instr (Just (v, _)) op <- bInstrs b'
      , case op of OArithVal {} -> True; OBitVal {} -> True; _ -> False ]
    chainedOrReused = reusedPayload || chainedPayload
    -- what reaches a raw header parameter around the loop, through the raw
    -- parameters of the region's join blocks on the way
    carried = grow S.empty [p | (p, _) <- bParams hBlock, raw p]
      where
        grow seen [] = seen
        grow seen (x : xs)
          | S.member x seen = grow seen xs
          | otherwise = grow (S.insert x seen) (more x ++ xs)
        more x = case M.lookup x paramBlock of
          Just pb | inRegion pb, raw x -> [a | (src, a) <- M.findWithDefault [] x argsOf, inRegion src]
          _ -> []

buildRawInts :: RawIntsPlan -> Build Fn
buildRawInts plan = do
  -- 1. the original region, split after every test point, with live params
  (contOf, segParent, extra, generic) <- splitRegionBlocks plan
  -- 2. the way in: outside edges enter a test chain; any failure enters
  -- the original header with the same values
  (g0, rawIds) <- emitEntryGuard plan
  -- 3. the copy, dominators first
  entry <- gets stOut
  copies <- forM (rpRpo plan) $ \b -> do
    modify (\s -> s {stOut = []})
    copyRegionBlock plan rawIds contOf extra b
    (bId b,) <$> gets stOut
  -- laid out as the original is, which has its rarely run blocks (a C entry
  -- for what compiled code does not read itself) after the others
  let copyOf = M.fromList copies
      out = concat (reverse [c | b <- fnBlocks (rpFn plan), Just c <- [M.lookup (bId b) copyOf]]) ++ entry
  let segOf g = M.findWithDefault (bId g) (bId g) segParent
      originalOrder = concatMap (\b -> if rpInRegion plan (bId b) then [g | g <- generic, segOf g == bId b] else [retargetHeader (rpHeader plan) g0 b]) (fnBlocks (rpFn plan))
      -- with nothing to test on the way in, the original loop is reached
      -- only from the copy's exits, perhaps not at all
      whole = (rpFn plan) {fnBlocks = originalOrder ++ reverse out}
  pure (pruneUnreachable (summarize whole))

splitRegionBlocks :: RawIntsPlan -> Build (M.Map (BId, Int) BId, M.Map BId BId, BId -> [VId], [Block])
splitRegionBlocks plan = do
  splits <- forM (rpRegionBlocks plan) $ \b -> do
    let ks = M.findWithDefault [] (bId b) (rpChecks plan)
    ids <- replicateM (length ks) freshB
    let chunks = cutInstrs 0 ks (bInstrs b)
        segIds = bId b : ids
        terms = [TBr i [] | i <- ids] ++ [bTerm b]
        segs = [Block i (if i == bId b then bParams b else []) is t | (i, is, t) <- zip3 segIds chunks terms]
    pure (bId b, segs, M.fromList [((bId b, k), i) | (k, i) <- zip ks ids])
  let contOf = M.unions [m | (_, _, m) <- splits]
      segParent = M.fromList [(bId sg, o) | (o, segs, _) <- splits, sg <- segs]
      generic0 = concat [segs | (_, segs, _) <- splits]
      genericIds = S.fromList (map bId generic0)
      genById = M.fromList [(bId b, b) | b <- generic0]
      conts = M.elems contOf
      -- reached from a split point without passing the header
      rc = reach S.empty conts
      reach seen [] = seen
      reach seen (x : xs)
        | S.member x seen || x == rpHeader plan || S.notMember x genericIds = reach seen xs
        | otherwise = reach (S.insert x seen) (maybe [] (map fst . termSuccs . bTerm) (M.lookup x genById) ++ xs)
      liveG = VL.liveIns (`S.member` rpRegionDefs plan) generic0
      extra x = S.toList (M.findWithDefault S.empty x liveG)
  -- those blocks take their live values as parameters
  hats <- fmap M.fromList $ forM [(x, v) | x <- S.toList rc, v <- extra x] $ \k -> (k,) <$> freshV
  let hat x v = hats M.! (x, v)
      nameAt y v = if S.member y rc && S.member v (M.findWithDefault S.empty y liveG) then hat y v else v
      formed b =
        let y = bId b
            ren v = if S.member y rc && M.member (y, v) hats then hat y v else v
            params = bParams b ++ (if S.member y rc then [(hat y v, rpTyOf plan v) | v <- extra y] else [])
            instrs = [Instr d (mapOpUses ren op) | Instr d op <- bInstrs b]
            add t as = if S.member t rc then as ++ map (nameAt y) (extra t) else as
            term = case mapTermUses ren (bTerm b) of
              TBr t as -> TBr t (add t as)
              TCondBr c t as e bs -> TCondBr c t (add t as) e (add e bs)
              other -> other
         in Block y params instrs term
  pure (contOf, segParent, extra, map formed generic0)

-- the copy's block ids are taken after the guard's own (g0, fallback) and its
-- header values, as before the split: the ids name the blocks' labels
emitEntryGuard :: RawIntsPlan -> Build (BId, M.Map BId BId)
emitEntryGuard plan = do
  let hBlock = rpHeaderBlock plan
  g0 <- freshB
  fallback <- freshB
  hhat <- forM (bParams hBlock) (\(_, t) -> (,t) <$> freshV)
  rawIds <- M.fromList <$> forM (rpRegionBlocks plan) (\b -> (bId b,) <$> freshB)
  openBlock g0 hhat
  let tests = [ph | ((p, _), (ph, _)) <- zip (bParams hBlock) hhat, rpRaw plan p] ++ rpGuardedOutside plan
  forM_ tests $ \g -> do
    p <- emit TPred (OIsInt g)
    nxt <- freshB
    closeBlock (TCondBr p nxt [] fallback [])
    openBlock nxt []
  forM_ (rpGuardedOutside plan) $ \u -> do
    r <- emit TInt (OUntag u)
    setCv u (Both r u)
  hargs <- forM (zip (bParams hBlock) hhat) $ \((p, _), (ph, _)) ->
    if rpRaw plan p then emit TInt (OUntag ph) else pure ph
  closeBlock (TBr (rawIds M.! rpHeader plan) hargs)
  unless (null tests) $ do
    openBlock fallback []
    closeBlock (TBr (rpHeader plan) (map fst hhat))
  pure (g0, rawIds)

copyRegionBlock :: RawIntsPlan -> M.Map BId BId -> M.Map (BId, Int) BId -> (BId -> [VId]) -> Block -> Build ()
copyRegionBlock plan rawIds contOf extra b = do
  ps <- forM (bParams b) $ \(p, t) -> do
    p' <- freshV
    if rpRaw plan p then setCv p (Raw p') >> pure (p', TInt) else setCv p (Same p') >> pure (p', t)
  openBlock (rawIds M.! bId b) ps
  modify (\s -> s {stTags = M.empty})
  forM_ (zip [0 ..] (bInstrs b)) (copyInstr plan contOf extra b)
  t' <- copyTerm plan rawIds (bTerm b)
  closeBlock t'

retargetHeader :: BId -> BId -> Block -> Block
retargetHeader h g0 b = b {bTerm = case bTerm b of
  TBr t as | t == h -> TBr g0 as
  TCondBr c t as e bs -> TCondBr c (if t == h then g0 else t) as (if e == h then g0 else e) bs
  other -> other}

cutInstrs :: Int -> [Int] -> [a] -> [[a]]
cutInstrs _ [] is = [is]
cutInstrs from (k : ks) is = let (a, b) = splitAt (k + 1 - from) is in a : cutInstrs (k + 1) ks b

rawOf :: VId -> Build VId
rawOf v = gets (M.lookup v . stCv) >>= \case
  Just (Raw r) -> pure r
  Just (Both r _) -> pure r
  _ -> error ("Codegen.RawInts: no raw word for " ++ show v)

-- the tagged word of an original TVal value, tagging a raw one once per block
valOf :: VId -> Build VId
valOf v = gets (M.lookup v . stCv) >>= \case
  Nothing -> pure v
  Just (Same x) -> pure x
  Just (Both _ t) -> pure t
  Just (Raw r) -> gets (M.lookup v . stTags) >>= \case
    Just t -> pure t
    Nothing -> do
      t <- emit TVal (OTag r)
      modify (\s -> s {stTags = M.insert v t (stTags s)})
      pure t

sameOf :: VId -> Build VId
sameOf v = gets (M.lookup v . stCv) >>= \case
  Just (Same x) -> pure x
  Just (Raw r) -> pure r
  Just (Both r _) -> pure r
  Nothing -> pure v

useOf :: RawIntsPlan -> VId -> Build VId
useOf plan v = if rpTyOf plan v == TVal then valOf v else sameOf v

mapOpM :: RawIntsPlan -> Op -> Build Op
mapOpM plan op = do
  let us = nubOrd (opUses op)
  vs <- mapM (useOf plan) us
  let m = M.fromList (zip us vs)
  pure (mapOpUses (\u -> M.findWithDefault u u m) op)

-- branch on p: on true carry on in a new block, on false run `exit`
-- in a block of its own (tags it makes stay there)
checkThen :: VId -> Build () -> Build ()
checkThen p exit = do
  next <- freshB
  ex <- freshB
  closeBlock (TCondBr p next [] ex [])
  saved <- gets stTags
  openBlock ex []
  exit
  openBlock next []
  modify (\s -> s {stTags = saved})

-- leave the copy for the original block's split point after
-- instruction k, with v's exact value g and every live value tagged
exitTo :: RawIntsPlan -> M.Map (BId, Int) BId -> (BId -> [VId]) -> Block -> Int -> VId -> VId -> Build ()
exitTo plan contOf extra b k v g = do
  let c = contOf M.! (bId b, k)
  args <- forM (extra c) $ \x -> if x == v then pure g else useOf plan x
  closeBlock (TBr c args)

copyInstr :: RawIntsPlan -> M.Map (BId, Int) BId -> (BId -> [VId]) -> Block -> (Int, Instr) -> Build ()
copyInstr plan contOf extra b (k, Instr d op) = case d of
  Nothing -> mapOpM plan op >>= emitBare
  Just (v, t) -> case op of
    OTag x | raw v -> sameOf x >>= setCv v . Raw
    OUntag a | raw a -> rawOf a >>= setCv v . Same
    OArithVal o a c | raw v, raw a, raw c, o `elem` [Add, Sub, Mul] -> do
      ra <- rawOf a
      rc' <- rawOf c
      p <- emit TPred (OArithFits o ra rc')
      checkThen p $ do
        ta <- valOf a
        tc <- valOf c
        g <- emit TVal (OArithVal o ta tc)
        exitTo plan contOf extra b k v g
      r <- emit TInt (OArithU o ra rc')
      setCv v (Raw r)
    OArithVal Div a c | raw v, raw a, raw c, S.member v (rpUntested plan) -> do
      ra <- rawOf a
      rc' <- rawOf c
      r <- emit TInt (OArithU Div ra rc')
      setCv v (Raw r)
    OBitVal o a c | raw v, raw a, raw c -> do
      ra <- rawOf a
      rc' <- rawOf c
      r <- emit TInt (OBit o ra rc')
      setCv v (Raw r)
    _ | Just a <- ofIntCall (rpFloats plan) op, raw a -> do
      ra <- rawOf a
      emit t (OFloatOfInt ra) >>= setCv v . Same
    OCmpVal o a c | raw a, raw c -> do
      ra <- rawOf a
      rc' <- rawOf c
      emit TPred (OCmp o ra rc') >>= setCv v . Same
    OEqVal e a c | raw a, raw c -> do
      ra <- rawOf a
      rc' <- rawOf c
      emit TPred (OCmp (if e then Eq else Ne) ra rc') >>= setCv v . Same
    _ | raw v -> do
      g <- mapOpM plan op >>= emit TVal
      p <- emit TPred (OIsInt g)
      checkThen p (exitTo plan contOf extra b k v g)
      r <- emit TInt (OUntag g)
      setCv v (Both r g)
    _ -> do
      op' <- mapOpM plan op
      emit t op' >>= setCv v . Same
  where
    raw = rpRaw plan

copyTerm :: RawIntsPlan -> M.Map BId BId -> Term -> Build Term
copyTerm plan rawIds term = case term of
  TBr t as -> uncurry TBr <$> edge t as
  TCondBr p t as e bs -> do
    p' <- sameOf p
    (t', as') <- edge t as
    (e', bs') <- edge e bs
    pure (TCondBr p' t' as' e' bs')
  TRet v -> TRet <$> useOf plan v
  TRetProduct vs -> TRetProduct <$> mapM (useOf plan) vs
  TTailCall c as -> TTailCall c <$> mapM (useOf plan) as
  TUnreachable m -> pure (TUnreachable m)
  where
    edge t as
      | rpInRegion plan t = do
          as' <- zipWithM (\(p, _) a -> if rpRaw plan p then rawOf a else useOf plan a) (bParams (rpById plan M.! t)) as
          pure (rawIds M.! t, as')
      | otherwise = (t,) <$> mapM (useOf plan) as

sinkScalarsWith :: Summary -> Fn
sinkScalarsWith summary = fn {fnBlocks = [final M.! bId b | b <- fnBlocks fn]}
  where
    fn = summaryFn summary
    flow = summaryFlow summary
    doms = dominators flow
    preds = predecessors flow
    under sc u = S.member sc (M.findWithDefault S.empty u doms)
    order = summaryOrder summary
    byId0 = summaryBlocks summary
    bump n b u = M.insertWith (M.unionWith (+)) u (M.singleton b n)
    uses0 = foldl' (\m b -> foldl' (\m' u -> bump 1 (bId b) u m') m
              (concat [opUses op | Instr _ op <- bInstrs b] ++ termUses (bTerm b))) M.empty (fnBlocks fn)
    (final, _) = foldl' step (byId0, uses0) order
    scalar = \case
      OConstInt _ -> True; OTag _ -> True; OUntag _ -> True; OArithU {} -> True; OBit {} -> True
      OWordOfInt _ -> True; OIntOfWord {} -> True
      OCmp {} -> True; ONot _ -> True; OFloatOfInt _ -> True; OBits _ -> True
      OI64Arith {} -> True; OI64Bit {} -> True; OI64Cmp {} -> True
      _ -> False
    -- In mixed loops Float words are TVal. Delay work needed only by
    -- one side of a fit test, without crossing a call or safepoint.
    floatScalar OFloatBin{} = True
    floatScalar OFloat32Bin{} = True
    floatScalar _ = False
    step (blocks, uses) b0
      | null targets' = (blocks, uses)
      | otherwise =
          let (kept, moved) = walk True (reverse (bInstrs blk)) [] M.empty (M.fromList [(u, S.singleton Nothing) | u <- termUses (bTerm blk)])
              blocks' = M.insert b0 blk {bInstrs = kept} (foldl' place blocks (M.toList moved))
              uses' = foldl' (\m (sc, is) -> foldl' (\m' u -> bump 1 sc u (bump (-1) b0 u m')) m (concat [opUses op | Instr _ op <- is])) uses (M.toList moved)
           in (blocks', uses')
      where
        blk = blocks M.! b0
        targets' = case bTerm blk of
          TCondBr _ t _ e _ -> [sc | sc <- nubOrd [t, e], sc /= b0, sc /= fnEntry fn, M.findWithDefault S.empty sc preds == S.singleton b0]
          _ -> []
        -- which successor (Just) or this block (Nothing) each use needs
        need local v =
          let outside = [u | (u, n) <- M.toList (M.findWithDefault M.empty v uses), u /= b0, n > 0]
              place' u = case [sc | sc <- targets', under sc u] of [sc] -> Just sc; _ -> Nothing
           in S.union (M.findWithDefault S.empty v local) (S.fromList (map place' outside))
        walk _ [] kept moved _ = (kept, M.map reverse moved)
        walk quiet (i@(Instr d op) : rest) kept moved local =
          let dest = case d of
                Just (v, _) | [Just sc] <- S.toList (need local v),
                  scalar op || (quiet && floatScalar op && clearPrefix sc v) -> Just sc
                _ -> Nothing
              clearPrefix sc v = all (\(Instr _ o) -> opEffect o == Pure)
                (takeWhile (\(Instr _ o) -> v `notElem` opUses o) (bInstrs (blocks M.! sc)))
              next = walk (quiet && opEffect op == Pure) rest
              local' = foldl' (\m u -> M.insertWith S.union u (S.singleton dest) m) local (opUses op)
           in case dest of
                Just sc -> next kept (M.insertWith (flip (++)) sc [i] moved) local'
                Nothing -> next (i : kept) moved local'
    -- before the first instruction of the successor that uses one of them
    place blocks (sc, is) =
      let tb = blocks M.! sc
          defs = S.fromList [v | Instr (Just (v, _)) _ <- is]
          (pre, post) = break (\(Instr _ op) -> any (`S.member` defs) (opUses op)) (bInstrs tb)
       in M.insert sc tb {bInstrs = pre ++ is ++ post} blocks
