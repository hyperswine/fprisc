{-# LANGUAGE LambdaCase #-}
-- Codegen.Simplify: the IR-to-IR simplification the M1 page deferred
-- (docs/2026-10-20-TYPED-IR-M1.md "Conversions are explicit";
-- docs/2026-10-21-TYPED-IR-COVERAGE.md, increment 4).
--
-- Named passes, each a function on a verified function that yields a
-- verified function, each a compiler error (never a fallback) when the
-- verifier refuses its result:
--
--   * fold conversion pairs: `untag (tag u)` is u, `tag (untag v)` is v (a
--     TVal that is an Int by typing is exactly its retagged payload),
--     `truth (boolof p)` is p; the inner conversion goes when nothing else
--     uses it;
--   * branch on the comparison: a join block whose one parameter feeds
--     only a `truth` that a `condbr` tests is threaded edge by edge: an
--     edge passing a Bool constant jumps straight to the arm, an edge whose
--     block passes `boolof p` and ends in that jump branches on p itself;
--     the join stays for the edges that pass anything else and goes when
--     none remain;
--   * share repeated pure operations within a block (and across strictly
--     dominating blocks when no register-clobbering call intervenes): the
--     second `untag v` (or `field`, `tag`, `cmp`, ...) becomes the first.
--
-- Pure definitions nothing uses are dropped afterwards; an operation that
-- may trap, calls, or ticks is never moved, merged or removed, so the
-- order of traps and effects is the lowered program's.  The evaluator's
-- results, traps and event order are unchanged by construction and are
-- checked to be so: tests/TypedIR.hs runs both programs on the fixtures,
-- and FPR_TYPED_IR's eval report runs both and errors on a difference.
module Codegen.Simplify (regionCostNotes, Options(..),defaultOptions,policyOptions,simplifyFn,simplifyProgram,simplifyFnWith,simplifyProgramWith,simplifySummary,simplifySummaries,passes,passesWith,simplifySolFn,simplifySolProgram,solPasses) where

import Codegen.IR
import Core.Syntax (isAssumption)
import Control.Monad (guard, foldM)
import Data.Bits ((.&.))
import Data.Int (Int64)
import Data.List (foldl', isPrefixOf, mapAccumL)
import GHC.Float (castDoubleToWord64, castWord64ToDouble)
import Codegen.ControlFlow (Flow,walkBlocks,cyclicGroups,successors,edgeCounts,dominators,predecessors,reachable)
import Codegen.StringScan (versionScanWith)
import Codegen.Summary
import Codegen.StringRead (stringTypeId, stringLengthOffset, lengthEntry)
import Codegen.VectorRead (expandViews)
import Codegen.Interval (discharge, dischargeWith)
import Codegen.RawInts (versionRawIntsOn)
import Codegen.LoopOptimize (moveInvariants, moveInvariantsWith, moveViewsWith, carryRawWith, carryRawI64With, dropUnusedParameters)
import Codegen.Policy (Policy (..), Profile (..), RegisterBudget, policyWidth)
import Codegen.Pressure (clobbersRegisters)
import Codegen.Target.Common (immediateNullary)
import Codegen.Verify (verifyFnWith, verifyFnProfileWith)
import Codegen.Dump (dumpFn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Options=Options { moveLoopInvariants :: Bool, registerBudget :: Maybe RegisterBudget, inlineFloats :: Bool, intervalWidth :: Maybe Width, stringScan :: Bool,
  -- keep every assumption as the trap it lowers to (FPR_ASSUME_CHECK=1)
  checkAssumptions :: Bool } deriving (Eq,Show)
defaultOptions :: Options
defaultOptions=Options False Nothing True Nothing False False

-- the options a policy states
policyOptions :: Policy -> Options
policyOptions p=Options (polLoopMotion p) (polRegisters p) (polFloatInline p) (if polInterval p then Just (policyWidth p) else Nothing) (polStringScan p && polStringFast p && policyWidth p == W64 && polProfile p `elem` [HostedBase,QosApp]) (polAssumeCheck p)

-- the passes in order, by name
passes :: [(String, Fn -> Fn)]
passes=[(name,pass . summarize) | (name,pass)<-passesWith defaultOptions]

-- Each pass reads the function and its shared facts (Codegen.Summary: flow,
-- dominators, loops, whether there is a cycle) and answers a function. The
-- driver carries the summary over the answer, so the verifier and the next
-- pass read the same facts, and the facts are computed again only when a
-- pass changed the function's shape. `on` is a pass that reads no fact.
passesWith :: Options -> [(String,Summary -> Fn)]
passesWith options=
  [ ("fold-conversions", cleanAfter foldDivisionConversions),
    ("forward-i64-bits", forwardI64Bits),
    ("forward-empty-blocks", on forwardEmptyBlocks),
    ("forward-single-valued-parameters", forwardSingleValued),
    ("branch-on-comparison", cleanAfter threadBooleanJoins),
    ("share-pure-in-block", cleanAfter (on sharePureInBlock)),
    ("simplify-exact-int", simplifyExact)
  ] -- assumptions (Precond.assumeAtoms): read as facts, then gone, before
    -- any pass that looks at the shape of a loop
    ++ [("assume-facts", \s -> let f = summaryFn s in if hasAssumption f then dropDeadPure (sharePureInBlock (dropDeadLengths (dropDeadPure (dropDeadComparisons (sharePureInBlock (trustAssumptions (assumptionTests f) (maybe f (\width -> dropDeadPure (dischargeWith width s)) (intervalWidth options)))))))) else f) | not (checkAssumptions options)]
    ++ [("hoist-vector-views",\s -> let f = summaryFn s in if hasView f && summaryCyclic s then moveViewsWith s else f)]
    ++ [("move-loop-invariants",\s -> if summaryCyclic s then dropDeadPure (moveInvariantsWith (registerBudget options) (inlineFloats options) s) else summaryFn s) | moveLoopInvariants options]
    -- raw-word copies of Int loops (Codegen.RawInts), before the proof
    -- that drops the copies' fit tests
    ++ [("version-raw-ints", \s -> if summaryCyclic s then dropDeadPure (versionRawIntsOn (inlineFloats options) s) else summaryFn s) | Just W64 <- [intervalWidth options]]
    ++ [("discharge-proven-checks", dropDeadPure . dropDeadComparisons . dischargeWith width) | Just width <- [intervalWidth options]]
    ++ [("share-pure-across-blocks", cleanAfter (sharePureAcrossBlocksWith (inlineFloats options))) | intervalWidth options /= Nothing]
    -- a versioned function's fast copy has no slow-path calls, so its
    -- invariants fit now: move them again, then discharge any arithmetic
    -- checks proven in the fast copy and share duplicate pure ops
    ++ [("version-string-scan", \s -> let f=summaryFn s
                                          f'=dropDeadPure (versionScanWith s)
                                          f1=if f'==f || not (moveLoopInvariants options) then f'
                                             else dropDeadPure (moveInvariants (registerBudget options) (inlineFloats options) (carryRawAll (carry s f')))
                                       in case intervalWidth options of
                                            Just width | f'/=f -> dropDeadPure (sharePureAcrossBlocks (inlineFloats options) (dropDeadPure (threadBooleanJoins (summarize (dropDeadPure (discharge width f1))))))
                                            _ -> f1)
       | stringScan options]
    ++ [("carry-raw-ints", carryRawAll)]
    ++ [("carry-raw-i64", \s -> let f = summaryFn s in if summaryCyclic s && hasI64Box f then forwardI64Bits (summarize (dropUnusedParameters (dropDeadPure (carryRawI64With s)))) else f)]
    ++ [("fold-constant-arithmetic", cleanAfter foldConstants)]
    ++ [("fold-constant-divisors", cleanAfter foldDivisionConversions)]
    ++ [("fuse-float-trees", cleanAfter fuseFloatTrees)]
    ++ [("forward-empty-blocks-again", on forwardEmptyBlocks)]
    ++ [("share-exact-paths", shareExactPaths), ("fold-repeated-test", foldRepeatedTest)]
    ++ [("hoist-variant-dispatch", hoistVariantDispatch)]
    -- last: a vector view is one operation for every pass above (shared,
    -- moved out of loops) and its tests and loads for the targets
    ++ [("expand-vector-views", \s -> let f' = expandViews s in if f' == summaryFn s then f' else dropUnusedParameters (dropDeadPure (foldConversions (carry s f'))))]
  where
    on pass = pass . summaryFn
    cleanAfter pass summary = dropDeadPureWith (after pass summary)
    foldDivisionConversions = foldConversions . after foldDivisors

-- Keep instruction facts for a no-op and control-flow facts for a body edit.
after :: (Summary -> Fn) -> Summary -> Summary
after pass summary = let fn = pass summary
                      in if fn == summaryFn summary then summary else carry summary fn

-- ---- assumptions ---------------------------------------------------------

-- An assumption is a branch whose failing arm is a dead arm with the
-- assumption text (Core.Syntax.assumptionText): the precondition pass proved
-- the test, or a caller checked it. The range pass has read the edge to the
-- passing arm as a fact (Codegen.Interval's edge facts) by the time this
-- runs. The branch then goes: the test is taken as true, the passing arm
-- joins the block that tested, and a comparison nothing else reads is
-- dropped with its slow path, so an assumption emits no code.
-- FPR_ASSUME_CHECK=1 leaves this pass out: each assumption stays the test
-- and the trap it was lowered to, and a false one stops the program with
-- its text.
assumedBlocks :: Fn -> S.Set BId
assumedBlocks fn = S.fromList [bId b | b <- fnBlocks fn, null (bParams b), null (bInstrs b), TUnreachable m <- [bTerm b], isAssumption m]

hasAssumption :: Fn -> Bool
hasAssumption = not . S.null . assumedBlocks

-- the blocks that test an assumption, with the arm that passes
assumptionTests :: Fn -> M.Map BId BId
assumptionTests fn = M.fromList [(bId b, t) | b <- fnBlocks fn, Just t <- [passing (assumedBlocks fn) (bTerm b)]]

passing :: S.Set BId -> Term -> Maybe BId
passing dead = \case
  TCondBr _ yes _ no _ | S.member no dead, S.notMember yes dead -> Just yes
                       | S.member yes dead, S.notMember no dead -> Just no
  _ -> Nothing

-- `tests` are the function's assumption tests before the range pass ran:
-- that pass may have settled one already, from an earlier check of the same
-- predicate. Either way the passing arm rejoins its block.
trustAssumptions :: M.Map BId BId -> Fn -> Fn
trustAssumptions tests fn = merge trusted
  where
    dead = assumedBlocks fn
    rewritten = fn {fnBlocks = [b {bTerm = case bTerm b of
      TCondBr _ yes ys no ns | Just t <- passing dead (bTerm b) -> if t == yes then TBr yes ys else TBr no ns
      t -> t} | b <- fnBlocks fn]}
    trusted = pruneUnreachable (summarize rewritten)
    -- a passing arm with one way in continues the block that jumps to it
    merge f = case mergeLinearEdge (\source target -> M.lookup source tests == Just target) (summarize f) of
      Nothing -> f
      Just (source,target,merged) ->
        let tests' = maybe id (M.insert source) (M.lookup target tests) (M.delete source tests)
        in trustAssumptions tests' merged

-- An exact comparison whose answer nothing reads (the branch on it was
-- proved, or it was an assumption) goes with its slow path: comparing two
-- values changes nothing.
dropDeadComparisons :: Fn -> Fn
dropDeadComparisons fn0
  | fn' == fn = fn
  | otherwise = dropDeadComparisons fn'
  where
    -- a pure reader of the value may itself be dead: it goes first
    fn = dropDeadPure fn0
    uses = useCount (summarize fn)
    -- a read nothing uses goes too: the header load of a String read
    -- whose range test was proved
    dead (Instr (Just (v, _)) op) = uses v == 0 && case op of OCmpVal {} -> True; OEqVal {} -> True; OLoad {} -> True; OLoadByte {} -> True; _ -> False
    dead _ = False
    fn' = fn {fnBlocks = [b {bInstrs = filter (not . dead) (bInstrs b)} | b <- fnBlocks fn]}

-- A String length nothing reads (an assumption stated `i < len s`, and the
-- test is gone) goes with its whole fragment (Codegen.StringRead): the
-- header test, the load, and the C entry on the miss, which only reports a
-- value that is not a String. The block that tested then runs on into the
-- join, as it does in a function with no assumption.
dropDeadLengths :: Fn -> Fn
dropDeadLengths fn = case fragments of
  [] -> if flat == fn then fn else dropDeadPure flat
  (h, f, s, j) : _ ->
    let hb = block h; jb = block j
        joined = hb {bInstrs = bInstrs hb ++ bInstrs jb, bTerm = bTerm jb}
     in dropDeadLengths (dropDeadPure fn {fnBlocks = [if bId b == h then joined else b | b <- fnBlocks fn, bId b `notElem` [f, s, j]]})
  where
    summary = summarize fn
    uses = useCount summary
    defs = instructionDefs summary
    blocks = summaryBlocks summary
    block b = blocks M.! b
    once v = uses v == 1
    incoming = edgeCounts (summaryFlow summary)
    ways b = M.findWithDefault 0 b incoming
    flat = fn {fnBlocks = [b {bInstrs = [i | i <- bInstrs b, not (deadLength i)]} | b <- fnBlocks fn]}
    deadLength = \case
      Instr (Just (v, _)) (OStrLen _) -> uses v == 0
      _ -> False
    fragments =
      [ (bId hb, fid, sid, jid)
      | hb <- fnBlocks fn
      , TCondBr p fid [] sid [] <- [bTerm hb]
      , fid /= sid
      , Just (OVariantTest t 0 str) <- [M.lookup p defs]
      , t == stringTypeId
      , Just fb <- [M.lookup fid blocks], Just sb <- [M.lookup sid blocks]
      , null (bParams fb), null (bParams sb), ways fid == 1, ways sid == 1
      , [Instr (Just (a, _)) (OAddress str1), Instr (Just (n, _)) (OLoad TInt a' off)] <- [bInstrs fb]
      , str1 == str, a' == a, off == stringLengthOffset, once a, once n
      , TBr jid [n'] <- [bTerm fb], n' == n
      , [Instr (Just (r, _)) (OCall c [str2]), Instr (Just (u, _)) (OUntag r')] <- [bInstrs sb]
      , str2 == str, r' == r, calleeKind c == lengthEntry, once r, once u
      , TBr jid' [u'] <- [bTerm sb], jid' == jid, u' == u
      , jid /= bId hb, jid /= fnEntry fn, ways jid == 2
      , Just jb <- [M.lookup jid blocks]
      , [(q, _)] <- [bParams jb], uses q == 0 ]

hasView :: Fn -> Bool
hasView = any (any (\(Instr _ op) -> case op of OVectorView {} -> True; _ -> False) . bInstrs) . fnBlocks

-- ---- forwarding blocks -----------------------------------------------------

-- A block with no instructions that only jumps on (a join of joins: the
-- local-product tree's `b7(x, y): br b8(x, y)`) is bypassed: each edge to it
-- goes straight to its target, with the block's parameters replaced by that
-- edge's arguments. Its other arguments are values it does not define, so
-- they dominate every predecessor too. Unreached blocks are then dropped.
forwardEmptyBlocks :: Fn -> Fn
forwardEmptyBlocks fn = case M.keys forwards of
  [] -> fn
  _ -> let fn' = pruneUnreachable (summarize fn {fnBlocks = map retarget (fnBlocks fn)}) in if fn' == fn then fn else forwardEmptyBlocks fn'
  where
    -- a parameter a later block reads directly (the block dominates it)
    -- would lose its definition: such a block stays
    usedIn = M.fromListWith S.union [(v, S.singleton (bId b)) | b <- fnBlocks fn,
                                     v <- concatMap (\(Instr _ op) -> opUses op) (bInstrs b) ++ termUses (bTerm b)]
    onlyHere b v = maybe True (`S.isSubsetOf` S.singleton (bId b)) (M.lookup v usedIn)
    forwarder b = bId b /= fnEntry fn && null (bInstrs b) && case bTerm b of TBr t _ -> t /= bId b; _ -> False
    candidates = M.fromList [(bId b, (map fst (bParams b), t, as)) | b <- fnBlocks fn, forwarder b, TBr t as <- [bTerm b],
                                                                    all (onlyHere b . fst) (bParams b)]
    -- Keep one destination in each cycle of empty jumps. The remaining
    -- forwarding graph is acyclic, so bypassing it shortens a chain on
    -- every round. Keeping the lowest label makes the result deterministic.
    anchors = S.fromList [minimum group | group <- cyclicGroups
      [(source,[target]) | (source,(_,target,_)) <- M.toList candidates]]
    forwards = M.withoutKeys candidates anchors
    -- one step per round: a chain shortens by one, to the fixpoint
    edge (b, xs) = case M.lookup b forwards of
      Just (ps, t, as) | length ps == length xs ->
        let sub = M.fromList (zip ps xs) in (t, map (\v -> M.findWithDefault v v sub) as)
      _ -> (b, xs)
    retarget b = b {bTerm = case bTerm b of
      TBr t as -> uncurry TBr (edge (t, as))
      TCondBr c t as e bs -> let (t', as') = edge (t, as); (e', bs') = edge (e, bs) in TCondBr c t' as' e' bs'
      other -> other}

-- A block parameter that every edge into the block passes one value, or
-- the parameter itself (around a loop), is that value: it is read directly
-- and the parameter goes. The value is in scope: it is used on every edge
-- that passes it, so it dominates those predecessors, and the rest of the
-- edges come from blocks the parameter's block dominates. This is what makes
-- a vector handle carried unchanged through nested loops, or handed back by
-- an inlined callee's every exit, one value: its view is then formed once.
forwardSingleValued :: Summary -> Fn
forwardSingleValued summary
  | M.null final = fn
  | otherwise = forwardSingleValued (carry summary fn {fnBlocks = map rewrite (fnBlocks fn)})
  where
    fn = summaryFn summary
    incoming = M.map (map snd) (incomingArguments summary)
    single = M.fromList
      [ (p, x)
      | b <- fnBlocks fn, bId b /= fnEntry fn,
        Just edges <- [M.lookup (bId b) incoming],
        all ((== length (bParams b)) . length) edges,
        (i, (p, _)) <- zip [0 ..] (bParams b),
        [x] <- [S.toList (S.delete p (S.fromList (map (!! i) edges)))] ]
    -- a value that is itself forwarded: follow it, never round a cycle (a
    -- cycle of such parameters has no entry, so its blocks are not reached)
    resolve seen v = case M.lookup v single of
      Just x | S.notMember x seen -> resolve (S.insert x seen) x
      _ -> v
    final = M.mapMaybeWithKey (\p _ -> let x = resolve (S.singleton p) p in if M.member x single then Nothing else Just x) single
    rename v = M.findWithDefault v v final
    keep target xs = case M.lookup target params of
      Just ps | length ps == length xs -> [x | (x, p) <- zip xs ps, M.notMember p final]
      _ -> xs
    params = M.fromList [(bId b, map fst (bParams b)) | b <- fnBlocks fn]
    term t = case mapTermUses rename t of
      TBr target args -> TBr target (keep target args)
      TCondBr c yes as no bs -> TCondBr c yes (keep yes as) no (keep no bs)
      other -> other
    rewrite b = b {bParams = [pt | pt@(p, _) <- bParams b, M.notMember p final],
                   bInstrs = [Instr d (mapOpUses rename op) | Instr d op <- bInstrs b],
                   bTerm = term (bTerm b)}

-- the simplified function and the number of instructions it lost
simplifyFn :: Program -> Fn -> Either String (Fn, Int)
simplifyFn=simplifyFnWith defaultOptions

simplifyFnWith :: Options -> Program -> Fn -> Either String (Fn,Int)
simplifyFnWith options program fn0 = (\(s, k) -> (summaryFn s, k)) <$> simplifySummary options program (summarize fn0)

-- the simplified function with its facts, for what reads them next
simplifySummary :: Options -> Program -> Summary -> Either String (Summary,Int)
simplifySummary options program = simplifyChecked options (verifyFnWith program)

simplifyChecked :: Options -> (Summary -> Either String ()) -> Summary -> Either String (Summary,Int)
simplifyChecked options verify input = go False input (passesWith options)
  where
    size f = sum (map (length . bInstrs) (fnBlocks f))
    go _ s [] = Right (s, size (summaryFn input) - size (summaryFn s))
    go verified s ((name, pass) : rest) =
      let f = summaryFn s
          f' = pass s
          -- the edit is carried: the facts stay when the shape did
          s' = carry s f'
       -- A pass that answers the function it was given changed nothing, and
       -- that function has verified already: no second verification. The
       -- first pass's result is always verified (the lowered function is
       -- not known to verify), so every function is verified at least once.
       in if verified && f' == f then go True s rest else case verify s' of
            -- the function before and after the pass, for the report: this is
            -- a compiler error, and the IR is what a fix needs
            Left err -> Left ("simplify " ++ name ++ " on " ++ fnName f ++ ": " ++ err
                               ++ "\n-- before " ++ name ++ ":\n" ++ dumpFn f ++ "-- after:\n" ++ dumpFn f')
            Right () -> go True s' rest

-- every function; the callers' conventions do not change (entry
-- parameters and results are untouched), so the program verifies whole
simplifyProgram :: Program -> Either String (Program, M.Map Name Int)
simplifyProgram=simplifyProgramWith defaultOptions

simplifyProgramWith :: Options -> Program -> Either String (Program,M.Map Name Int)
simplifyProgramWith options program = do
  (summaries, removed) <- simplifySummaries options (M.map summarize program)
  pure (M.map summaryFn summaries, removed)

simplifySummaries :: Options -> M.Map Name Summary -> Either String (M.Map Name Summary, M.Map Name Int)
simplifySummaries options input = do
  let program = M.map summaryFn input
  results <- traverse (simplifySummary options program) input
  let summaries = M.map fst results
      (pruned, droppedRegions) = dropPhantomLoopRegions summaries
      facts = M.intersectionWith carry summaries pruned
      costs = regionCosts facts
      simplified = if M.null costs then pruned else M.map (hintRegions costs) facts
      verifyEdited = verifyFnWith simplified
      check n f = let old = summaries M.! n in
        if f == summaryFn old then Right old else do
          let edited = carry old f
          case verifyEdited edited of
            Left err -> Left ("simplify drop-phantom-loop-regions on " ++ n ++ ": " ++ err)
            Right () -> Right edited
  final <- M.traverseWithKey check simplified
  pure (final, M.unionWith (+) (M.filter (> 0) (M.map snd results)) droppedRegions)

-- A late hint, never an allocation proof. Count sites on the surviving
-- SSA back edges, not the cold exit constructing the result. Tail calls
-- to another function can close the cycle outside this CFG, so include
-- reachable paths when a local cycle is unavailable. Only the runtime
-- can measure survival and decide to delay an opening.
data RegionCost = RegionCost { constructorFields :: Int, uncertainCalls :: Int,
                               writes :: Int, delayThreshold :: Int }

regionCosts :: M.Map Name Summary -> M.Map Name RegionCost
regionCosts = M.mapMaybe cost
  where
    cost summary
      | not ("$loop.in." `isPrefixOf` fnName fn) = Nothing
      | not (any room allOps) = Nothing
      | otherwise = Just (RegionCost fields calls mutations threshold)
      where
        fn = summaryFn summary
        cycles = summaryCycleBlocks summary
        sites = if S.null cycles then reachable (summaryFlow summary) else cycles
        allOps = [op | b <- fnBlocks fn, Instr _ op <- bInstrs b]
        ops = [op | b <- fnBlocks fn, S.member (bId b) sites, Instr _ op <- bInstrs b]
        room ORegionRoom{} = True
        room _ = False
        fields = sum [1 + length xs | OMake _ _ xs <- ops]
        calls = length [() | op <- ops, case op of
                           OApply{} -> True; OCall{} -> True; OCallProduct{} -> True; _ -> False]
        mutations = length [() | op <- ops, case op of
                               OReuse{} -> True; OSetField{} -> True; OStore{} -> True; _ -> False]
        -- 0 keeps the original placement. Ordinary construction gets a
        -- shorter learning window than code with unknown allocation.
        threshold | mutations > 0 = 0
                  | calls > 0 = 3
                  | fields > 0 = 1
                  | otherwise = 2

regionCostNotes :: M.Map Name Summary -> [String]
regionCostNotes summaries =
  ["region-cost " ++ n ++ " constructor-words=" ++ show (constructorFields c)
   ++ " calls=" ++ show (uncertainCalls c) ++ " writes=" ++ show (writes c)
   ++ " threshold=" ++ show (delayThreshold c) | (n,c) <- M.toList (regionCosts summaries)]

-- Reuse the reserved zero argument of $regionSeq. Its result must flow
-- directly to the loop's sequence parameter. Unknown or transformed
-- entries (including receive and consuming wrappers) keep zero.
hintRegions :: M.Map Name RegionCost -> Summary -> Fn
hintRegions costs summary
  | M.null hints = fn
  | otherwise = dropDeadPure fn {fnBlocks = snd (mapAccumL block (nextValue summary) (fnBlocks fn))}
  where
    fn = summaryFn summary
    defs = instructionDefs summary
    hints = M.fromList
      [(seqId, toInteger (delayThreshold c * 1024 + site (calleeName target)))
      | b <- fnBlocks fn, Instr _ (OCall target args) <- bInstrs b,
        calleeKind target == Local, Just c <- [M.lookup (calleeName target) costs],
        delayThreshold c > 0, seqId:_ <- [reverse args],
        Just (OCall hook [arg]) <- [M.lookup seqId defs], calleeName hook == "$regionSeq",
        Just (OTag raw) <- [M.lookup arg defs], Just (OConstInt 0) <- [M.lookup raw defs]]
    site = (+1) . foldl' (\h ch -> (h * 131 + fromEnum ch) `mod` 1023) 0
    block i b = let (j, groups) = mapAccumL stamp i (bInstrs b)
                in (j,b {bInstrs = concat groups})
    stamp i (Instr d@(Just (v,_)) (OCall hook [_])) | Just hint <- M.lookup v hints =
      (i+2,[Instr (Just (VId i,TInt)) (OConstInt hint),
            Instr (Just (VId (i+1),TVal)) (OTag (VId i)), Instr d (OCall hook [VId (i+1)])])
    stamp i instr = (i,[instr])

-- Phantom loop regions (G9): after CaseKnown, VectorRead, LocalProducts,
-- PairReturns, BuildStrings, RawInts and Interval have eliminated every
-- allocation inside a loop, its ORegionRoom back-edge check is always true.
-- Drop the check (and its dead cycle edge) whenever neither the entry path
-- to the check nor any cycle through its taken arm can allocate on the heap.
dropPhantomLoopRegions :: M.Map Name Summary -> (Program, M.Map Name Int)
dropPhantomLoopRegions summaries =
  let prog = M.map summaryFn summaries
      allocFreeFns = fix (M.keysSet prog)
        where
          fix s =
            let s' = S.filter (\n -> maybe False (fnAllocFree s) (M.lookup n summaries)) s
             in if s' == s then s else fix s'
          fnAllocFree s summary =
            let fn = summaryFn summary
                live = reachable (summaryFlow summary)
             in all (\b -> S.notMember (bId b) live || not (blockAllocates s b)) (fnBlocks fn)
      -- Exhaustive over Op/Term: a new allocating constructor is a missing
      -- pattern (GHC warning), not a silent False that would drop a live
      -- ORegionRoom. True means "may allocate on the heap". Conservative
      -- when a runtime path could promote or build a cell.
      opAllocates s = \case
        OMake {} -> True
        OApply {} -> True
        OArithVal {} -> True -- T_BIGINT promotion
        OBitVal {} -> True -- T_BIGINT slow path (fpr_int_band/bor/bxor)
        OCall c _ -> not (calleeKind c == Local && S.member (calleeName c) s)
        OCallProduct c _ -> not (calleeKind c == Local && S.member (calleeName c) s)
        OConstInt {} -> False
        ONullary {} -> False
        OString {} -> False
        OBoxedFloat {} -> False
        OBigInt {} -> False
        OReuse {} -> False -- overwrites a uniquely owned cell
        OAddress {} -> False
        OVectorView {} -> False
        OIndex {} -> False
        OIndexByte {} -> False
        OLoad {} -> False
        OLoadByte {} -> False
        OStore {} -> False
        OSetField {} -> False
        OField {} -> False
        OStrLen {} -> False
        OCharAt {} -> False
        OTag {} -> False
        OUntag {} -> False
        OWordOfInt {} -> False
        OIntOfWord {} -> False
        OBoolOf {} -> False
        OTruth {} -> False
        ONot {} -> False
        OIsInt {} -> False
        OTagTest {} -> False
        OVariantTest {} -> False
        OVariantOf {} -> False
        OSymbol {} -> False
        OFunValue {} -> False
        OKernelArith {} -> False
        OArith {} -> False
        OSmallWord {} -> False
        OArithFits {} -> False
        OArithU {} -> False
        OBit {} -> False
        OSarImm {} -> False
        OShlImm {} -> False
        OShift {} -> False
        OCmp {} -> False
        OCmpVal {} -> False
        OEqVal {} -> False
        OBits {} -> False
        OFloatBin {} -> False
        OI64Arith {} -> False
        OI64Bit {} -> False
        OI64Cmp {} -> False
        OFloatOfInt {} -> False
        OFloatCmp {} -> False
        OFloatTree {} -> False
        OFloatCmpTree {} -> False
        OFloat32Tree {} -> False
        OFloat32CmpTree {} -> False
        OFloat32Bin {} -> False
        OFloat32Cmp {} -> False
        OSafepointN {} -> False
        OSimdPair {} -> False
        ORvvVlMax -> False
        ORvvLanes {} -> False
        ORvvSumLoaded {} -> False
        OResult {} -> False
        OSafepoint -> False
        OStackCheck -> False
        OHartCell {} -> False
        ORegionRoom {} -> False
        OConstRaw64 {} -> False
        OConstF64 {} -> False
        OSolArith {} -> False
        OSolArithU {} -> False
        ORawCmp {} -> False
        OF64Bin {} -> False
        OF64Unary {} -> False
        OF64Cmp {} -> False
        OF64FromRaw64 {} -> False
        ORaw64FromF64 {} -> False
        ORaw64OfPred {} -> False
        OPredOfRaw64 {} -> False
        OLoadIdx {} -> False
        OStoreIdx {} -> False
        OSolFuelTick -> False
        OSolTrap -> False
      termAllocates s = \case
        TTailCall c _ -> not (calleeKind c == Local && S.member (calleeName c) s)
        TRet {} -> False
        TRetProduct {} -> False
        TBr {} -> False
        TCondBr {} -> False
        TUnreachable {} -> False
      blockAllocates s b = any (\(Instr _ op) -> opAllocates s op) (bInstrs b) || termAllocates s (bTerm b)
      sizeOf f = sum (map (length . bInstrs) (fnBlocks f))
      dropInFn summary
        | not (any (any (\(Instr _ op) -> case op of ORegionRoom {} -> True; _ -> False) . bInstrs) (fnBlocks fn)) = (fn, 0)
        | otherwise =
            let byId = summaryBlocks summary
                flow = summaryFlow summary
                roomPreds = S.fromList [v | b <- fnBlocks fn, Instr (Just (v, TPred)) (ORegionRoom _) <- bInstrs b]
                -- Reachability with just this room check committed to its
                -- passing edge. Other predecessors of the failing arm stay.
                canDrop b yes no =
                  let bid = bId b
                      forward x | x == bid = Just [yes]
                                | otherwise = S.toList <$> M.lookup x (successors flow)
                      backward x =
                        let incoming = M.findWithDefault S.empty x (predecessors flow)
                        in Just (S.toList (if x == no && no /= yes then S.delete bid incoming else incoming))
                      ancestors = fst (walkBlocks backward [bid])
                      paths = fst (walkBlocks forward [fnEntry fn,yes])
                      relevant = S.insert bid (S.intersection paths ancestors)
                   in all (\x -> maybe True (not . blockAllocates allocFreeFns) (M.lookup x byId)) (S.toList relevant)
                changedTerms = M.fromList
                  [ (bId b, TBr yes ys)
                  | b <- fnBlocks fn
                  , TCondBr p yes ys no _ <- [bTerm b]
                  , S.member p roomPreds
                  , canDrop b yes no ]
             in if M.null changedTerms
                then (fn, 0)
                else
                  let fn1 = fn {fnBlocks = [b {bTerm = M.findWithDefault (bTerm b) (bId b) changedTerms} | b <- fnBlocks fn]}
                      fn2 = pruneUnreachable (carry summary fn1)
                      uses = useCount (summarize fn2)
                      dropDeadRoom (Instr (Just (v, TPred)) (ORegionRoom _)) = uses v == 0
                      dropDeadRoom _ = False
                      fn3 = fn2 {fnBlocks = [b {bInstrs = filter (not . dropDeadRoom) (bInstrs b)} | b <- fnBlocks fn2]}
                      fn4 = forwardEmptyBlocks (dropDeadPure fn3)
                   in (fn4, max 0 (sizeOf fn - sizeOf fn4))
        where fn = summaryFn summary
      rewritten = M.map dropInFn summaries
   in (M.map fst rewritten, M.filter (> 0) (M.map snd rewritten))

-- ---- shared helpers ------------------------------------------------------


-- rename values everywhere; a substitution chain is followed to its end
substitute :: M.Map VId VId -> Fn -> Fn
substitute sub fn
  | M.null sub = fn
  | otherwise = fn {fnBlocks = map blk (fnBlocks fn)}
  where
    f v = case M.lookup v sub of
      Just w | w /= v -> f w
      _ -> v
    blk b = b {bInstrs = [Instr d (mapOpUses f op) | Instr d op <- bInstrs b], bTerm = mapTermUses f (bTerm b)}

-- pure definitions nothing uses, to a fixpoint (a dropped use may free another)
dropDeadPure :: Fn -> Fn
dropDeadPure = dropDeadPureWith . summarize

dropDeadPureWith :: Summary -> Fn
dropDeadPureWith = dropDeadWhere ((== Pure) . opEffect)

dropDeadWhere :: (Op -> Bool) -> Summary -> Fn
dropDeadWhere removable summary =
  let fn = summaryFn summary
      uses = useCount summary
      live (Instr (Just (v, _)) op) = not (removable op) || uses v /= 0
      live (Instr Nothing _) = True
      fn' = fn {fnBlocks = [b {bInstrs = filter live (bInstrs b)} | b <- fnBlocks fn]}
   in if fn' == fn then fn else dropDeadWhere removable (summarize fn')

-- ---- I64 boxes (C6 stage 3d) ---------------------------------------------

-- An I64 box made in this function (Lower.i64Box: T_BITS variant 4, width,
-- bits) answers a load of its bits (Lower.i64Bits: the word at 16) with the
-- bits it was made from: the box is immutable and live at the load, so no
-- reuse can have overwritten it.  A box nothing uses any more is dropped
-- with it (an allocation with no other effect): an I64 field read, or an
-- operation, whose box only fed the next operation builds nothing.
forwardI64Bits :: Summary -> Fn
forwardI64Bits summary
  | not (hasI64Box fn) = fn
  | otherwise =
      let defs = instructionDefs summary
          bitsOf w = case M.lookup w defs of
            Just (OMake 9004 4 [_, u]) -> Just u
            _ -> Nothing
          forwarded = M.fromList
            [ (v, u)
            | b <- fnBlocks fn, Instr (Just (v, TVal)) (OLoad TVal a 16) <- bInstrs b,
              Just (OAddress w) <- [M.lookup a defs], Just u <- [bitsOf w] ]
          fn1 = substitute forwarded fn {fnBlocks = [b {bInstrs = [i | i@(Instr d _) <- bInstrs b, maybe True (\(v, _) -> M.notMember v forwarded) d]} | b <- fnBlocks fn]}
       in dropDeadBoxes (dropDeadPure fn1)
  where fn = summaryFn summary

dropDeadBoxes :: Fn -> Fn
dropDeadBoxes fn =
  let uses = useCount (summarize fn)
      dead (Instr (Just (v, _)) (OMake 9004 4 [_, _])) = uses v == 0
      dead _ = False
      fn' = fn {fnBlocks = [b {bInstrs = filter (not . dead) (bInstrs b)} | b <- fnBlocks fn]}
   in if fn' == fn then fn else dropDeadPure fn'

hasI64Box :: Fn -> Bool
hasI64Box = any (any (\(Instr _ op) -> case op of OMake 9004 4 [_, _] -> True; _ -> False) . bInstrs) . fnBlocks

-- ---- pass 1: conversion pairs ---------------------------------------------

foldConversions :: Summary -> Fn
foldConversions summary =
  let fn = summaryFn summary
      defs = instructionDefs summary
      isZero v = M.lookup v defs == Just (OConstInt 0)
      sub = M.fromList
        [ (v, u)
        | (v, op) <- M.toList defs,
          Just u <- [case op of
            OUntag w | Just (OTag u) <- M.lookup w defs -> Just u
            OTag w | Just (OUntag u) <- M.lookup w defs -> Just u
            OTruth w | Just (OBoolOf u) <- M.lookup w defs -> Just u
            OIntOfWord _ _ w | Just (OWordOfInt u) <- M.lookup w defs -> Just u
            OWordOfInt w | Just (OIntOfWord _ _ u) <- M.lookup w defs -> Just u
            OArithU Add x z | isZero z -> Just x
            OArithU Add z x | isZero z -> Just x
            OArithU Sub x z | isZero z -> Just x
            _ -> Nothing]
        ]
      fn1 = substitute sub fn
      hasEqVal = any (\(Instr _ op) -> case op of OEqVal {} -> True; _ -> False) (concatMap bInstrs (fnBlocks fn1))
      fn' = if hasEqVal then lowerEqValToIntCmp (summaryFlow summary) fn1 else fn1
      -- the folded definitions themselves are now unused and pure: dropDeadPure takes them
      -- Product erasure can leave `truth True` guarding an impossible panic.
      -- Fold only the language's immutable Bool constructors, then remove
      -- blocks unreachable from the entry. Prefix effects/traps stay in place.
      -- Reuse the definition table above; most functions need no CFG rebuild.
      bool v = case M.lookup v defs of
        Just (OTruth w)->case M.lookup w defs of
          Just (ONullary 1 0)->Just False
          Just (ONullary 1 1)->Just True
          _->Nothing
        -- a tag of a raw Int is a tagged Int (a raw-Int copy's index into
        -- a vector view, Codegen.RawInts)
        Just (OIsInt w)|Just (OTag _)<-M.lookup w defs->Just True
        _->Nothing
      changed = M.fromList [(bId b,if yes then TBr t as else TBr e bs)
                          | b<-fnBlocks fn',TCondBr p t as e bs<-[bTerm b],Just yes<-[bool p]]
      branched=fn' {fnBlocks=[b {bTerm=M.findWithDefault (bTerm b) (bId b) changed} | b<-fnBlocks fn']}
   in if M.null changed then fn' else pruneUnreachable (carry summary branched)

-- When both operands of `OEqVal eq a b` are already known to be raw `TInt`s
-- on every path reaching the instruction (either defined by `OTag u` or
-- untagged by `OUntag` in a strictly dominating block or earlier in the same
-- block), `OEqVal eq a b` is identical to `OCmp (if eq then Eq else Ne) ua ub`.
lowerEqValToIntCmp :: Flow -> Fn -> Fn
lowerEqValToIntCmp flow fn =
  let doms = dominators flow
      live = reachable flow
      taggedDefs = M.fromList [(v, u) | b <- fnBlocks fn, Instr (Just (v, TVal)) (OTag u) <- bInstrs b]
      blockUntags = M.fromList
        [ (bId b, M.fromList [(x, u) | Instr (Just (u, TInt)) (OUntag x) <- bInstrs b])
        | b <- fnBlocks fn, S.member (bId b) live ]
      rewriteBlock b
        | S.notMember (bId b) live = b
        | otherwise =
            let strictDoms = [d | d <- S.toList (M.findWithDefault S.empty (bId b) doms), d /= bId b]
                domEnv = M.unions (taggedDefs : [M.findWithDefault M.empty d blockUntags | d <- strictDoms])
                step (env, acc) i@(Instr (Just (v, TInt)) (OUntag x)) =
                  (M.insert x v env, i : acc)
                step (env, acc) (Instr d@(Just (_, TPred)) (OEqVal eq a b))
                  | Just ua <- M.lookup a env, Just ub <- M.lookup b env =
                      (env, Instr d (OCmp (if eq then Eq else Ne) ua ub) : acc)
                step (env, acc) i = (env, i : acc)
             in b {bInstrs = reverse (snd (foldl' step (domEnv, []) (bInstrs b)))}
   in fn {fnBlocks = map rewriteBlock (fnBlocks fn)}

-- ---- pass 2: branch on the comparison ---------------------------------------

-- A join whose every edge passes the same constant leaves its other arm with
-- no way in (`p or True`, once a call that answers True is inlined): that arm,
-- and what only it reaches, goes with the join.
threadBooleanJoins :: Summary -> Fn
threadBooleanJoins input = if null joins then fn else pruneUnreachable (carry current threaded)
  where
    threaded = foldl' (threadJoin (instructionDefs current)) fn joins
    current = after forwardIntoBoolJoins input
    fn = summaryFn current
    joins = [bId b | b <- fnBlocks fn, isBoolJoin current b]

-- A join that tests its one parameter and branches: the parameter's truth
-- (`truth`), or the record test for True or for False (a `case` on the
-- Bool; Bool is type 1, False variant 0, True variant 1).  The arms come
-- back in truth order: where control goes when the parameter is True, then
-- when it is False.
boolJoinArms :: Block -> Maybe (VId, VId, (BId, [VId]), (BId, [VId]))
boolJoinArms b = case (bParams b, bInstrs b, bTerm b) of
  ([(vj, TVal)], [Instr (Just (q, TPred)) test], TCondBr c t as e bs) | c == q -> case test of
    OTruth w | w == vj -> Just (vj, q, (t, as), (e, bs))
    OTagTest 1 1 w | w == vj -> Just (vj, q, (t, as), (e, bs))
    OTagTest 1 0 w | w == vj -> Just (vj, q, (e, bs), (t, as))
    _ -> Nothing
  _ -> Nothing

-- the parameter and its test must have no use outside the join: once
-- the join is threaded away, nothing would define them on the
-- threaded paths (a QOS module tested the Bool again two joins later)
isBoolJoin :: Summary -> Block -> Bool
isBoolJoin summary b = case boolJoinArms b of
  Just (param, predValue, (t, _), (e, _)) ->
    bId b /= fnEntry (summaryFn summary) && t /= bId b && e /= bId b
      && useCount summary param == 1 && useCount summary predValue == 1
  Nothing -> False

-- `a or (b and c)` joins twice: the inner join does nothing but hand its
-- parameter to the outer one.  Its edges go to the outer join directly, so
-- each can be threaded by what it passes (the inner join then has no edge
-- left and goes).
forwardIntoBoolJoins :: Summary -> Fn
forwardIntoBoolJoins summary = if M.null forwarders then fn else
       let blocks' = [b {bTerm = retarget (bTerm b)} | b <- fnBlocks fn]
           targeted = S.fromList (concat [map fst (termSuccs (bTerm b)) | b <- blocks'])
        in fn {fnBlocks = [b | b <- blocks', M.notMember (bId b) forwarders || S.member (bId b) targeted]}
  where
    fn = summaryFn summary
    joins = S.fromList [bId b | b <- fnBlocks fn, isBoolJoin summary b]
    -- one step only: a forwarder that hands on to another forwarder waits
    forwarders = M.fromList
      [(bId b, j) | b <- fnBlocks fn, bId b /= fnEntry fn, ([(v, TVal)], [], TBr j [a]) <- [(bParams b, bInstrs b, bTerm b)],
                    a == v, j /= bId b, S.member j joins]
    edge target args = case (M.lookup target forwarders, args) of
      (Just j, [_]) -> (j, args)
      _ -> (target, args)
    retarget = \case
      TBr b as -> uncurry TBr (edge b as)
      TCondBr c b1 as1 b2 bs2 -> let (b1', as1') = edge b1 as1; (b2', bs2') = edge b2 bs2 in TCondBr c b1' as1' b2' bs2'
      other -> other

-- Threading only redirects edges or removes joins. Surviving operands keep their definitions.
threadJoin :: M.Map VId Op -> Fn -> BId -> Fn
threadJoin defs fn j = case [b | b <- fnBlocks fn, bId b == j] of
  [join] | Just (_, _, (t, as), (e, bs)) <- boolJoinArms join ->
    let -- an edge into the join: the argument it passes decides
        redirect a = case M.lookup a defs of
          Just (ONullary 1 1) -> Just (Left (TBr t as))
          Just (ONullary 1 0) -> Just (Left (TBr e bs))
          Just (OBoolOf p) -> Just (Right (TCondBr p t as e bs))
          _ -> Nothing
        rewriteTerm = \case
          TBr b [a] | b == j, Just r <- redirect a -> either id id r
          -- a conditional edge into the join: only a constant can be threaded
          TCondBr c b1 as1 b2 bs2 ->
            let one b args = case (b == j, args) of
                  (True, [a]) | Just (Left (TBr b' args')) <- redirect a -> (b', args')
                  _ -> (b, args)
                (b1', as1') = one b1 as1
                (b2', bs2') = one b2 bs2
             in TCondBr c b1' as1' b2' bs2'
          other -> other
        blocks' = [b {bTerm = rewriteTerm (bTerm b)} | b <- fnBlocks fn]
        stillTargeted = or [j `elem` map fst (termSuccs (bTerm b)) | b <- blocks', bId b /= j]
     in fn {fnBlocks = if stillTargeted then blocks' else filter ((/= j) . bId) blocks'}
  _ -> fn

-- ---- pass 3: share pure operations within a block ---------------------------

sharePureInBlock :: Fn -> Fn
sharePureInBlock fn =
  let sub = M.unions (map blockSub (fnBlocks fn))
      blockSub b = snd (foldl' step (M.empty, M.empty) (bInstrs b))
      step (seen, sub') (Instr (Just (v, _)) op)
        -- a checked operation given the same operands again answers the
        -- same, or the first one trapped and this one is never reached
        | opEffect op == Pure || (case op of OArith {} -> True; _ -> False) =
            let op' = mapOpUses (resolve sub') op
             in case M.lookup op' seen of
                  Just u -> (seen, M.insert v u sub')
                  Nothing -> (M.insert op' v seen, sub')
      step acc _ = acc
      resolve m v = case M.lookup v m of
        Just w -> resolve m w
        Nothing -> v
   in substitute sub fn

-- Exact Int arithmetic may allocate a BigInt, so it remains a RuntimeCall
-- for scheduling, liveness and register allocation. For value numbering and
-- dead results only, +, - and * have deterministic mathematical results.
-- Neither a checked raw operation nor division has this property.
exactTotal :: Op -> Bool
exactTotal (OArithVal op _ _) = op /= Div
exactTotal _ = False

-- Work on already evaluated SSA operands. Replacing an answer never skips
-- evaluation of an effectful operand. Keep value numbers within a straight
-- line of arithmetic and pure operations, never across a region or call.
simplifyExact :: Summary -> Fn
simplifyExact s
  | not (any exactTotal (M.elems defs)) = fn
  | otherwise = dropDeadWhere removable (summarize rewritten)
  where
    fn = summaryFn s
    defs = instructionDefs s
    removable op = opEffect op == Pure || exactTotal op
    (_, blocks) = mapAccumL block (nextValue s) (fnBlocks fn)
    rewritten = substitute (M.unions (map fst blocks)) (fn {fnBlocks = map snd blocks})
    block start b =
      let ((end, _, aliases, _), pieces) = mapAccumL step (start,M.empty,M.empty,Nothing) (bInstrs b)
       in (end,(aliases,b {bInstrs = concat pieces}))
    literal v = case M.lookup v defs of
      Just (OTag u) -> case M.lookup u defs of Just (OConstInt n) -> Just n; _ -> Nothing
      _ -> Nothing
    step state@(n,seen,aliases,zero) i@(Instr d op) = case (d,op) of
      (Just (v,TVal), OArithVal kind a b) | exactTotal op ->
        let resolve u = M.findWithDefault u u aliases
            isZero u = Just u == zero || literal u == Just 0
            x = resolve a
            y = resolve b
            alias u = ((n,seen,M.insert v u aliases,zero),[])
            key = if kind /= Sub && x > y then (kind,y,x) else (kind,x,y)
         in case kind of
              Add | isZero x -> alias y
              Add | isZero y -> alias x
              Sub | isZero y -> alias x
              Sub | x == y, Just z <- zero -> alias z
              Sub | x == y -> ((n+1,seen,aliases,Just v),
                [Instr (Just (VId n,TInt)) (OConstInt 0), Instr d (OTag (VId n))])
              Mul | isZero x -> alias x
              Mul | isZero y -> alias y
              Mul | literal x == Just 1 -> alias y
              Mul | literal y == Just 1 -> alias x
              _ | Just u <- M.lookup key seen -> alias u
                | otherwise -> ((n,M.insert key v seen,aliases,zero),[i])
      _ | opEffect op == Pure -> (state,[i])
        | otherwise -> ((n,M.empty,aliases,zero),[i])

-- Explore at most 16 paths in a small, acyclic exact-Int function. A
-- repeated comparison of unchanged inputs takes the same edge. Within
-- each path, number expressions and give parameters the numbers of their
-- incoming arguments. A replacement must be available (dominate) AND
-- agree on every path reaching its definition. Nothing is hoisted. The
-- allocator still sees every call and keeps reused values live over ticks.
shareExactPaths :: Summary -> Fn
shareExactPaths s
  | length blocks <= 32, sum (map (length . bInstrs) blocks) <= 128,
    any exactTotal (M.elems defs), not (summaryCyclic s),
    Just candidates <- walk M.empty M.empty M.empty (fnEntry fn) (map fst (bParams entry)),
    let aliases = M.mapMaybe S.lookupMin candidates, not (M.null aliases)
  = let out = clean (simplifyExact (summarize (substitute aliases fn)))
        -- Merely forwarding a block argument can extend live ranges and
        -- cost extra moves. Require removal of real arithmetic or a test.
        work f = length [() | b <- fnBlocks f, Instr _ op <- bInstrs b, exactTotal op || comparison op]
    in if work out < work fn then out else fn
  | otherwise = fn
  where
    fn = summaryFn s
    blocks = fnBlocks fn
    entry = summaryBlocks s M.! fnEntry fn
    defs = instructionDefs s
    doms = dominators (summaryFlow s)
    home = definitionBlocks s
    -- Keep the original SSA identifier as the number of the first occurrence.
    -- Aliases are facts local to a path until intersected at the split.
    resolve env x = M.findWithDefault x x env
    walk env seen facts label args = do
      block <- M.lookup label (summaryBlocks s)
      let params = zip (bParams block) args
          bind (values,table,proof) ((v,ty),number) =
            let available u = maybe False (\bid -> S.member bid (doms M.! label)) (M.lookup u home)
                matches = M.keysSet (M.filterWithKey (\u r -> r == number && available u) values)
                -- Literals participate in equality proofs but rematerializing
                -- one in a branch is cheaper than keeping it live across calls.
                proof' | ty == TVal, maybe True exactTotal (M.lookup v defs) = M.insert v matches proof
                       | otherwise = proof
            in (M.insert v number values,table,proof')
          step st (Instr Nothing OSafepoint) = Just st
          step st (Instr Nothing OStackCheck) | label == fnEntry fn = Just st
          step (values,table,proof) (Instr (Just dest@(v,_)) op)
            | comparison op = Just (M.insert v v values,table,proof)
            | exactTotal op || literal op =
                let key = mapOpUses (resolve values) op
                    number = M.findWithDefault v key table
                in Just (bind (values,M.insert key number table,proof) (dest,number))
          step _ _ = Nothing
      (values,table,proof) <- foldM step (foldl' bind (env,seen,M.empty) params) (bInstrs block)
      let next = walk values table
      rest <- case mapTermUses (resolve values) (bTerm block) of
        TRet _ -> Just M.empty
        TBr dest xs -> next facts dest xs
        TCondBr p y ys n ns | Just test <- M.lookup p defs, comparison test ->
          case M.lookup test facts of
            Just True -> next facts y ys
            Just False -> next facts n ns
            Nothing | M.size facts < 4 -> M.unionWith S.intersection
              <$> next (M.insert test True facts) y ys
              <*> next (M.insert test False facts) n ns
            _ -> Nothing
        _ -> Nothing
      pure (M.union proof rest)
    comparison OEqVal{} = True
    comparison OCmpVal{} = True
    comparison _ = False
    literal OConstInt{} = True
    literal OTag{} = True
    literal _ = False
    -- A dead join parameter can free its producers and then a whole test.
    clean f =
      let discard op = exactTotal op || opEffect op == Pure
          trimmed = forwardEmptyBlocks (dropDeadWhere discard (summarize (dropUnusedParameters f)))
          collapse b = case bTerm b of
            TCondBr _ y ys n ns | y == n && ys == ns -> b {bTerm=TBr y ys}
            _ -> b
          out = dropDeadComparisons (trimmed {fnBlocks=map collapse (fnBlocks trimmed)})
      in if out == f then f else clean out

-- Inlining a constructor followed by a match can leave a conditional tick
-- even after the payload has been forwarded. Two copies of the match then
-- test the same inputs twice. Prove the answer separately on the two paths
-- of the entry test. Only commit if both reduce to the same tagged literal.
-- The path numbers are proof facts, never physical values reused across a
-- safepoint. Keep each path's ticks in order, including their multiplicity.
foldRepeatedTest :: Summary -> Fn
foldRepeatedTest s
  | entry:rest <- fnBlocks fn, bId entry == fnEntry fn,
    TCondBr p t ts f fs <- bTerm entry,
    Instr (Just (tested,TPred)) test : _ <- reverse (bInstrs entry),
    tested == p, comparison test, any conditional rest,
    length rest <= 16, sum (map (length . bInstrs) rest) <= 96, not (summaryCyclic s),
    Just (a,yes) <- follow test True t ts,
    Just (b,no) <- follow test False f fs, a == b,
    length yes + length no <= sum (map (length . bInstrs) rest)
  = let exit = BId (nextBlock s)
        raw = VId (nextValue s)
        val = VId (nextValue s + 1)
        result = Block exit [] [Instr (Just (raw,TInt)) (OConstInt a),
                                Instr (Just (val,TVal)) (OTag raw)] (TRet val)
        arm _ [] = (exit,[])
        arm n ticks = let label = BId (nextBlock s + n)
                      in (label,[Block label [] ticks (TBr exit [])])
        (y,ys) = arm 1 yes
        (n,ns) = arm 2 no
        branch | yes == no = TBr y []
               | otherwise = TCondBr p y [] n []
        blocks = entry {bTerm=branch} : ys ++ (if yes==no then [] else ns) ++ [result]
    in dropDeadComparisons (fn {fnBlocks=blocks})
  | otherwise = fn
  where
    fn = summaryFn s
    comparison OEqVal{} = True
    comparison OCmpVal{} = True
    comparison _ = False
    conditional b = case bTerm b of TCondBr{} -> True; _ -> False
    -- Follow only the very same comparison on the same SSA inputs. No
    -- loads, mutation, regions, arbitrary calls, division or checked ops.
    follow test choice = walk M.empty M.empty [] False
      where
        walk values seen ticks repeated label args = do
          b <- M.lookup label (summaryBlocks s)
          let bound = M.union (M.fromList (zip (map fst (bParams b)) args)) values
          (env,table,events) <- foldM number (bound,seen,ticks) (bInstrs b)
          let get v = M.findWithDefault v v env
              next = walk env table events
          case mapTermUses get (bTerm b) of
            TBr dest xs -> next repeated dest xs
            TCondBr v y ys n ns | M.lookup v (instructionDefs s) == Just test ->
              if choice then next True y ys else next True n ns
            TRet v | repeated -> case M.lookup v (instructionDefs s) of
              Just (OArithVal Sub x y) | get x == get y -> Just (0,reverse events)
              Just (OTag u) | Just (OConstInt k) <- M.lookup u (instructionDefs s) -> Just (k,reverse events)
              _ -> Nothing
            _ -> Nothing
        number (env,seen,ticks) i@(Instr Nothing OSafepoint) = Just (env,seen,i:ticks)
        number (env,seen,ticks) (Instr (Just (v,_)) op) = do
          guard (op == test || exactTotal op || case op of OTag{} -> True; OConstInt{} -> True; _ -> False)
          let key = mapOpUses (\u -> M.findWithDefault u u env) op
              rep = M.findWithDefault v key seen
          pure (M.insert v rep env,M.insert key rep seen,ticks)
        number _ _ = Nothing

-- ---- pass 3b: share non-constant pure operations across dominating blocks ---
-- Reuses a pure non-constant computation from a strictly dominating block `d`
-- in block `b` when no register-clobbering instruction can execute between the
-- dominating definition and any use of the duplicate value. Rematerializable
-- constants (OConstInt, ONullary, OBits, OSymbol, OFunValue) and hart/region
-- reads stay block-local so register live ranges never lengthen across calls.
sharePureAcrossBlocks :: Bool -> Fn -> Fn
sharePureAcrossBlocks inlineFloats = sharePureAcrossBlocksWith inlineFloats . summarize

sharePureAcrossBlocksWith :: Bool -> Summary -> Fn
sharePureAcrossBlocksWith inlineFloats summary =
  let fn = summaryFn summary
      flow = summaryFlow summary
      doms = dominators flow
      preds = predecessors flow
      live = reachable flow
      byId = summaryBlocks summary
      clobbers op = clobbersRegisters inlineFloats op || case op of
        OStrLen {} -> True; OCharAt {} -> True; _ -> False
      blockHasClobber bid = maybe False (any (\(Instr _ op) -> clobbers op) . bInstrs) (M.lookup bid byId)
      useBlocksOf = M.fromListWith S.union
        [ (u, S.singleton (bId b))
        | b <- fnBlocks fn
        , S.member (bId b) live
        , u <- concatMap (\(Instr _ op) -> opUses op) (bInstrs b) ++ termUses (bTerm b) ]
      -- Backward walk from the blocks using `v` (and `b` itself) stopping at
      -- dominator `d`: every block on any execution path from `d` to a use of `v`.
      spanFrom d b v = walk S.empty (S.toList (S.insert b (M.findWithDefault S.empty v useBlocksOf)))
        where
          walk seen [] = seen
          walk seen (x : xs)
            | x == d || S.member x seen = walk seen xs
            | otherwise =
                let ps = S.toList (S.intersection live (M.findWithDefault S.empty x preds))
                 in walk (S.insert x seen) (ps ++ xs)
      -- Candidate dominating definitions that have no register-clobbering
      -- instruction after them in their own defining block.
      domDefs :: M.Map BId (M.Map Op VId)
      domDefs = M.fromList
        [ (bId b, M.fromList
            [ (op, v)
            | (Instr (Just (v, _)) op, rest) <- tailsWithRest (bInstrs b)
            , crossShareable op
            , not (any (\(Instr _ rop) -> clobbers rop) rest) ])
        | b <- fnBlocks fn
        , S.member (bId b) live ]
      tailsWithRest [] = []
      tailsWithRest (x : xs) = (x, xs) : tailsWithRest xs
      resolve sub v = case M.lookup v sub of
        Just w | w /= v -> resolve sub w
        _ -> v
      -- Process blocks in topological dominator-size order so multi-hop chains
      -- resolve cleanly.
      orderedBlocks =
        [ b | b <- fnBlocks fn, S.member (bId b) live ]
      subFinal = foldl' visitBlock M.empty orderedBlocks
      visitBlock sub b =
        let bid = bId b
            strictDoms = [d | d <- S.toList (M.findWithDefault S.empty bid doms), d /= bid]
            step sub' (Instr (Just (v, _)) op)
              | crossShareable op =
                  let op' = mapOpUses (resolve sub') op
                      candidates =
                        [ u
                        | d <- strictDoms
                        , Just m <- [M.lookup d domDefs]
                        , Just u <- [M.lookup op' (M.mapKeys (mapOpUses (resolve sub')) m)]
                        , all (not . blockHasClobber) (S.toList (spanFrom d bid v)) ]
                   in case candidates of
                        u : _ -> M.insert v u sub'
                        [] -> sub'
            step sub' _ = sub'
         in foldl' step sub (bInstrs b)
   in foldConversions (if M.null subFinal then summary else carry summary (substitute subFinal fn))

crossShareable :: Op -> Bool
crossShareable = \case
  OUntag {} -> True; OTag {} -> True; OField {} -> True; OWordOfInt {} -> True; OIntOfWord {} -> True
  OTruth {} -> True; OBoolOf {} -> True; ONot {} -> True; OIsInt {} -> True
  OTagTest {} -> True; OVariantTest {} -> True; OVariantOf {} -> True
  OAddress {} -> True; OIndex {} -> True; OIndexByte {} -> True; OVectorView {} -> True
  OArithU {} -> True; OArithFits {} -> True; OBit {} -> True; OCmp {} -> True
  OSolArithU {} -> True; ORawCmp {} -> True; OF64Bin {} -> True; OF64Unary {} -> True
  OF64Cmp {} -> True; OF64FromRaw64 {} -> True; ORaw64FromF64 {} -> True
  ORaw64OfPred {} -> True; OPredOfRaw64 {} -> True
  _ -> False

-- Single-use F64/F32 arithmetic within a block becomes a tree, including
-- arithmetic operands of comparisons. Each precision has its own candidates;
-- effects clear both maps, and the fixed scratch budget bounds every tree.
-- Operand order and the operation at each node stay unchanged: no FMA,
-- reassociation, or removal of an intermediate F32 rounding step.
fuseFloatTrees :: Summary -> Fn
fuseFloatTrees summary = fn {fnBlocks = map blk (fnBlocks fn)}
  where
    fn = summaryFn summary
    once v = useCount summary v == 1
    blk b = b {bInstrs = go M.empty M.empty (bInstrs b)}
    go _ _ [] = []
    go ds ss (Instr (Just (v, ty)) op : rest)
      | Just (single, tree, fused) <- treeOf ds ss op =
          let op' = if fused then (if single then OFloat32Tree else OFloatTree) tree else op
              add m = if once v then M.insert v tree m else m
           in Instr (Just (v, ty)) op' : go (if single then ds else add ds) (if single then add ss else ss) rest
      | Just op' <- comparison ds ss op = Instr (Just (v, ty)) op' : go ds ss rest
    -- The leaves are already evaluated SSA values. Only the arithmetic
    -- moves past a plain load. Runtime calls (including fuel) still stop it.
    go ds ss (i@(Instr _ OLoad{}) : rest) = i : go ds ss rest
    go ds ss (i@(Instr _ op) : rest) = i : (if opEffect op == Pure then go ds ss else go M.empty M.empty) rest
    treeOf ds _ (OFloatBin o a b) | o /= FSqrt = Just (False, fst (fuse ds o a b), snd (fuse ds o a b))
    treeOf _ ss (OFloat32Bin o a b) | o /= FSqrt = Just (True, fst (fuse ss o a b), snd (fuse ss o a b))
    treeOf _ _ _ = Nothing
    comparison ds _ (OFloatCmp o a b) = cmp ds (OFloatCmpTree o) a b
    comparison _ ss (OFloat32Cmp o a b) = cmp ss (OFloat32CmpTree o) a b
    comparison _ _ _ = Nothing
    cmp cands ctor a b =
      let x = graft cands (FLeaf a); y = graft cands (FLeaf b)
       in if (x /= FLeaf a || y /= FLeaf b) && max (ftreeRegisters x) (1 + ftreeRegisters y) <= ftreeScratch
          then Just (ctor x y) else Nothing
    fuse cands o a b =
      let whole = FNode o (graft cands (FLeaf a)) (graft cands (FLeaf b))
          original = FNode o (FLeaf a) (FLeaf b)
       in if ftreeRegisters whole <= ftreeScratch && whole /= original then (whole, True) else (original, False)
    graft cands (FLeaf v) = M.findWithDefault (FLeaf v) v cands
    graft cands (FNode o x y) = FNode o (graft cands x) (graft cands y)

-- Division by a literal. q = x / d with d a literal other than 0 and -1
-- cannot trap (no zero divisor) and cannot overflow (|q| <= |x|); then
-- p = q * d cannot overflow (|p| <= |x|), and x - p, the remainder, cannot
-- either (|x - p| < |d|). `%` reaches here as exactly that Div/Mul/Sub, so
-- `x % 2` loses its zero test, its fit tests and its second division.
-- First traps are unchanged: none of the three could trap.
foldDivisors :: Summary -> Fn
foldDivisors summary=fn {fnBlocks=map block (fnBlocks fn)}
  where
    fn=summaryFn summary
    defs=instructionDefs summary
    literal v=case M.lookup v defs of Just (OConstInt d) -> Just d; _ -> Nothing
    safe d=d/=0 && d/=(-1)
    quotient v=case M.lookup v defs of
      Just (OArith Div x b) | Just d<-literal b, safe d -> Just (x,d)
      Just (OArithU Div x b) | Just d<-literal b, safe d -> Just (x,d)
      _ -> Nothing
    -- q * d (either order), q a quotient of x by d
    product' v=case M.lookup v defs of
      Just o | Just (l,r)<-mulOf o -> case (quotient l,literal r,quotient r,literal l) of
        (Just (x,d),Just d',_,_) | d==d' -> Just x
        (_,_,Just (x,d),Just d') | d==d' -> Just x
        _ -> Nothing
      _ -> Nothing
    mulOf o=case o of OArith Mul l r -> Just (l,r); OArithU Mul l r -> Just (l,r); _ -> Nothing
    block b=b {bInstrs=map instr (bInstrs b)}
    instr i=case i of
      Instr d@(Just _) (OArith Div x b) | Just a<-literal x, Just k<-literal b, safe k -> Instr d (OConstInt (a `div` k))
      Instr d@(Just _) (OArithU Div x b) | Just a<-literal x, Just k<-literal b, safe k -> Instr d (OConstInt (a `div` k))
      Instr d@(Just _) (OArith Div x b) | Just k<-literal b, safe k -> Instr d (OArithU Div x b)
      Instr d@(Just (v,_)) (OArith Mul l r) | Just _<-product' v -> Instr d (OArithU Mul l r)
      Instr d@(Just _) (OArith Sub x p) | Just x'<-product' p, x'==x -> Instr d (OArithU Sub x p)
      _ -> i

-- Fold until nothing folds: a result can be the next operation's operand, in
-- the same block or carried into the next one, and one that comes to 0 or 1 can
-- make that operation go (`x + (3 * 4 - 12)` is `x`).
foldConstants :: Summary -> Fn
foldConstants s
  | folded == summaryFn s = folded
  | otherwise = simplifyExact (again foldConstants (again forwardSingleValued (carry s folded)))
  where
    folded = foldConstantArith s
    again pass t = carry t (pass t)

-- Exact Int +, -, * of two literals whose result is a small Int on every
-- target width: `ctrl keyC` after inlining is `4000 + 46`
-- (docs/2026-11-26-NULLARY-LITERAL-FOLD.md). The bound is the 32-bit
-- targets' tagged range with room to spare, so the fast path could not have
-- overflowed and the result needs no check on any width.
foldConstantArith :: Summary -> Fn
foldConstantArith summary=fn {fnBlocks=snd (mapAccumL block next0 (fnBlocks fn))}
  where
    fn=summaryFn summary
    defs=instructionDefs summary
    next0=nextValue summary
    literal v=case M.lookup v defs of
      Just (OConstInt d) -> Just d
      Just (OTag u) | Just (OConstInt d)<-M.lookup u defs -> Just d
      _ -> Nothing
    small d=abs d<2^(28::Int)
    -- 2^k for k in 1..62
    power v=case M.lookup v defs of
      Just (OConstInt d) -> lookup d [(2^j,j) | j<-[1..62::Int]]
      _ -> Nothing
    compute op a b=case op of Add -> Just (a+b); Sub -> Just (a-b); Mul -> Just (a*b); _ -> Nothing
    known op x y=do
      a<-literal x; b<-literal y
      r<-compute op a b
      if small a && small b && small r then Just r else Nothing
    block next b=let (next',groups)=mapAccumL instr next (bInstrs b) in (next',b {bInstrs=concat groups})
    instr next i=case i of
      Instr d@(Just (_,TVal)) (OArithVal op x y) | Just r<-known op x y ->
        (next+1,[Instr (Just (VId next,TInt)) (OConstInt r),Instr d (OTag (VId next))])
      Instr d@(Just (_,TInt)) (OArith op x y) | Just r<-known op x y -> (next,[Instr d (OConstInt r)])
      Instr d@(Just (_,TInt)) (OArithU op x y) | Just r<-known op x y -> (next,[Instr d (OConstInt r)])
      -- an unchecked product by a power of two is a left shift
      Instr d@(Just (_,TInt)) (OArithU Mul x y) | Just k<-power y -> (next,[Instr d (OShlImm x k)])
                                                 | Just k<-power x -> (next,[Instr d (OShlImm y k)])
      _ -> (next,[i])

-- raw loop-carried Ints, only where a header could carry one (a loop's
-- header parameter is a tagged word some back edge tags)
carryRawAll :: Summary -> Fn
carryRawAll s
  | not (summaryCyclic s) = f
  | not (any (\b -> any ((==TVal) . snd) (bParams b)) (fnBlocks f)) = f
  | not (any (\(Instr _ o) -> case o of OTag _ -> True; _ -> False) (concatMap bInstrs (fnBlocks f))) = f
  | otherwise = dropDeadPure (dropUnusedParameters (carryRawWith s))
  where f = summaryFn s

-- Multi-arm ADT/enum dispatch (G7): hoist the pointer-tag check, typeid
-- check, and 32-bit variant load out of a linear chain of 2+ OVariantTest /
-- OTagTest checks on the same (tid, scrutinee) into a single OVariantOf,
-- replacing each arm test with a direct integer compare against the variant.
hoistVariantDispatch :: Summary -> Fn
hoistVariantDispatch summary
  | not hasTest = fn
  | M.null rewrites = fn
  | otherwise = fn {fnBlocks = [M.findWithDefault b (bId b) rewrites | b <- fnBlocks fn]}
  where
    hasTest = any (any (\(Instr _ op) -> case op of OVariantTest {} -> True; OTagTest {} -> True; _ -> False) . bInstrs) (fnBlocks fn)
    byId = summaryBlocks summary
    predCounts = edgeCounts (summaryFlow summary)
    fn = summaryFn summary
    validTest = \case
      OVariantTest tid c x | tid >= 0 && toInteger tid <= 2147483647 && c >= 0 && immediateNullary tid c == Nothing -> Just (tid, c, x)
      OTagTest tid c x | tid >= 0 && toInteger tid <= 2147483647 && c >= 0 && immediateNullary tid c == Nothing -> Just (tid, c, x)
      _ -> Nothing
    headTest b = case (reverse (bInstrs b), bTerm b) of
      (Instr (Just (p, TPred)) op : _, TCondBr p' _ _ e [])
        | p == p', useCount summary p == 1, Just (tid, c, x) <- validTest op -> Just (p, tid, c, x, e)
      _ -> Nothing
    linkTest tid x bid = case M.lookup bid byId of
      Just b | bid /= fnEntry fn, null (bParams b), M.lookup bid predCounts == Just 1 ->
        case (reverse (bInstrs b), bTerm b) of
          (Instr (Just (p, TPred)) op : prefix, TCondBr p' _ _ e bs)
            | all (\(Instr _ i) -> opEffect i == Pure) prefix, p == p', useCount summary p == 1, Just (tid', c, x') <- validTest op, tid' == tid, x' == x ->
                Just (b, p, c, if null bs then Just e else Nothing)
          _ -> Nothing
      _ -> Nothing
    follow tid x seen bid
      | S.member bid seen = []
      | otherwise = case linkTest tid x bid of
          Nothing -> []
          Just (b, p, c, mNext) ->
            (b, p, c) : maybe [] (follow tid x (S.insert bid seen)) mNext
    (_, _, rewrites) = foldl' step (nextValue summary, S.empty, M.empty) (fnBlocks fn)
    step st@(nextV, claimed, acc) b
      | S.member (bId b) claimed = st
      | Just (p0, tid, c0, x, e0) <- headTest b =
          case follow tid x (S.singleton (bId b)) e0 of
            [] -> st
            chain ->
              let vVar = VId nextV
                  k0 = VId (nextV + 1)
                  b0' = b {bInstrs = init (bInstrs b) ++ [Instr (Just (vVar, TInt)) (OVariantOf tid x), Instr (Just (k0, TInt)) (OConstInt (fromIntegral c0)), Instr (Just (p0, TPred)) (OCmp Eq vVar k0)]}
                  (nextV', chainBlocks) = foldl' (\(nv, bs) (eb, pe, ce) ->
                    let ke = VId nv
                        eb' = eb {bInstrs = init (bInstrs eb) ++ [Instr (Just (ke, TInt)) (OConstInt (fromIntegral ce)), Instr (Just (pe, TPred)) (OCmp Eq vVar ke)]}
                     in (nv + 1, (bId eb, eb') : bs)) (nextV + 2, [(bId b, b0')]) chain
                  claimed' = S.union claimed (S.fromList (map fst chainBlocks))
               in (nextV', claimed', M.union (M.fromList chainBlocks) acc)
      | otherwise = st

-- ===========================================================================
-- Shared SSA optimization pipeline for the SolJitIR profile (Phase 5: J3)
-- ===========================================================================
-- Every pass preserves exact Sol fallback reasons, poison ordering (including
-- dead trapping operations), and fuel-charge ordering, and is verified with
-- `verifyFnProfileWith SolJitIR`.

solPasses :: [(String, Summary -> Fn)]
solPasses =
  [ ("sol-fold-conversions", cleanAfter solFoldConversions)
  , ("sol-fold-constants", cleanAfter solFoldConstants)
  , ("sol-discharge-checks", cleanAfter solDischargeChecks)
  , ("forward-empty-blocks", forwardEmptyBlocks . summaryFn)
  , ("forward-single-valued-parameters", forwardSingleValued)
  , ("share-pure-in-block", cleanAfter (sharePureInBlock . summaryFn))
  , ("share-pure-across-blocks", cleanAfter (sharePureAcrossBlocksWith True))
  , ("sol-fold-conversions-2", cleanAfter solFoldConversions)
  , ("drop-dead-pure", dropDeadPureWith)
  ]
  where
    cleanAfter pass summary = dropDeadPureWith (after pass summary)

simplifySolFn :: Program -> Fn -> Either String (Fn, Int)
simplifySolFn program fn0 = do
  (s, removed) <- go False (summarize fn0) solPasses
  pure (summaryFn s, removed)
  where
    size f = sum (map (length . bInstrs) (fnBlocks f))
    verify = verifyFnProfileWith SolJitIR program
    go _ s [] = Right (s, size fn0 - size (summaryFn s))
    go verified s ((name, pass) : rest) =
      let f = summaryFn s
          f' = pass s
          s' = carry s f'
       in if verified && f' == f
            then go True s rest
            else case verify s' of
              Left err -> Left ("simplifySol " ++ name ++ " on " ++ fnName f ++ ": " ++ err
                                 ++ "\n-- before " ++ name ++ ":\n" ++ dumpFn f ++ "-- after:\n" ++ dumpFn f')
              Right () -> go True s' rest

simplifySolProgram :: Program -> Either String (Program, M.Map Name Int)
simplifySolProgram program = do
  results <- traverse (simplifySolFn program) program
  pure (M.map fst results, M.filter (> 0) (M.map snd results))

-- Fold SolJitIR pred/raw64 round-trips, algebraic identities that cannot
-- overflow Int64, and constant conditional branches.
solFoldConversions :: Summary -> Fn
solFoldConversions summary =
  let fn = summaryFn summary
      defs = instructionDefs summary
      isRaw k v = M.lookup v defs == Just (OConstRaw64 k)
      sub = M.fromList
        [ (v, u)
        | (v, op) <- M.toList defs
        , Just u <- [case op of
            OPredOfRaw64 w | Just (ORaw64OfPred p) <- M.lookup w defs -> Just p
            ORawCmp Ne w z | isRaw 0 z, Just (ORaw64OfPred p) <- M.lookup w defs -> Just p
            ORawCmp Ne z w | isRaw 0 z, Just (ORaw64OfPred p) <- M.lookup w defs -> Just p
            OSolArith Add x z | isRaw 0 z -> Just x
            OSolArith Add z x | isRaw 0 z -> Just x
            OSolArith Sub x z | isRaw 0 z -> Just x
            OSolArith Mul x o | isRaw 1 o -> Just x
            OSolArith Mul o x | isRaw 1 o -> Just x
            OSolArithU Add x z | isRaw 0 z -> Just x
            OSolArithU Add z x | isRaw 0 z -> Just x
            OSolArithU Sub x z | isRaw 0 z -> Just x
            OSolArithU Mul x o | isRaw 1 o -> Just x
            OSolArithU Mul o x | isRaw 1 o -> Just x
            _ -> Nothing]
        ]
      fn1 = substitute sub fn
      defs1 = instructionDefs (if M.null sub then summary else carry summary fn1)
      constPred p = case M.lookup p defs1 of
        Just (OPredOfRaw64 w) | Just (OConstRaw64 k) <- M.lookup w defs1 -> Just (k /= 0)
        Just (ORawCmp cc a b)
          | Just (OConstRaw64 x) <- M.lookup a defs1
          , Just (OConstRaw64 y) <- M.lookup b defs1 -> Just (solCmpConst cc x y)
        Just (ONot q) -> not <$> constPred q
        _ -> Nothing
      changed = M.fromList
        [ (bId b, if yes then TBr t as else TBr e bs)
        | b <- fnBlocks fn1
        , TCondBr p t as e bs <- [bTerm b]
        , Just yes <- [constPred p] ]
      fn2 = fn1 {fnBlocks = [b {bTerm = M.findWithDefault (bTerm b) (bId b) changed} | b <- fnBlocks fn1]}
   in if M.null changed then fn1 else pruneUnreachable (carry summary fn2)
  where
    solCmpConst cc x y = case cc of
      Lt -> x < y; Le -> x <= y; Gt -> x > y; Ge -> x >= y; Eq -> x == y; Ne -> x /= y

-- Fold SolJitIR constant arithmetic ONLY when guaranteed not to overflow or
-- divide by zero (so trapping constant expressions keep their runtime poison).
solFoldConstants :: Summary -> Fn
solFoldConstants summary = fn {fnBlocks = map blk (fnBlocks fn)}
  where
    fn = summaryFn summary
    defs = instructionDefs summary
    rawLit v = case M.lookup v defs of Just (OConstRaw64 k) -> Just k; _ -> Nothing
    f64Lit v = case M.lookup v defs of Just (OConstF64 w) -> Just w; _ -> Nothing
    lo = toInteger (minBound :: Int64)
    hi = toInteger (maxBound :: Int64)
    safeRaw op a b = case op of
      Add -> fit (toInteger a + toInteger b)
      Sub -> fit (toInteger a - toInteger b)
      Mul -> fit (toInteger a * toInteger b)
      Div | b == 0 || (a == minBound && b == -1) -> Nothing
          | otherwise -> Just (a `div` b)
      where fit r = if r >= lo && r <= hi then Just (fromIntegral r) else Nothing
    blk b = b {bInstrs = map instr (bInstrs b)}
    instr i = case i of
      Instr d@(Just (_, TRaw W64)) (OSolArith op a b)
        | Just x <- rawLit a, Just y <- rawLit b, Just r <- safeRaw op x y ->
            Instr d (OConstRaw64 r)
      Instr d@(Just (_, TRaw W64)) (OSolArithU op a b)
        | Just x <- rawLit a, Just y <- rawLit b, Just r <- safeRaw op x y ->
            Instr d (OConstRaw64 r)
      Instr d@(Just (_, TF64)) (OF64FromRaw64 a)
        | Just x <- rawLit a ->
            Instr d (OConstF64 (castDoubleToWord64 (fromIntegral x :: Double)))
      Instr d@(Just (_, TF64)) (OF64Bin op a b)
        | op /= FSqrt, Just x <- f64Lit a, Just y <- f64Lit b ->
            let dx = castWord64ToDouble x; dy = castWord64ToDouble y
                r = case op of FAdd -> dx + dy; FSub -> dx - dy; FMul -> dx * dy; FDiv -> dx / dy; FSqrt -> sqrt dx
             in Instr d (OConstF64 (castDoubleToWord64 r))
      _ -> i

-- Discharge checked OSolArith -> OSolArithU when proven safe:
--   1. Literal divisor k /= 0 && k /= -1 (floored div cannot overflow Int64).
--   2. Power-of-two remainder pattern: q = x / 2^k => q * 2^k and x - q * 2^k cannot overflow.
--   3. Guarded upper bound: in blocks dominated by the true arm of `ORawCmp Lt i n`
--      (single-predecessor guard), `i < n <= Int64.maxBound`, so `i + 1` cannot overflow.
solDischargeChecks :: Summary -> Fn
solDischargeChecks summary = fn {fnBlocks = map blk (fnBlocks fn)}
  where
    fn = summaryFn summary
    defs = instructionDefs summary
    flow = summaryFlow summary
    doms = dominators flow
    inc = edgeCounts flow
    rawLit v = case M.lookup v defs of Just (OConstRaw64 k) -> Just k; _ -> Nothing
    safeDiv d = d /= 0 && d /= (-1)
    isPow2 :: Int64 -> Bool
    isPow2 d = d > 0 && (d .&. (d - 1)) == 0
    pow2Quot v = case M.lookup v defs of
      Just (OSolArith Div x b) | Just d <- rawLit b, isPow2 d -> Just (x, d)
      Just (OSolArithU Div x b) | Just d <- rawLit b, isPow2 d -> Just (x, d)
      _ -> Nothing
    pow2Prod v = case M.lookup v defs of
      Just (OSolArith Mul l r) -> matchP l r
      Just (OSolArithU Mul l r) -> matchP l r
      _ -> Nothing
      where
        matchP l r = case (pow2Quot l, rawLit r, pow2Quot r, rawLit l) of
          (Just (x, d), Just d', _, _) | d == d' -> Just x
          (_, _, Just (x, d), Just d') | d == d' -> Just x
          _ -> Nothing
    -- Map block -> set of VIds proven strictly less than Int64.maxBound on entry
    guardLtBlocks :: M.Map BId (S.Set VId)
    guardLtBlocks = M.fromListWith S.union
      [ (tBid, S.singleton a)
      | b <- fnBlocks fn
      , TCondBr p tBid _ _ _ <- [bTerm b]
      , M.lookup tBid inc == Just 1
      , Just (ORawCmp Lt a _) <- [M.lookup p defs] ]
    ltMaxIn bid =
      S.unions [M.findWithDefault S.empty d guardLtBlocks | d <- S.toList (M.findWithDefault S.empty bid doms)]
    blk b =
      let bounded = ltMaxIn (bId b)
          instr i = case i of
            Instr d@(Just _) (OSolArith Div x y) | Just k <- rawLit y, safeDiv k ->
              Instr d (OSolArithU Div x y)
            Instr d@(Just (v, _)) (OSolArith Mul l r) | Just _ <- pow2Prod v ->
              Instr d (OSolArithU Mul l r)
            Instr d@(Just _) (OSolArith Sub x p) | Just x' <- pow2Prod p, x' == x ->
              Instr d (OSolArithU Sub x p)
            Instr d@(Just _) (OSolArith Add x y)
              | (S.member x bounded && rawLit y == Just 1) || (S.member y bounded && rawLit x == Just 1) ->
                  Instr d (OSolArithU Add x y)
            _ -> i
       in b {bInstrs = map instr (bInstrs b)}
