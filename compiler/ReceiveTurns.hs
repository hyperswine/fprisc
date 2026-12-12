{-# LANGUAGE LambdaCase #-}

-- Plan boundaries in the checked native link pipeline. The region emitter
-- constructs the loop and receive helpers from these decisions. The receive
-- trampoline returns either the next continuation or the original result.
--
-- Stage 2 of docs/2026-10-23-COST-SIZED-REGIONS.md (docs/2026-10-24-REGIONS-STAGE2.md)
-- widens what becomes a turn:
--   * a self tail call is a boundary too: a tail-recursive SCC that never
--     receives gets the same trampoline when its iteration allocates (the
--     cost pass's word on every primitive it calls; an unknown callee is
--     assumed to) and every live parameter is of bounded size, so the copy
--     out of the arguments cannot grow with the loop;
--   * a live parameter that is loop-invariant (every call in the SCC passes
--     the caller's own parameter in that slot) or function-typed needs no
--     value evidence: it is copied as it is, and a Vector in it, or anywhere
--     in the state, is MOVED by the runtime when this actor's base pool owns
--     it (vec_movable_here) and copied otherwise;
--   * the notes say which rule placed each boundary; --cost prints them.
module ReceiveTurns
  (Rewrite,receiveTurns,rewriteNotes,rewriteGenerated,
   Generated,GeneratedKind(..),generatedKind,generatedSource,generatedParameters,
   generatedState,generatedSourceInterface,Group,groupMembers,groupPure,groupLooped,groupBoundaries,
   groupInvariants,groupLive,rewriteGroups,rewriteCallTargets,rewriteInput,validateSource,publish,rebase,rewriteMembers) where

import Data.List (intercalate, isInfixOf)
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Reachability (reachableFrom)
import Core.Syntax
import Core.Region.Interface
import qualified Core.VectorRead as VectorRead
import qualified Core.Region.Types as Region
import qualified Core.Region.CallSites as Sites
import Type.Syntax (Type (..))
import Control.Monad (unless,forM_)
import qualified Core.Region.Analysis as Analysis
import Cost (primAllocates, allocGrows, CostEq)

data GeneratedKind=LoopInner | LoopCycle | ReceiveThunk | ReceiveJoin deriving (Eq,Show)
data Generated=Generated
  { generatedKind :: GeneratedKind,generatedSource :: Name,generatedParameters :: [Name],
    generatedState :: [Name],generatedSourceInterface :: Maybe Interface } deriving Show
data Group=Group
  { groupMembers :: [Name],groupPure :: Bool,groupBoundaries :: S.Set Name,
    groupInvariants :: S.Set (Name,Int),groupLive :: M.Map Name (S.Set Name),
    -- the loop form: a direct tail loop that tests the allocation clock at
    -- its boundaries and cycles its region once a slab has filled. Pure
    -- loops always; receive loops too, except in a QOS process image (its
    -- plane memory reclaims per turn through the $receiveLoop trampoline)
    groupLooped :: Bool } deriving Show
-- the planner's input, the members of its groups, the image, the shared
-- names, and the globals an earlier form of the input named (rebase)
data Authority=Authority Prog (S.Set Name) Prog (S.Set Name) (S.Set Name)
data Rewrite=Rewrite [String] (M.Map Name Generated) [Group] (M.Map Name (S.Set Name)) Authority

rewriteNotes :: Rewrite -> [String]
rewriteNotes (Rewrite ns _ _ _ _)=ns

rewriteGenerated :: Rewrite -> M.Map Name Generated
rewriteGenerated (Rewrite _ gs _ _ _)=gs

rewriteGroups :: Rewrite -> [Group]
rewriteGroups (Rewrite _ _ gs _ _)=gs

rewriteCallTargets :: Rewrite -> M.Map Name (S.Set Name)
rewriteCallTargets (Rewrite _ _ _ ts _)=ts

rewriteInput :: Rewrite -> Prog
rewriteInput (Rewrite _ _ _ _ (Authority p _ _ _ _))=p

-- Count the pending regions that actually reached emission, including sites
-- in specialised helpers and sites retained by intervening checked stages.
publish :: Rewrite -> Prog -> Either String Rewrite
publish (Rewrite notes generated groups targets authority@(Authority before _ _ _ _)) after=do
  let facts=M.mapWithKey (\name g->g {generatedParameters=maybe (generatedParameters g) fst (M.lookup name after)}) generated
      callNotes=["call-regions: "++name++": "++show count++" call(s) under a pending region"
        | (name,(ps,body))<-M.toAscList after, "$callPend" `notElem` ps,
          let count=length (filter (=="$callPend") (freeVars body)),count>0]
      result=Rewrite (notes++callNotes) facts groups targets authority
  verifyRewrite before after result
  pure result

-- Every function of a planned group: the functions a later checked stage
-- must leave with their parameters and their calls in result position.
rewriteMembers :: Rewrite -> S.Set Name
rewriteMembers r=S.fromList (concatMap groupMembers (rewriteGroups r))

-- Carry a plan over to the program a later checked stage made of its input.
-- Recheck group proofs if their source functions changed.
rebase :: Rewrite -> Prog -> Either String Rewrite
rebase rewrite@(Rewrite notes generated groups targets (Authority before membership context shared earlier)) input=do
  let members=rewriteMembers rewrite
      -- a planned body may name a function the later stage no longer calls
      -- by that name (a call that now goes to a private twin)
      known=earlier<>programReferences before
  -- The proofs are about the groups' own functions. A stage that left every
  -- one of them as it was (and removed nothing: publish checks the names)
  -- left the proofs standing.
  unless (M.restrictKeys input members==M.restrictKeys before members) (validateSource rewrite input)
  -- unverified here: the typed region program publishes the program
  pure (Rewrite notes generated groups targets (Authority input membership context shared known))

-- Helper-body passes may simplify a logical source graph, but cannot use the
-- old region contract after making a dead slot live, weakening invariance,
-- adding an unmanaged cycle, or invalidating a non-returning result proof.
validateSource :: Rewrite -> Prog -> Either String ()
validateSource (Rewrite _ _ groups _ (Authority before membership context shared _)) current=do
  let bad why=Left ("typed region proof: "++why)
      liveNow=Analysis.liveParameters membership current
      currentGraph = M.map definitionReferences current
      (receiving,managed) = regionEffects (effectCallers currentGraph)
        (M.union currentGraph (M.map definitionReferences context)) shared
  forM_ groups $ \g->do
    let members=S.fromList (groupMembers g)
        invariantsNow=Analysis.invariantParameters current (groupMembers g)
        rest=members S.\\ groupBoundaries g
        cycles p=[() | CyclicSCC _<-stronglyConnComp
          [(n,n,S.toList (definitionReferences (p M.! n) `S.intersection` rest)) | n<-S.toList rest]]
    unless (all (`M.member` current) (groupMembers g)) (bad "source group lost a definition")
    unless (S.null (members `S.intersection` managed)) (bad "source group acquired explicit region management")
    unless (not (groupPure g) || S.null (members `S.intersection` receiving)) (bad "pure loop acquired a receive effect")
    unless (not (null (cycles before)) || null (cycles current)) (bad "a control cycle bypasses the boundary set")
    unless (groupInvariants g `S.isSubsetOf` invariantsNow) (bad "loop-invariant argument proof changed")
    unless (not (Analysis.nonReturning before members) || Analysis.nonReturning current members)
      (bad "non-returning result proof changed")
    forM_ (S.toList (groupBoundaries g)) $ \n->do
      let oldPs=fst (before M.! n);newPs=fst (current M.! n)
          oldLive=S.fromList [i | (i,p)<-zip [0::Int ..] oldPs,p `S.member` (groupLive g M.! n)]
          newLive=S.fromList [i | (i,p)<-zip [0::Int ..] newPs,p `S.member` (liveNow M.! n)]
      unless (length oldPs==length newPs && newLive `S.isSubsetOf` oldLive) (bad ("dead argument became observable at "++n))

receiveTurns :: Bool -> Bool -> Bool -> Bool -> Maybe String -> M.Map Name (CostEq,CostEq) -> M.Map Name Interface
             -> Region.ValueModel -> Sites.CallSites -> Prog -> S.Set Name -> Prog -> Either String Rewrite
receiveTurns rawFloats loopRegions callRegionsOn receiveLoops persistentLoop contextEqs interfaces model sites context joins prog = do
  unless (M.keysSet prog `S.isSubsetOf` M.keysSet interfaces) (Left "region planner: missing checked interface")
  let env = buildPlanEnv rawFloats loopRegions callRegionsOn receiveLoops persistentLoop contextEqs interfaces model sites context joins prog
      recGroups = [ns | CyclicSCC ns <- peComponents env]
      receiveGroups = [ns | ns <- recGroups, any (`S.member` peReceivers env) ns]
      -- a pure tail-recursive group is a boundary when its iteration allocates
      -- (rule 2 of the proposal: the arguments are the state, the rest scratch)
      pureGroups = [ns | ns <- recGroups, not (any (`S.member` peReceivers env) ns), any (\n -> fst (functionAllocation env (peQuiet env) (S.fromList ns) n)) ns]
      groups = receiveGroups ++ pureGroups
      pureSet = S.fromList (map S.fromList pureGroups)
      isPure ns = S.member (S.fromList ns) pureSet
      membership = M.fromList [(n, S.fromList ns) | ns <- groups, n <- ns]
      -- Least fixed point: a parameter only forwarded into another dead slot
      -- need not cross the boundary. All argument expressions still execute;
      -- only a read of an already-bound local is effect-free to discard.
      live = Analysis.liveParameters (M.keysSet membership) prog
      results = [admitGroup env membership live (isPure ns) ns | ns <- groups]
      notes = [formatGroupNote env membership live (isPure ns) (ns, r) | (ns, r) <- zip groups results]
      -- the loops that got a region: a call into one needs no call region
      loopEntries = S.fromList (concat [ns | (ns, Right _) <- zip groups results, isPure ns, loopRegions])
      generated = M.fromList (concat [describeGroup env live (isPure ns) ns | (ns, Right _) <- zip groups results, loopRegions || not (isPure ns)])
      -- The last field: a receive loop in the loop form
      -- (docs/archive/2026-10-26-RECEIVE-TURNS-PER-SLAB.md): its region opens at
      -- entry, and a turn's scratch and the messages it received die when the
      -- region cycles, once a slab has filled
      selectedGroups =
        [ Group ns (isPure ns) (groupEntries env (isPure ns) ns) (Analysis.invariantParameters prog ns) (M.restrictKeys live (S.fromList ns)) (isPure ns || receiveLoops)
        | (ns, Right _) <- zip groups results, loopRegions || not (isPure ns)
        ]
      callTargets = planCallTargets env loopEntries
  pure (Rewrite notes generated selectedGroups callTargets (Authority prog (M.keysSet membership) context (peShared env) S.empty))

-- Helpers

-- Query the callers of any seeded effect, including through shared entries
-- whose implementations live in another artifact.
type ReferenceGraph = M.Map Name (S.Set Name)

data PlanEnv = PlanEnv
  { peRawFloats :: Bool,
    peLoopRegions :: Bool,
    peCallRegionsOn :: Bool,
    peReceiveLoops :: Bool,
    pePersistentLoop :: Maybe String,
    peContextEqs :: M.Map Name (CostEq, CostEq),
    peInterfaces :: M.Map Name Interface,
    peModel :: Region.ValueModel,
    peSites :: Sites.CallSites,
    peContext :: Prog,
    peJoins :: S.Set Name,
    peProg :: Prog,
    peTypeProperties :: M.Map Type (Bool, Bool),
    peLocalGraphRefs :: ReferenceGraph,
    peContextGraph :: ReferenceGraph,
    peShared :: S.Set Name,
    peReceivers :: S.Set Name,
    peManaged :: S.Set Name,
    peComponents :: [SCC Name],
    peSccIx :: M.Map Name Int,
    peQuiet :: S.Set Name
  }

buildPlanEnv ::
  Bool -> Bool -> Bool -> Bool -> Maybe String ->
  M.Map Name (CostEq, CostEq) -> M.Map Name Interface ->
  Region.ValueModel -> Sites.CallSites -> Prog -> S.Set Name -> Prog -> PlanEnv
buildPlanEnv rawFloats loopRegions callRegionsOn receiveLoops persistentLoop contextEqs interfaces model sites context joins prog = env
  where
    -- Region.copyable/bounded walk nominal declarations afresh on every
    -- call, and the boundary checks ask about the same few interface types
    -- thousands of times: answer each interface type once (the pair's
    -- components stay lazy, so an unasked property is never computed)
    typeProperties = M.fromList
      [ (t, (Region.bounded model t, Region.copyable model t))
      | signature <- M.elems interfaces, t <- interfaceResult signature : interfaceArguments signature
      ]
    localGraphRefs = M.map definitionReferences prog
    contextGraph = M.map definitionReferences context
    localCallers = effectCallers localGraphRefs
    shared = M.keysSet interfaces
    (receivers, managed) = regionEffects localCallers contextGraph shared
    components = stronglyConnComp [(n, n, S.toList refsN) | (n, refsN) <- M.toList localGraphRefs]
    sccIx = M.fromList [(n, i) | (i, c) <- zip [0 :: Int ..] components, n <- flat c]
      where flat (AcyclicSCC n) = [n]; flat (CyclicSCC ns) = ns
    -- The functions of this program that never allocate, whatever they are
    -- given: no allocation of their own, and every function they name is one
    -- of them. A call to one is not unknown code, so a loop whose iteration
    -- only calls such functions (a helper that reads and stores into a flat
    -- vector, an inner loop over one) is not a boundary. Found downwards:
    -- assume every function with parameters is one, drop those with an
    -- allocation of their own under that assumption, then everything that
    -- names a dropped one.
    quiet = candidates S.\\ localCallers noisy
      where
        candidates = S.fromList [n | (n, (ps, _)) <- M.toList prog, not (null ps)] S.\\ (receivers `S.union` managed)
        noisy = S.fromList [n | n <- S.toList candidates, snd (functionAllocation env candidates S.empty n) || appliesValue prog n]
          `S.union` (M.keysSet prog `S.intersection` (receivers `S.union` managed))
    env = PlanEnv
      { peRawFloats = rawFloats,
        peLoopRegions = loopRegions,
        peCallRegionsOn = callRegionsOn,
        peReceiveLoops = receiveLoops,
        pePersistentLoop = persistentLoop,
        peContextEqs = contextEqs,
        peInterfaces = interfaces,
        peModel = model,
        peSites = sites,
        peContext = context,
        peJoins = joins,
        peProg = prog,
        peTypeProperties = typeProperties,
        peLocalGraphRefs = localGraphRefs,
        peContextGraph = contextGraph,
        peShared = shared,
        peReceivers = receivers,
        peManaged = managed,
        peComponents = components,
        peSccIx = sccIx,
        peQuiet = quiet
      }

boundedType :: PlanEnv -> Type -> Bool
boundedType env t = maybe (Region.bounded (peModel env) t) fst (M.lookup t (peTypeProperties env))

copyableType :: PlanEnv -> Type -> Bool
copyableType env t = maybe (Region.copyable (peModel env) t) snd (M.lookup t (peTypeProperties env))

copyOutType :: PlanEnv -> Type -> Bool
copyOutType env t = copyableType env t || Region.copyableWithFunctions (peModel env) t

-- FPR_PERSISTENT_LOOP: unset = every pure loop ("*"), or one function by name
copyOut :: PlanEnv -> Name -> Bool
copyOut env n = case pePersistentLoop env of
  Just "*" -> True
  Just m -> m == n
  Nothing -> False

keptParams :: Prog -> M.Map Name (S.Set Name) -> Name -> [Name]
keptParams prog live n = filter (`S.member` (live M.! n)) (fst (prog M.! n))

effectCallers :: ReferenceGraph -> S.Set Name -> S.Set Name
effectCallers graph = reachableFrom successors S.empty . S.toList
  where
    callers = M.fromListWith (++) [(callee,[caller]) | (caller,deps)<-M.toList graph, callee<-S.toList deps]
    successors name = M.findWithDefault [] name callers

regionEffects :: (S.Set Name -> S.Set Name) -> ReferenceGraph -> S.Set Name -> (S.Set Name,S.Set Name)
regionEffects local context shared = (effect receiveNames,effect managedNames)
  where
    contextual = effectCallers context
    effect names = let seeds=S.fromList names in local (seeds <> (contextual seeds `S.intersection` shared))
    receiveNames = ["receive","receiveFrom","receiveRes","receiveNow","receiveFromRes","receiveFromNow","receiveUntil","receiveFromUntil"]
    managedNames = ["Sys.poolReset","Sys.arena","Sys.loop","Sys.loopWith","$receiveLoop","$loopLeave"]

-- does n apply a value it holds (a parameter, a local, an expression's
-- result)? What such a value does when applied is not known here.
appliesValue :: Prog -> Name -> Bool
appliesValue prog n = let (ps, b) = prog M.! n in go (S.fromList ps) b
  where
    go bound e = case spineOf e of
      (h, as@(_ : _)) -> (case h of CVar g -> S.member g bound; _ -> True) || any (go bound) as
      _ -> case e of
        CLet x a b' -> go bound a || go (S.insert x bound) b'
        CIf c t f -> go bound c || go bound t || go bound f
        CLam xs b' -> go (bound `S.union` S.fromList xs) b'
        CMk _ _ fs -> any (go bound) fs
        CTagEq _ _ x -> go bound x
        CProj _ x -> go bound x
        _ -> False

-- (does an iteration of n allocate scratch, does any path of n allocate),
-- with the calls to `still` taken as allocating nothing.
--
-- What counts as scratch in an iteration: on a path that ends
-- in a call into the group, every allocation except the constructors
-- handed to that call as its arguments (they are the next state: copied
-- out by the turn, or unboxed by the field workers when the loop stays a
-- jump; counting them made every `loop n (a + n, b + 1)` a turn) and
-- everything on an exit path (allocated once, not per iteration).
-- Constructors with fields, closures and the primitives the cost pass
-- says allocate count; a call to a global outside the group that is not
-- a primitive is assumed to allocate.
functionAllocation :: PlanEnv -> S.Set Name -> S.Set Name -> Name -> (Bool, Bool)
functionAllocation env still group n = let (ps, b) = peProg env M.! n in (iterAlloc (S.fromList ps) b, rawAlloc (S.fromList ps) b)
  where
    prog = peProg env
    interfaces = peInterfaces env
    rawFloats = peRawFloats env
    -- A vector read allocates only for a Vector of records or tuples (a
    -- row is built); Int, float and boxed elements come back as the
    -- word itself (runtime/vec.c row_at/get_cell). The vector's type is
    -- its parameter's checked interface type, through let aliases; any
    -- other read keeps the unknown-code rule and counts as allocating.
    -- A loop region around a loop that never allocates is only
    -- overhead (tests/bench/vecread.fpr, 10%).
    binders e = case e of
      CLet x a b' -> (x, case a of CVar y -> Just y; _ -> Nothing) : binders a ++ binders b'
      CLam xs b' -> [(x, Nothing) | x <- xs] ++ binders b'
      CIf c t f -> binders c ++ binders t ++ binders f
      CApp a b' -> binders a ++ binders b'
      CMk _ _ fs -> concatMap binders fs
      CTagEq _ _ x -> binders x
      CProj _ x -> binders x
      _ -> []
    vectorTypes =
      let (ps, b) = prog M.! n
          bs = [(p, Nothing) | p <- ps] ++ binders b
          -- names bound exactly once (parameters included), so an alias means
          -- the same value wherever it is read; a rebound name is never typed
          once = M.keysSet (M.filter (== (1 :: Int)) (M.fromListWith (+) [(x, 1) | (x, _) <- bs]))
          aliasOf = M.fromList [(x, y) | (x, Just y) <- bs, S.member x once]
          params = case M.lookup n interfaces of
            Just signature | length (interfaceArguments signature) == length ps ->
              M.fromList [(p, t) | (p, t) <- zip ps (interfaceArguments signature), S.member p once]
            _ -> M.empty
          resolve depth x
            | depth > length bs = Nothing
            | Just t <- M.lookup x params = Just t
            | Just y <- M.lookup x aliasOf = resolve (depth + 1) y
            | otherwise = Nothing
       in M.fromList [(x, t) | (x, _) <- bs, Just t <- [resolve 0 x]]
    flatVector h = case M.lookup h vectorTypes of
      Just (TAp (TC "VectorLin") t) -> flatElement t
      _ -> False
    flatElement t = case t of
      TC c -> c `elem` ["Int","Bool","Unit","I64","Word","F64","F32","I32","String"]
      TAp _ _ -> not (isRow t)
      _ -> False
    isRow t = case spineT t of (TC c, _) -> c `notElem` ["List","VectorLin","Result","Option","Map","SortedMap"]; _ -> True
    spineT = goT [] where goT as (TAp g a) = goT (a:as) g; goT as h = (h,as)
    vectorRead g as = case (g, as) of
      ("$vec.len", [_]) -> Just False
      (_, [_, CVar h]) | g `elem` ["$vec.at","$vec.get"], flatVector h -> Just False
      -- a read named for an Int or float element is of a flat column by its type
      (_, [_, _]) | VectorRead.peekElement g /= VectorRead.AnyElement -> Just False
      -- an in-place store into a flat column writes one word (vec.c h_set)
      (_, [_, _, CVar h]) | g `elem` ["Vector.Lin.set","Vector.Lin.put"], M.notMember g prog, flatVector h -> Just False
      -- a store named for an Int or float element is into a flat column by its type
      (_, [_, _, _]) | Just (_, element) <- VectorRead.storeElement g, element /= VectorRead.AnyElement -> Just False
      -- Where a float is its bits in the word, float arithmetic, comparison
      -- and conversion compute a word and allocate nothing. (On a 32-bit
      -- word a float is a boxed leaf, and the unknown-code rule stays.)
      (_, [_, _]) | rawFloats, S.member g floatBinaryNames, M.notMember g prog -> Just False
      (_, [_]) | rawFloats, S.member g floatUnaryNames, M.notMember g prog -> Just False
      -- bit operations and the runtime's two hashes compute a word (bits.c, vec.c)
      (_, [_, _]) | S.member g wordBinaryNames, M.notMember g prog -> Just False
      (_, [_]) | g == "intHash" || g == "strHash", M.notMember g prog -> Just False
      -- a float literal is its bits
      ("f64frombits", [_, _]) | rawFloats, M.notMember g prog -> Just False
      ("f32frombits", [_]) | rawFloats, M.notMember g prog -> Just False
      _ -> Nothing
    groupCall bound e = case spineOf e of
      (CVar g, as) | not (S.member g bound), S.member g group, not (null as) -> Just as
      _ -> Nothing
    reach bound e = case groupCall bound e of
      Just _ -> True
      Nothing -> case e of
        CLet x a b' -> reach bound a || reach (S.insert x bound) b'
        CIf c t f -> reach bound c || reach bound t || reach bound f
        CApp a b' -> reach bound a || reach bound b'
        CLam xs b' -> reach (bound `S.union` S.fromList xs) b'
        CMk _ _ fs -> any (reach bound) fs
        CTagEq _ _ x -> reach bound x
        CProj _ x -> reach bound x
        _ -> False
    usedOnlyAsResult x e = case e of
      CVar y -> y == x
      CLet y a b'
        | y == x -> x `notElem` freeVars a
        | a == CVar x -> x `notElem` freeVars b' && usedOnlyAsResult y b'
        | otherwise -> x `notElem` freeVars a && usedOnlyAsResult x b'
      CIf c t f -> x `notElem` freeVars c && usedOnlyAsResult x t && usedOnlyAsResult x f
      _ -> False
    usedOnlyAsGroupArg bound x e
      | x `notElem` freeVars e = True
      | Just as <- groupCall bound e =
          all (\a -> a == CVar x || x `notElem` freeVars a) as
      | otherwise = case e of
          CLet y a b'
            | y == x -> x `notElem` freeVars a
            | a == CVar x -> usedOnlyAsGroupArg (S.insert y bound) x b' && usedOnlyAsGroupArg (S.insert y bound) y b'
            | otherwise -> x `notElem` freeVars a && usedOnlyAsGroupArg (S.insert y bound) x b'
          CIf c t f -> x `notElem` freeVars c && usedOnlyAsGroupArg bound x t && usedOnlyAsGroupArg bound x f
          _ -> False
    iterAlloc bound e = case groupCall bound e of
      Just as -> any (argAlloc bound) as
      Nothing -> case e of
        CLet x a b' ->
          let bound' = S.insert x bound
              asArg = usedOnlyAsGroupArg bound' x b'
           in (reach bound a && iterAlloc bound a)
                || (reach bound' b' && ((if asArg then argAlloc bound a else rawAlloc bound a) || iterAlloc bound' b'))
        CIf c t f -> ((reach bound t || reach bound f) && rawAlloc bound c)
                     || (reach bound t && iterAlloc bound t)
                     || (reach bound f && iterAlloc bound f)
        _ -> reach bound e && rawAlloc bound e
    -- an argument of the recursive call: its constructors are the state
    argAlloc bound e = case e of
      CMk _ _ fs -> any (argAlloc bound) fs
      CLet x a b' ->
        let bound' = S.insert x bound
            asRes = usedOnlyAsResult x b'
         in (if asRes then argAlloc bound a else rawAlloc bound a) || argAlloc bound' b'
      CIf c t f -> rawAlloc bound c || argAlloc bound t || argAlloc bound f
      _ -> rawAlloc bound e
    rawAlloc bound e = case spineOf e of
      (CVar g, as) | not (S.member g bound), not (null as) ->
        if S.member g group then any (argAlloc bound) as
        else if S.member g still && fmap (length . fst) (M.lookup g prog) == Just (length as) then any (rawAlloc bound) as
        else case maybe (primAllocates g (length as)) Just (vectorRead g as) of
          Just False -> any (rawAlloc bound) as
          Just True -> True
          Nothing -> True -- unknown code: assumed to allocate
      _ -> case e of
        CLet x a b' -> rawAlloc bound a || rawAlloc (S.insert x bound) b'
        CIf c t f -> rawAlloc bound c || rawAlloc bound t || rawAlloc bound f
        CApp a b' -> rawAlloc bound a || rawAlloc bound b'
        CLam _ _ -> True
        CMk _ _ fs -> not (null fs) || any (rawAlloc bound) fs
        CTagEq _ _ x -> rawAlloc bound x
        CProj _ x -> rawAlloc bound x
        _ -> False

-- A pure group needs a back-edge test only where every cycle passes: its
-- members called from outside the group (in this program or, by source
-- name, the whole program), then as few more as break every remaining
-- cycle of the group's own call graph.  The other members keep their
-- small bodies, so the inliner can still merge a mutual pair (vecread's
-- sumAt/sumAt1) into one loop.  A member another unit calls that is not a
-- boundary is reached through its original definition, which this pass
-- leaves in place: correct, without the region.
pureBoundaries :: PlanEnv -> [Name] -> S.Set Name
pureBoundaries env ns = complete (S.fromList [n | n <- ns, calledFromOutside n] S.\\ peJoins env)
  where
    group = S.fromList ns
    localGraph = M.fromList [(n, S.toList ((peLocalGraphRefs env M.! n) `S.intersection` group)) | n <- ns]
    calledFromOutside n =
      or [S.member n refsG | (g, refsG) <- M.toList (peLocalGraphRefs env), S.notMember g group]
        || (S.member n (peShared env) && or [S.member n refsG | (g, refsG) <- M.toList (peContextGraph env), S.notMember g group, S.member g (peShared env)])
    complete bs =
      let rest = [n | n <- ns, S.notMember n bs]
          cyclic = [c | CyclicSCC c <- stronglyConnComp [(n, n, filter (`S.notMember` bs) (localGraph M.! n)) | n <- rest]]
       in case cyclic of
            [] -> if S.null bs then S.fromList (take 1 ns) else bs
            (c@(c0 : _) : _) -> complete (S.insert (pickOf c0 c) bs)
            ([] : _) -> bs
    pickOf fallback c = case [n | n <- c, S.notMember n (peJoins env)] of (n : _) -> n; [] -> fallback

-- Only entries that can receive BEFORE another source function in the
-- SCC start a new turn. Other helpers, like generated joins, run inside
-- the current turn: their temporary payloads are not persistent state.
-- Follow private joins here because a clause fallback can contain the
-- receive belonging to its source function.
groupEntries :: PlanEnv -> Bool -> [Name] -> S.Set Name
groupEntries env isPure ns
  | isPure = pureBoundaries env ns
  | otherwise = close seeds S.\\ peJoins env
  where
    group = S.fromList ns
    graph = peLocalGraphRefs env
    seeds = S.fromList [n | n <- ns, not (S.null ((graph M.! n) `S.intersection` (peReceivers env S.\\ group)))]
    close known =
      let next = known `S.union` S.fromList
            [n | n <- ns, not (S.null ((graph M.! n) `S.intersection` peJoins env `S.intersection` known))]
       in if next == known then known else close next

admitGroup :: PlanEnv -> M.Map Name (S.Set Name) -> M.Map Name (S.Set Name) -> Bool -> [Name] -> Either String ()
admitGroup env membership live isPure ns
  | any (\n -> maybe False builderRegionEntry (M.lookup n (peInterfaces env))) ns = Left "private list builder state cannot cross a region boundary; unchanged"
  | any (`S.member` peManaged env) ns = Left "explicit region management; unchanged"
  -- A TRMC map's entry keeps everything it builds: copy-out would only
  -- decline at run time, and its region wrapper hides the entry from the
  -- consuming-reuse planner (Reuse.hs startPlan). Bounded state still
  -- takes its ordinary loop region.
  | isPure, any callsTrmc ns, not (null (concatMap (typedProblemsWith env membership live (const (boundedType env)) True invariant) (S.toList boundaries))) =
      Left "a TRMC builder's entry: copy-out would not free its state; unchanged"
  | S.null boundaries = Left "no checked receive entry; unchanged"
  | not (null problems) = Left ((if isPure then "state is unbounded, polymorphic or lacks type evidence; unchanged ("
                                 else "state/result is mutable, functional, polymorphic or lacks type evidence; unchanged (") ++ intercalate "; " problems ++ ")"
                                 ++ (if S.null invariant then "" else "; invariant: " ++ unwords [n ++ "#" ++ show (i + 1) | (n, i) <- S.toList invariant]))
  | any (\n -> length (fst (prog M.! n)) > 64) ns = Left "requires at most 64 parameters after arity spilling; unchanged"
  | looped && any (\n -> length (fst (prog M.! n)) + 2 > 64) ns = Left "loop control cells exceed the physical argument convention; unchanged"
  | otherwise = forM_ ns $ \n -> let (ps, body) = prog M.! n in checkTail (S.fromList ps) body
  where
    prog = peProg env
    looped = isPure || peReceiveLoops env
    group = S.fromList ns
    boundaries = groupEntries env isPure ns
    -- loop-invariant parameter slots of a group: (function, index) classes
    -- joined by every call inside the group that passes a caller's own
    -- parameter; a class any call feeds with anything else is variable.
    invariant = Analysis.invariantParameters prog ns
    problems = concatMap (typedProblems env membership live isPure invariant) (S.toList boundaries)
    callsTrmc n = any (\v -> take 13 v == "$worker.trmc.") (freeVars (snd (prog M.! n)))
    mentions bound e = not . S.null $ (S.fromList (freeVars e) S.\\ bound) `S.intersection` group
    checkTail bound = \case
      CLet x a b | not (mentions bound a) -> checkTail (S.insert x bound) b
      CIf c t f | not (mentions bound c) -> checkTail bound t >> checkTail bound f
      e | (CVar n, args) <- spineOf e, n `S.member` group, n `S.notMember` bound,
          length args == length (fst (prog M.! n)), not (any (mentions bound) args) -> Right ()
        | not (mentions bound e) -> Right ()
        | otherwise -> Left "non-tail, partial or escaping recursive call; unchanged"

-- Only live, closed first-order values cross a turn. Unknown captures
-- still cannot smuggle a Vector into state; generated joins stay inside
-- the current scratch arena. Nominal declarations are checked deeply.
-- pure: a self-tail-call boundary wants BOUNDED live parameters (the
-- copy out of the arguments must not grow with the loop); a receive
-- loop takes any value type.  An invariant or function-typed parameter
-- needs no evidence: it is copied as it is, Vectors moved by the runtime.
typedProblems :: PlanEnv -> M.Map Name (S.Set Name) -> M.Map Name (S.Set Name) -> Bool -> S.Set (Name, Int) -> Name -> [String]
typedProblems env membership live isPure =
  typedProblemsWith env membership live (\n -> if not isPure then copyableType env else if copyOut env n then copyOutType env else boundedType env) isPure

typedProblemsWith ::
  PlanEnv ->
  M.Map Name (S.Set Name) ->
  M.Map Name (S.Set Name) ->
  (Name -> Type -> Bool) ->
  Bool ->
  S.Set (Name, Int) ->
  Name ->
  [String]
typedProblemsWith env membership live okFor isPure invariant n = case M.lookup n (peInterfaces env) of
  Just signature ->
    let prog = peProg env
        ps = fst (prog M.! n)
        as = interfaceArguments signature; r = interfaceResult signature
        -- A copy-out loop may copy variable-size immutable state.
        -- All other admission, effect and liveness checks still apply.
        ok = okFor n
        handedBack = case r of
          TV x -> or [case a of TV y -> x == y; _ -> False | (i, a) <- zip [0..] as, S.member (n, i) invariant]
          _ -> False
        -- Check EVERY member, including untyped private joins: a source body
        -- ending at a join is not proof that the join itself cannot return.
        nonReturning = Analysis.nonReturning prog (M.findWithDefault S.empty n membership)
     in if length as /= length ps then [n ++ ": parameter arity lacks type evidence"] else
          [n ++ ": live parameter " ++ show i ++ " has " ++ show a
            | (i, p, a) <- zip3 [1 :: Int ..] ps as, p `elem` keptParams prog live n, not (ok a),
              S.notMember (n, i - 1) invariant, not (isFn a)]
          ++ [n ++ ": result has " ++ show r | not (copyableType env r || (isPure && copyOut env n && copyOutType env r) || nonReturning || handedBack)]
  Nothing -> [n ++ ": no checked physical interface"]
  where
    isFn (TFn _ _) = True
    isFn _ = False

-- a declined pure group is noise in a --cost report (every list helper in
-- the closure is one): those lines carry a "(declined)" tag the driver
-- prints only under FPR_RECEIVE_NOTES, with a count under --cost
formatGroupNote :: PlanEnv -> M.Map Name (S.Set Name) -> M.Map Name (S.Set Name) -> Bool -> ([Name], Either String ()) -> String
formatGroupNote env membership live isPure (ns, r) =
  (if isPure then (if isLeft r then "turn-regions (declined): " else if peLoopRegions env then "turn-regions: " else "turn-regions (candidate): ") else "receive-turns: ")
    ++ unwords ns ++ ": "
    ++ either id (const (if isPure then (if peLoopRegions env then "loop region at the self tail call (opens after a slab, resets per slab)" else "loop region not placed (FPR_NO_LOOP_REGIONS=1)")
                         else if looped then "turn region at the receive (opens at entry, cycles per slab)" else "automatic value-state turn regions")) r
    ++ persistentNote
  where
    looped = isPure || peReceiveLoops env
    isLeft = either (const True) (const False)
    -- the loops admitted only because their state may be copied out: their
    -- live state is unbounded (List, String, a recursive type), which stage 2
    -- declines without copy-out
    persistentNote
      | Right _ <- r, peLoopRegions env, isPure,
        copied@(_ : _) <- [n | n <- S.toList (groupEntries env isPure ns), copyOut env n,
                               not (null (typedProblemsWith env membership live (const (boundedType env)) True (Analysis.invariantParameters (peProg env) ns) n))] =
          "; persistent copy-out for " ++ unwords copied ++ " (copy work depends on live state)"
      | otherwise = ""

describeGroup :: PlanEnv -> M.Map Name (S.Set Name) -> Bool -> [Name] -> [(Name, Generated)]
describeGroup env live isPure ns = concatMap one ns
  where
    prog = peProg env
    looped = isPure || peReceiveLoops env
    boundaries = groupEntries env isPure ns
    invariant = Analysis.invariantParameters prog ns
    one n =
      let ps = fst (prog M.! n)
          kept = keptParams prog live n
          state = [p | (i, p) <- zip [0..] ps, p `elem` kept, S.notMember (n, i) invariant]
          make kind params fields = Generated kind n params fields (M.lookup n (peInterfaces env))
          boundary = n `S.member` boundaries
       in if looped then
            ("$loop.in." ++ n, make LoopInner (ps ++ ["$loop.mark", "$loop.seq"]) state) :
            [("$loop.cycle." ++ n, make LoopCycle (ps ++ ["$loop.mark", "$loop.seq"]) state) | boundary]
          else
            [((if boundary then "$receive.turn." else "$receive.local.") ++ n,
              if boundary then make ReceiveThunk ["$receive.state", "$receive.unit"] kept else make ReceiveJoin ps [])]

-- ---- call regions (rule 3 of the proposal) ----------------------------
-- A saturated call to a function outside the caller's recursive group
-- whose allocation grows with its input or cannot be named (Cost) and
-- whose result is a copyable value gets a pending region: $callPend
-- before the call, $callLeave after.  Nothing happens unless the call
-- uses a slab of the pool it started in; then the allocator opens the
-- region and $callLeave copies the result out.  The copy costs at most
-- the result, once per wrapped call: a call into the caller's own
-- recursive group is never wrapped, so no copy compounds with recursion
-- (the proposal's rule 4); the threshold rule 3 left open is the slab.
-- Not around a call into a loop with a region of its own.
planCallTargets :: PlanEnv -> S.Set Name -> M.Map Name (S.Set Name)
planCallTargets env loopEntries
  | not (peCallRegionsOn env) = M.empty
  | otherwise = M.fromList
      [ (n, targets)
      | (n, body) <- M.toList (peProg env)
      , let targets = S.filter (\g -> g `S.member` callCandidateSet && Sites.mayCopyResult (peSites env) n g && not (sameGroup n g) && not (ownedTwin g)) (definitionReferences body)
      , not (S.null targets)
      ]
  where
    prog = peProg env
    context = peContext env
    callCandidateSet = S.fromList [g | (g, (ps, _)) <- M.toList (prog `M.union` context), costly g (length ps)]
    sameGroup a b = case (M.lookup a (peSccIx env), M.lookup b (peSccIx env)) of (Just x, Just y) -> x == y; _ -> False
    -- A twin that owns a map (Core.Typed.OwnedMaps) writes the map's cells
    -- in place. Those cells may be older than a region around a call of the
    -- twin (the map was bound before the call, or is the caller's own), and
    -- what the call allocates would hang from them when the region drops it:
    -- no call region around a call of a twin.
    ownedTwin name = "$worker.mapown." `isInfixOf` name || "$worker.spine." `isInfixOf` name
    -- an opaque allocation grows when it stands for unverified recursion (a
    -- function of the program) or an unknown argument ("?..."); an
    -- undeclared primitive is a constant (I64 boxing, a string op's result)
    growingOmega nm = M.member nm prog || M.member nm context || take 1 nm == "?"
    -- peContextEqs holds the whole program's equations (computed once,
    -- Compile.hs): a call into another unit is judged by its callee's own
    -- cost, by source name
    costly g arity = case (M.lookup g prog `orElse` M.lookup g context, M.lookup g (peInterfaces env), M.lookup g (peContextEqs env)) of
      (Just (ps, _), Just signature, Just (_, eq))
        | length ps == arity, interfaceArity signature == arity, callableRegionEntry signature ->
            copyableType env (interfaceResult signature) && allocGrows growingOmega eq
              && S.notMember g loopEntries && S.notMember g (peQuiet env)
              -- A callee that may wait for a message may be an actor's loop,
              -- which never returns: its pending region then never ends, every
              -- turn's garbage stays in the region's arena until the actor dies,
              -- and the actor's own gauge (heapUsed) never moves, so its
              -- boundary (Actor.tidy) never fires. One that manages its pool
              -- itself (Sys.poolReset) would reset the pool under the region
              -- and leave the arena. Neither is put under a pending region.
              && S.notMember g (peReceivers env) && S.notMember g (peManaged env)
      _ -> False

-- A region result has one explicit declaration for every generated helper.
-- Scope/physical checks here do not claim that erased helper bodies are typed
-- Core; their checked source interfaces and runtime protocol roles stay distinct.
verifyRewrite :: Prog -> Prog -> Rewrite -> Either String ()
verifyRewrite before after (Rewrite _ generated _ _ (Authority _ _ _ _ earlier))=do
  let bad why=Left ("region rewrite: "++why)
      newNames=M.keysSet generated
  unless (S.null (newNames `S.intersection` M.keysSet before)) (bad "generated helper collides with an input definition")
  unless (M.keysSet after==M.keysSet before<>newNames) (bad "helper declaration/emission mismatch")
  mapM_ (\(n,(ps,_))->unless (Just ps==(fst <$> M.lookup n after)) (bad ("changed physical entry: "++n))) (M.toList before)
  mapM_ (\(n,g)->unless (Just (generatedParameters g)==(fst <$> M.lookup n after))
    (bad ("generated physical interface: "++n))) (M.toList generated)
  mapM_ (\(n,(ps,_))->unless (length ps==S.size (S.fromList ps)
    && (n `M.notMember` generated || length ps<=64))
    (bad ("invalid physical parameters: "++n))) (M.toList after)
  let globals=programReferences
      hooks=S.fromList ["$callPend","$callLeave","$loopLeave","$regionSeq","$regionOpen","$regionMark","$regionRoom","$receiveReady","$regionCycle","$receiveLoop","bor"]
      unknown=globals after S.\\ (globals before<>earlier<>M.keysSet after<>hooks)
  unless (S.null unknown) (bad ("unbound generated references: "++unwords (S.toList unknown)))

orElse :: Maybe a -> Maybe a -> Maybe a
orElse (Just x) _ = Just x
orElse Nothing y = y

-- the float primitives that compute a word where a float is its bits
floatBinaryNames, floatUnaryNames :: S.Set Name
floatBinaryNames = S.fromList [w ++ op | w <- ["F64.","F32."], op <- ["+","-","*","/","<",">","<=",">=","==","!="]]
-- (toInt answers an Option of an exact Int: it may allocate)
floatUnaryNames = S.fromList [w ++ f | w <- ["F64.","F32."], f <- ["sqrt","ofInt"]]
wordBinaryNames :: S.Set Name
wordBinaryNames = S.fromList ["band", "bor", "bxor", "BITSHIFTL", "BITSHIFTR"]
