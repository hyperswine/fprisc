{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE TupleSections #-}
module Core.Opt.Vector (Callbacks, callbacksFor, checkedCallbacks, callbackSource, scalarBodies, vecSpec, vectorPlanner, ColumnKinds, PlanCache, pipelinePlan, specUsesFloat, isGpuPairSum, arithClosure, planCapKinds) where
import Codegen.IR (arityCeiling)
import Control.Monad (guard)
import Control.Monad.State.Strict (lift)
import Control.Monad.Writer.Strict (WriterT, runWriterT, tell)
import Core.LoweringPlan (TE(..),Key(KFact),keyName,substitutePlan)
import Core.Syntax
import Core.Primitives
import Core.Analysis
import qualified Core.Opt.Vector.Site as Site
import Core.Opt.Vector.Site (Site, siteSpine, Atom(Named,Number,Product))
import Core.Opt.Vector.Plan
import Compiler.DataLayout (Kind(..))
import KernelKinds (Bodies, verifyProjected, verifyProjectedComponent, usesPrimitive)
import Core.Opt.ProductParameters (CheckedKinds)
import qualified Control.Monad.State.Lazy as Cache
import qualified Data.Map.Strict as M
import qualified Data.Map.Lazy as ML
import qualified Data.Set as S
import Data.Graph (SCC(..), stronglyConnComp)
import Data.List (foldl', sort)
import Data.Monoid (All(..))
import Data.Maybe (isJust)

-- A linked unit shares one lazy projection per named scalar callback.
-- Keep refused names present: a user definition still shadows a primitive.
data Callbacks = Callbacks
  { callbackSource :: Prog,
    scalarPlans :: M.Map Name (Maybe ([Name],Projected,Bool)),
    scalarBodies :: Bodies }

callbacksFor :: Prog -> Callbacks
callbacksFor prog = callbackCatalog prog (ML.map (projectDefinition prog) prog)

-- Only bodies owned by this checked program may justify a scalar kernel.
-- Keep every declaration in the catalog so a missing body still shadows
-- a primitive. Projection is lazy, including for imported definitions.
checkedCallbacks :: Prog -> M.Map Name (Either String ([Name],TE)) -> Callbacks
checkedCallbacks prog owners = callbackCatalog prog (ML.mapWithKey project prog)
  where
    project name (params,_) = do
      let def@(ps,_) = case M.lookup name owners of
            Just (Right body) -> body
            Just (Left why) -> error ("typed-ir: " ++ name ++ ": " ++ why)
            Nothing -> error ("typed-ir: missing typed kernel callback: " ++ name)
      guard (length params == length ps)
      projectDefinition prog def

callbackCatalog prog plans = Callbacks prog plans (ML.map (fmap body) plans)
  where body (ps,plan,_) = (ps,projectedBody plan)

projectDefinition :: ScalarInput e => Prog -> ([Name],e) -> Maybe ([Name],Projected,Bool)
projectDefinition prog (ps,b) = do
  (plan,safe) <- projectWithSafety prog (S.fromList ps) b
  pure (ps,plan,safe)

-- A bounded, same-element-kind scalar pipeline. Entry arguments are flattened
-- outermost-first, just like source evaluation; stages execute innermost-first.
-- Captures and seed must already be values, so let nesting cannot move effects.
pipelinePlan :: Site e => CheckedKinds -> Callbacks -> (String -> Bool) -> e -> Maybe (SpecPlan,[e])
pipelinePlan checked callbacks@(Callbacks prog _ _) local expr = do
  (stages,args,kinds,acc,vector) <- collect True 0 expr
  -- Start with genuinely mixed, filtering pipelines. Keep map-only chains
  -- (including map/fold) on their existing SIMD/worker paths.
  let ops=[op | (op,_,_,_)<-stages]
  if length stages < 2 || length stages > 16 || length args > 7 ||
     Filter `notElem` ops || not (any (`elem` [Map,Fold]) ops)
    then Nothing else Just ()
  let elems=[last ks | (_,_,_,ks)<-stages]
  element <- case elems of k:rest | k/=KB && all (==k) rest -> Just k; _ -> Nothing
  let names=[f | (_,f,_,_)<-stages]
  firstName <- case names of (n : _) -> Just n; [] -> Nothing
  cl <- fusionClosure callbacks names
  guard (S.size cl <= 64)
  let pipeline=PipePlan [(op,f,slots) | (op,f,slots,_)<-stages] element acc
      result=maybe element snd acc
      plan=SpecPlan (FusedPipeline pipeline) firstName True cl Nothing Nothing
             (case result of KD->Just Float64; KS->Just Float32; _->Nothing)
             (length args) (Just (kinds++[element],result))
  pure (plan,args++[vector])
  where
    primitive op = not (local op) && M.notMember op prog
    value e = case siteSpine e of
      (Named n,[]) -> local n
      (Number _,[]) -> True
      (Product 1 _ False,[]) -> True
      (Named "f64frombits",[hi,lo]) -> literal hi && literal lo
      (Named "f32frombits",[bits]) -> literal bits
      _ -> False
    literal e = case siteSpine e of (Number _,[]) -> True; _ -> False
    callback count fe = do
      (Named f,caps) <- Just (siteSpine fe)
      (ps,_) <- M.lookup f prog
      if local f || length ps/=length caps+count || length ps>8 || not (all value caps)
        then Nothing else Just ()
      sig <- callbackKinds checked callbacks f
      pure (f,caps,sig)
    collect top offset e = case siteSpine e of
      (Named op,[fe,z,v]) | top, op=="Vec.fold", primitive op -> do
        (f,caps,(ks,out)) <- callback 2 fe
        let n=length caps; ak=ks!!n
        if not (value z) || ak/=out || out==KB then Nothing else Just ()
        (ss,as,ts,_,input) <- collect False (offset+n+1) v
        pure (ss++[(Fold,f,[offset..offset+n-1],ks)],caps++[z]++as,
              take n ks++[ak]++ts,Just (offset+n,ak),input)
      (Named op,[fe,v]) | op `elem` ["Vec.map","Vec.filter"], primitive op -> do
        (f,caps,(ks,out)) <- callback 1 fe
        let n=length caps; short=if op=="Vec.map" then Map else Filter
        if (short==Map && (last ks/=out || out==KB)) ||
           (short==Filter && out/=KB) then Nothing else Just ()
        (ss,as,ts,acc,input) <- collect False (offset+n) v
        pure (ss++[(short,f,[offset..offset+n-1],ks)],caps++as,take n ks++ts,acc,input)
      _ -> Just ([],[],[],Nothing,e)
-- Checked physical fields at a named callback argument, optionally narrowed
-- to the record shape guarded by this kernel.
type ColumnKinds = Name -> Int -> Maybe (Int,Int) -> M.Map Int Kind

vecSpec :: Bool -> CheckedKinds -> ColumnKinds -> Prog -> (String -> Bool) -> Core -> Maybe (SpecPlan, [Core])
vecSpec fusion checked fields prog local expr = Cache.evalState (vectorPlanner fusion checked fields (callbacksFor prog) local expr) M.empty

-- Runtime operands and local binder names are supplied by each caller. The
-- callback body, column projections and checked kinds depend only on this
-- key. The lazy table also shares refusals and only builds requested plans.
data CallbackKey = CallbackKey ElementOp Name Int (Maybe (Int,Int)) deriving (Eq,Ord)

callbackSite :: Site e => e -> Maybe (Name, CallbackKey, [e])
callbackSite expr = case siteSpine expr of
  (Named "Vec.map",[fe,v]) -> site "Vec.map" Map fe [v]
  (Named "Vec.filter",[fe,v]) -> site "Vec.filter" Filter fe [v]
  (Named "Vec.fold",[fe,z,v]) -> site "Vec.fold" Fold fe [z,v]
  _ -> Nothing
  where
    site name op fe trailing = do
      (Named f,caps) <- Just (siteSpine fe)
      let shape = case (op,caps) of (Map,[cap]) -> capShapeOf cap; _ -> Nothing
      pure (name,CallbackKey op f (length caps) shape,caps ++ trailing)

type PlanCache = M.Map CallbackKey (Maybe SpecPlan)

vectorPlanner :: Site e => Bool -> CheckedKinds -> ColumnKinds -> Callbacks -> (Name -> Bool) -> e -> Cache.State PlanCache (Maybe (SpecPlan,[e]))
vectorPlanner fusion checked fields callbacks local e = case if fusion then pipelinePlan checked callbacks local e else Nothing of
  Just result -> pure (Just result)
  Nothing -> case specialSite fusion checked callbacks local e of
    Just (raw,args) -> pure ((,args) <$> typePlan checked fields callbacks Nothing raw)
    Nothing -> case callbackSite e of
      Just (op,key@(CallbackKey _ f caps _),args)
        | not (local op || local f) && M.notMember op (callbackSource callbacks) -> do
          cached <- Cache.gets (M.lookup key)
          plan <- case cached of
            Just known -> pure known
            Nothing -> do
              let found = checkedCallbackPlan checked fields callbacks key
              Cache.modify' (M.insert key found)
              pure found
          pure (fmap (\p -> (p,if isJust (spMv p) && caps == 0 then Site.zeroCapture : args else args)) plan)
      _ -> pure Nothing

checkedCallbackPlan :: CheckedKinds -> ColumnKinds -> Callbacks -> CallbackKey -> Maybe SpecPlan
checkedCallbackPlan checked fields callbacks@(Callbacks prog _ _) (CallbackKey op f k shape) = do
  (params,_) <- M.lookup f prog
  let arity = k + if op == Fold then 2 else 1
  guard (length params == arity && arity <= 8)
  raw <- case planSpecCaps callbacks op f k of
    Just scalar -> Just scalar
    Nothing -> case op of
      Map | k <= 1 -> do
        mp <- recordMapPlan prog (if k == 0 then NoCapture else TupleCapture shape) f
        closure <- arithClosure callbacks [fn | (_,(_,body)) <- mvFields mp, fn <- S.toList (projectedCalls body)]
        pure (SpecPlan RecordMap f False closure Nothing (Just mp) Nothing k Nothing)
      Filter | k == 0 -> do
        (cs,ps,b,tv,cl) <- soaDualPred callbacks f
        pure (SpecPlan RecordFilter f False cl (Just (cs,ps,b,tv)) Nothing Nothing 0 Nothing)
      Fold -> do
        (cs,ps,b,tv,cl) <- soaDualCaps callbacks f k
        pure (SpecPlan (ScalarOp Fold) f False cl (Just (cs,ps,b,tv)) Nothing Nothing k Nothing)
      _ -> Nothing
  typePlan checked fields callbacks shape raw

-- A named callback's raw-word kinds come from its checked interface, once
-- the kind checker (KernelKinds.verifyProjectedComponent) accepts the body under them.
-- Nothing is inferred: a callback whose checked interface is incomplete (a
-- type variable, a boxed position) or whose body cannot be verified has no
-- raw-word kernel and keeps the ordinary tagged path.
callbackKinds :: CheckedKinds -> Callbacks -> String -> Maybe ([Kind],Kind)
callbackKinds checked callbacks f = case M.lookup f checked of
  Just (cks,cr) | Just ks <- sequence cks, Just r <- cr, verifyProjectedComponent (scalarBodies callbacks) (M.singleton f (ks,r)) -> Just (ks,r)
  _ -> Nothing

-- The soft-float switch covers column kernels as well as scalar primitives.
-- A comparison can return Bool/Int while still consuming floats; record maps
-- can mix integer and floating fields. Inspect inputs and the whole closure,
-- not just the result representation, before requesting an unboxed clone.
specUsesFloat :: Callbacks -> SpecPlan -> Bool
specUsesFloat callbacks p =
  isJust (spFloat p) || isJust (floatWidthOf callbacks (spClosure p))
    || any floating (maybe [] (:[]) (spKinds p)
                    ++ maybe [] (maybe [] id . mvKinds) (spMv p))
  where
    floating (ks,k) = any (\t -> t == KD || t == KS) (k:ks)

-- Each raw argument has its own kind. Record maps retain their field plans;
-- mapAs retains the ordinary tagged callback ABI, rather than guessing kinds.
typePlan :: CheckedKinds -> ColumnKinds -> Callbacks -> Maybe (Int,Int) -> SpecPlan -> Maybe SpecPlan
typePlan checked fields callbacks captureShape p
  | Just _ <- pipelineOf p = Just p
  | Just mp <- spMv p = do
      let row = fieldsAt (spCaps p) (Just (mvTid mp))
          capture = fieldsAt 0 captureShape
          field (i,((ms,cs),(ps,b))) = verify ps (map capture ms ++ map row cs) (row i) b
      sigs <- traverse field (zip [0..] (mvFields mp))
      if any (\(ks,out) -> KB `elem` (out:ks)) sigs then Nothing else Just ()
      -- Each in-place output must verify at the checked kind of the same
      -- physical column used by its readers.
      guard (all (all (\c -> c >= 0 && c < length sigs) . snd . fst) (mvFields mp))
      pure p {spMv=Just mp {mvKinds=Just sigs}}
  | LayoutMap _ <- spOp p = Just p
  | otherwise = do
      sig@(ks,out) <- case spSoa p of
        Just (columns,ps,b,shape) ->
          let rowIndex = spCaps p + if spOp p == ScalarOp Fold then 1 else 0
              leading = [argument i | i <- [0..rowIndex-1]]
          in verify ps (leading ++ map (fieldsAt rowIndex (if fst shape < 0 then Nothing else Just shape)) columns) (M.lookup name checked >>= snd) b
        Nothing -> callbackKinds checked callbacks (spFn p)
      let foldOp = spOp p == ScalarOp Fold || wfoldG p /= Nothing
          args = drop (spCaps p) ks
      pure () -- Bool captures have a checked boxed-to-raw entry path
      if foldOp then case args of
        acc:_ | acc == out, out /= KB -> Just ()
        _ -> Nothing
      else if spOp p `elem` [ScalarOp Filter,RecordFilter] then
        if out == KB then Just () else Nothing
      else if args == [out] && out /= KB then Just () else Nothing
      if any (== KB) args then Nothing else Just ()
      pure p {spKinds=Just sig, spFloat=case out of KD -> Just Float64; KS -> Just Float32; _ -> Nothing}

  where
    name = spFn p
    fieldsAt index shape = (`M.lookup` fields name index shape)
    argument i = M.lookup name checked >>= \(args,_) -> lookup i (zip [0..] args) >>= id
    verify ps inputs output b = do
      ks <- sequence inputs
      r <- output
      let sig = (ks,r)
      guard (verifyProjected (scalarBodies callbacks) ps sig (projectedBody b))
      pure sig

specialSite :: Site e => Bool -> CheckedKinds -> Callbacks -> (Name -> Bool) -> e -> Maybe (SpecPlan,[e])
specialSite fusion checked callbacks@(Callbacks prog _ _) isLocal e = case siteSpine e of
  (Named "Vec.mapAs", [descriptor, fe, v])
    | (Site.Text layout,[]) <- siteSpine descriptor, (Named f, caps) <- siteSpine fe,
      okOp "Vec.mapAs", okFn f (length caps + 1), length caps + 1 <= 8 ->
        Just (SpecPlan (LayoutMap layout) f False S.empty Nothing Nothing Nothing (length caps) Nothing, caps ++ [v])
  -- WRITE-BACK FOLD: Vec.fold f z (Vec.map g v) fuses into ONE pass
  -- that stores g(el) back into the column AND folds f over it -- the
  -- map's writes stay program-visible through the returned vector, so
  -- this is the fusion the map/map rewrite could never express (2026-08-25-VEC.md
  -- open item 1).  Scalar int tier only in v1; anything else falls
  -- through to the plain fold plan below, whose map argument then
  -- specializes on its own.
  (Named "Vec.fold", [foldFn, z, me])
    | fusion, (Named "Vec.map", [mapFn, v]) <- siteSpine me,
      (Named f,[]) <- siteSpine foldFn, (Named g,[]) <- siteSpine mapFn,
      okOp "Vec.fold",
      okOp "Vec.map",
      okFn f 2,
      okFn g 1,
      Just ([element],mapped) <- callbackKinds checked callbacks g,
      element == mapped,
      Just ([_,Just input],_) <- M.lookup f checked,
      input == mapped,
      Just closure <- fusionClosure callbacks [f,g],
      floatWidthOf callbacks closure == Nothing ->
        Just (SpecPlan (WritebackFold g) f True closure Nothing Nothing Nothing 0 Nothing, [z, v])
  _ -> Nothing
  where
    okOp h = not (isLocal h) && M.notMember h prog
    okFn f n = not (isLocal f) && maybe False ((== n) . length . fst) (M.lookup f prog)

planSpecCaps :: Callbacks -> ElementOp -> String -> Int -> Maybe SpecPlan
planSpecCaps callbacks op f k = do
  cl <- arithClosure callbacks [f]
  let fw = floatWidthOf callbacks cl
  pure (SpecPlan (ScalarOp op) f True cl Nothing Nothing fw k Nothing)

-- the closed arithmetic call graph rooted at the given functions;
-- Nothing if anything outside the unboxable fragment is reachable
arithClosure :: Callbacks -> [String] -> Maybe (S.Set String)
arithClosure callbacks roots = M.keysSet <$> callbackGraph callbacks roots

-- The closure and its cycle check use the same admitted edges.
callbackGraph :: Callbacks -> [Name] -> Maybe (M.Map Name (S.Set Name))
callbackGraph callbacks = go M.empty
  where
    go graph [] = Just graph
    go graph (n:rest)
      | M.member n graph = go graph rest
      | otherwise = do
          (_,plan,_) <- M.lookup n (scalarPlans callbacks) >>= id
          let calls=projectedCalls plan
          go (M.insert n calls graph) (S.toList calls ++ rest)

-- Fused stages interleave calls. Check the resolved primitives recorded while
-- projecting every reachable callback, including definitions shadowing a
-- primitive. A cycle could diverge before a different stage's first failure.
fusionClosure :: Callbacks -> [Name] -> Maybe (S.Set Name)
fusionClosure callbacks roots = do
  graph <- callbackGraph callbacks roots
  let names = M.keysSet graph
      locallySafe n = case M.lookup n (scalarPlans callbacks) of
        Just (Just (_,_,safe)) -> safe
        _ -> False
      components = stronglyConnComp [(n,n,S.toList calls) | (n,calls) <- M.toList graph]
      acyclic (AcyclicSCC _) = True
      acyclic _ = False
  guard (all locallySafe names && all acyclic components)
  pure names

projectScalar :: Prog -> S.Set Name -> Core -> Maybe Projected
projectScalar prog env expr = fst <$> projectWithSafety prog env expr

-- Core remains the input for ownership and rewritten record columns. Both
-- inputs use one admission rule for binders, callees, arity and fusion.
data ScalarNode e = Reference Key | Literal TE | NamedCall Name [e]
                  | LetScalar Key e e | Choose e e e | TestTag Int e
                  | TestInt e Integer | Failure String | Unsupported

class ScalarInput e where
  scalarNode :: e -> ScalarNode e

instance ScalarInput Core where
  scalarNode e = case e of
    CVar n -> Reference (KFact n)
    CInt n -> Literal (PInt n)
    CMk 1 v [] -> Literal (boolean v)
    CTagEq 1 v x -> TestTag v x
    CIf c t f -> Choose c t f
    CLet x a b -> LetScalar (KFact x) a b
    CErr msg -> Failure msg
    CApp {} | (CVar h,args) <- spineOf e -> NamedCall h args
    _ -> Unsupported

instance ScalarInput TE where
  scalarNode e = case e of
    PRef k -> Reference k
    PInt _ -> Literal e
    PBool _ -> Literal e
    PMk 1 v [] -> Literal (boolean v)
    PTag 1 v x -> TestTag v x
    PEqInt x n -> TestInt x n
    PIf c t f -> Choose c t f
    PLet k a b -> LetScalar k a b
    PErr msg -> Failure msg
    PApp h args -> NamedCall h args
    PCall h args -> call h args
    _ -> Unsupported
    where
      call (PCall h prefix) rest = call h (prefix ++ rest)
      call (PApp h prefix) rest = NamedCall h (prefix ++ rest)
      call (PGlobal h) args = NamedCall h args
      call _ _ = Unsupported

boolean 0 = PBool False
boolean 1 = PBool True
boolean v = PMk 1 v []

projectWithSafety :: ScalarInput e => Prog -> S.Set Name -> e -> Maybe (Projected,Bool)
projectWithSafety prog env expr = do
  (body,(calls,safe)) <- runWriterT (go env expr)
  pure (Projected body calls,getAll safe)
  where
    go :: ScalarInput e => S.Set Name -> e -> WriterT (S.Set Name,All) Maybe TE
    go scope e = case scalarNode e of
      Reference k | S.member (keyName k) scope -> pure (PRef k)
      Literal t -> pure t
      TestTag v x -> PTag 1 v <$> walk x
      TestInt x n -> flip PEqInt n <$> walk x
      Choose c t f -> PIf <$> walk c <*> walk t <*> walk f
      LetScalar k a b -> PLet k <$> walk a <*> go (S.insert (keyName k) scope) b
      Failure msg -> tell (mempty,All False) >> pure (PErr msg)
      NamedCall h args@(_:_)
        | S.member h scope -> lift Nothing
        | Just (ps,_) <- M.lookup h prog -> do
            guard (length ps == length args)
            tell (S.singleton h,mempty)
            PApp h <$> traverse walk args
        | (h,length args) `elem` [("f64frombits",2),("f32frombits",1)], all intLiteral args ->
            PApp h <$> traverse walk args
        | h `elem` uPrims || h `elem` fPrims, length args == 2 -> do
            tell (mempty,All (h `elem` safePrimitives))
            PApp h <$> traverse walk args
      _ -> lift Nothing
      where walk = go scope
    intLiteral e = case scalarNode e of Literal (PInt _) -> True; _ -> False

planCapKinds :: SpecPlan -> [Kind]
planCapKinds p = maybe (replicate (spCaps p) KI) (take (spCaps p) . fst) (spKinds p)

-- does this closure compute in floats (and at which width)?  Decided
-- from the bodies, which is also what picks the loop's rep guard.
floatWidthOf :: Callbacks -> S.Set String -> Maybe FloatWidth
floatWidthOf callbacks names =
  case [w | w <- [Float64, Float32], any (usesW w) (S.toList names)] of
    (w : _) -> Just w
    [] -> Nothing
  where
    usesW w n = maybe False (usesPrimitive (fPrimsOf w) . snd) (M.lookup n (scalarBodies callbacks) >>= id)

-- inline trivial re-lets (the desugarer's  let a = a1_0 in ...)
peel :: Core -> Core
peel (CLet x (CVar y) b) = peel (substE x (CVar y) b)
peel e = e

-- fold-over-SoA dualization: rewrite  CProj k (CVar el)  to a fresh
-- column variable; the loop feeds those from per-column cursors and the
-- tuple is never built.  Returns (used columns, ufn params, body, extra
-- arithmetic closure needed by calls inside the body).
soaDualCaps :: Callbacks -> String -> Int -> Maybe ([Int], [String], Projected, (Int, Int), S.Set String)
soaDualCaps callbacks@(Callbacks prog _ _) f k = do
  (params, body0) <- M.lookup f prog
  [acc,el] <- Just (drop k params)
  guard (acc /= el)
  rowCallback callbacks FoldRow (take k params ++ [acc]) el (peelDeepC body0)

soaDualPred :: Callbacks -> String -> Maybe ([Int], [String], Projected, (Int, Int), S.Set String)
soaDualPred callbacks@(Callbacks prog _ _) f = do
  ([el], body) <- M.lookup f prog
  result@(_, _, rewritten, _, closure) <- rowCallback callbacks PredicateRow [] el
    (peelDeepC (inlineRowHelpers prog f (Just el) (peelDeepC body)))
  guard (floatWidthOf callbacks closure == Nothing && not (usesPrimitive fPrims (projectedBody rewritten)))
  pure result

-- A map knows its input and output shape. A fold or predicate discovers
-- the shape from tests on its row and guards the kernel entry with it.
data RowMode = FoldRow | PredicateRow | MapField (Int,Int) Name (Maybe (Int,Int))

rowCallback :: Callbacks -> RowMode -> [Name] -> Name -> Core -> Maybe ([Int], [Name], Projected, (Int,Int), S.Set Name)
rowCallback callbacks@(Callbacks prog _ _) mode leading el body = do
  (rewritten, (_, reads, tests)) <- runWriterT (columnBody mode el body)
  let columns = S.toAscList (S.fromList reads)
      params = leading ++ map columnName columns
  guard (not (null columns) && length params <= arityCeiling)
  shape <- case S.toList (S.fromList tests) of
    [] -> Just (-1,-1) -- unique-shape projections have no tag test
    [one] -> Just one
    _ -> Nothing
  plan <- projectScalar prog (S.fromList params) rewritten
  closure <- arithClosure callbacks (S.toList (projectedCalls plan))
  pure (columns,params,plan,shape,closure)

columnName, captureName :: Int -> Name
columnName k = "$c" ++ show k
captureName k = "$m" ++ show k

-- Collect capture fields, element columns and required shape guards in
-- evaluation order. All three operations reject a row escaping to a value.
columnBody :: RowMode -> Name -> Core -> WriterT ([Int],[Int],[(Int,Int)]) Maybe Core
columnBody mode el = go
  where
    captured name = case mode of MapField _ cap _ -> name == cap; _ -> False
    row name = name == el || captured name
    go :: Core -> WriterT ([Int],[Int],[(Int,Int)]) Maybe Core
    go expr = case expr of
      CProj k (CVar name)
        | name == el -> tell ([],[k],[]) >> pure (CVar (columnName k))
        | captured name -> tell ([k],[],[]) >> pure (CVar (captureName k))
      CVar name | row name -> lift Nothing
      CIf (CTagEq t v (CVar name)) yes no | MapField shape _ capShape <- mode, row name ->
        if name == el then go (if shape == (t,v) then yes else no)
        else case capShape of
          Just known -> go (if known == (t,v) then yes else no)
          Nothing | CErr _ <- no -> go yes
          _ -> lift Nothing
      CTagEq t v (CVar name) | row name -> case mode of
        MapField shape _ capShape -> do
          known <- lift (if name == el then Just shape else capShape)
          pure (CMk 1 (if known == (t,v) then 1 else 0) [])
        _ -> tell ([],[],[(t,v)]) >> pure (CMk 1 1 [])
      CApp a b -> CApp <$> go a <*> go b
      CLet name a b | not (row name) -> CLet name <$> go a <*> go b
      CIf c t f -> CIf <$> go c <*> go t <*> go f
      CTagEq t v x -> CTagEq t v <$> go x
      CMk t v fs -> case mode of
        FoldRow -> CMk t v <$> traverse go fs
        PredicateRow | t == 1 && null fs -> pure expr
        _ -> lift Nothing
      CStr _ -> case mode of PredicateRow -> lift Nothing; _ -> pure expr
      CInt _ -> pure expr
      CVar _ -> pure expr
      CErr _ -> pure expr
      _ -> lift Nothing

-- Map fields expand saturated helpers inside constructors. Predicates only
-- expand calls that would otherwise take the whole row.
inlineRowHelpers :: Prog -> Name -> Maybe Name -> Core -> Core
inlineRowHelpers prog owner predicateRow = inline (8 :: Int)
  where
    inline 0 e = e
    inline depth e = case spineOf e of
      (CVar h,args@(_:_))
        | h /= owner, Just (ps,body) <- M.lookup h prog,
          length ps == length args, maybe True (\row -> any (occurs row) args) predicateRow ->
            inline (depth-1) (peelDeepC (foldr (uncurry substE) body (zip ps args)))
      _ -> case e of
        CApp a b -> CApp (walk a) (walk b)
        CLet x a b -> CLet x (walk a) (walk b)
        CIf c t f -> CIf (walk c) (walk t) (walk f)
        CMk t v xs | Nothing <- predicateRow -> CMk t v (map walk xs)
        CTagEq t v x -> CTagEq t v (walk x)
        CProj k x -> CProj k (walk x)
        other -> other
      where walk = inline depth

-- map-over-SoA with one captured record: dualize
--   f cap el = <inline everything> = Mk etid evar [e0..e_{n-1}]
-- into one unboxed fn PER OUTPUT FIELD whose params are the used
-- captured-record fields ($m<j>) then the used element columns
-- ($c<k>).  The loop runs IN PLACE: same shape in and out, results
-- buffered per element before the stores.
-- capture-free variant: a 1-ary record->record map runs through the
-- SAME dual with a phantom capture name nothing can reference (the
-- desugarer never emits "$"-prefixed user names), so ms comes back
-- empty for every field and the emitter's capture loads vanish.
-- a captured record's shape, when the call site constructs it: the element
-- fn's projections of the capture may be shape dispatches (another record
-- type carries the same field name), and only the capture's own arm is right
capShapeOf :: Site e => e -> Maybe (Int, Int)
capShapeOf e = case siteSpine e of
  (Product t v True,[]) -> Just (t, v)
  _ -> Nothing

data MapCapture = NoCapture | TupleCapture (Maybe (Int,Int)) deriving (Eq,Ord)

-- A composite can use the same helper twice. Only a revisit on the current
-- expansion path is recursive and must keep the ordinary callback.
recordMapPlan :: Prog -> MapCapture -> Name -> Maybe MvPlan
recordMapPlan prog = expand S.empty
  where
    expand active capture h = do
      guard (S.notMember h active)
      (params,body) <- M.lookup h prog
      let child = expand (S.insert h active)
          compose outer f inner g = do
            before <- child inner g
            after <- child outer f
            composePlans before after
      case (capture,params,body) of
        (NoCapture,[el],CApp (CVar f) (CApp (CVar g) (CVar x))) | el == x ->
          compose NoCapture f NoCapture g
        (TupleCapture _,[cap,el],CApp (CApp (CVar f) (CVar c)) (CApp (CVar g) (CVar x)))
          | cap == c && el == x -> compose capture f NoCapture g
        (TupleCapture _,[cap,el],CApp (CVar f) (CApp (CApp (CVar g) (CVar c)) (CVar x)))
          | cap == c && el == x -> compose NoCapture f capture g
        (NoCapture,[el],_) -> soaDualMapOn prog h "$nocap" el Nothing body
        (TupleCapture shape,[cap,el],_) -> soaDualMapOn prog h cap el shape body
        _ -> Nothing

-- Each outer column reads the corresponding inner output. Substitute all
-- columns at once so an inner input keeps its original column number.
composePlans :: MvPlan -> MvPlan -> Maybe MvPlan
composePlans inner outer = do
  guard (mvTid inner == mvTid outer && mvN inner == mvN outer)
  fields <- traverse compose (mvFields outer)
  pure (MvPlan (mvTid inner) (length fields) Nothing fields)
  where
    outputs = M.fromList (zip [0..] (mvFields inner))
    compose ((captures,columns),(_,body)) = do
      inputs <- traverse (\column -> M.lookup column outputs) columns
      let replacements = M.fromList (zip (map (KFact . columnName) columns) [projectedBody expr | (_,(_,expr)) <- inputs])
          captures' = S.toAscList (S.fromList (captures ++ concat [cs | ((cs,_),_) <- inputs]))
          columns' = S.toAscList (S.fromList (concat [ks | ((_,ks),_) <- inputs]))
          params = map captureName captures' ++ map columnName columns'
      guard (length params <= arityCeiling)
      let projected = Projected (substitutePlan PLet replacements (projectedBody body))
            (S.unions (projectedCalls body : [projectedCalls field | (_,(_,field)) <- inputs]))
      pure ((captures',columns'),(params,projected))

soaDualMapOn :: Prog -> String -> String -> String -> Maybe (Int, Int) -> Core -> Maybe MvPlan
soaDualMapOn prog f cap el capShape body0 = do
  -- peel alias lets again AFTER inlining: a helper taking the whole
  -- element (`total r`) inlines to `let r' = el in ..`, and an unpeeled
  -- alias reads as the element escaping
  let body1 = peelDeepC (takeApartProducts (peelDeepC (inlineRowHelpers prog f Nothing (peelDeepC body0))))
  (tv, fs) <- strip cap el Nothing body1
  let n = length fs
  if n == 0 then Nothing else Just () -- any width: cursors and results are frame slots
  duals <- mapM (dualField tv cap el) fs
  Just (MvPlan tv n Nothing duals)
  where
    -- walk down to the record construction, consuming shape tests.  A
    -- shape test on the element is a DISPATCH the desugarer emits when
    -- several record shapes could be meant (`{ r | f0 = .. }` with two
    -- shapes carrying f0): the first arm is only right for vectors of
    -- that first shape.  The kernel never materializes the row, so it
    -- cannot run the dispatch; it takes the arm only when it is the sole
    -- candidate (the else branch is the error arm), and declines
    -- otherwise -- the generic tier runs bump on real rows.  Taking the
    -- first arm regardless planned a two-field kernel for a four-field
    -- vector (tests/base/vecwide.fpr, found 2026-10-03).
    strip cap el tv e = case e of
      CIf (CTagEq t v (CVar x)) th rest
        | x == el, soleCandidate rest -> strip cap el (tv `orKeep` Just (t, v)) th
        | x == el -> Nothing
        -- a dispatch on the CAPTURE: its arm when the call site built the
        -- record (capShapeOf), the sole arm otherwise, else decline
        | x == cap, Just sh <- capShape -> strip cap el tv (if (t, v) == sh then th else rest)
        | x == cap, soleCandidate rest -> strip cap el tv th
        | x == cap -> Nothing
      CLet x a b -> strip cap el tv (substE x a b)
      CMk t v fs' -> do
        (et, ev) <- tv `orKeep` Just (t, v) -- untested el: require Mk matches nothing... use Mk's own only if tested
        if (et, ev) == (t, v) then Just ((et, ev), fs') else Nothing
      _ -> Nothing
    orKeep (Just x) _ = Just x
    orKeep Nothing y = y
    soleCandidate = \case
      CErr _ -> True
      _ -> False
    dualField tv cap el e0 = do
      (e1, (ms, ks, _)) <- runWriterT (columnBody (MapField tv cap capShape) el e0)
      let ms' = S.toAscList (S.fromList ms)
          ks' = S.toAscList (S.fromList ks)
          ps = map captureName ms' ++ map columnName ks'
      guard (length ps <= arityCeiling) -- args 8+ ride the hart spill cells
      plan <- projectScalar prog (S.fromList ps) e1
      Just ((ms', ks'), (ps, plan))

-- capture-naive expression substitution: sound here because the
-- desugarer's names are globally fresh
substE :: String -> Core -> Core -> Core
substE x v = substituteCore (M.singleton x v)

-- A helper that answers a tuple, taken apart at once: `(x, vx) = bounce p v`
-- is a let of the inlined `if .. then (a, b) else (c, d)`, a tag test on
-- it and a projection per name.  The per-field duals need the field's own
-- arithmetic, so the lets are substituted (as strip does for its spine)
-- and projections and tag tests move into the branches until they meet the
-- construction: `proj 0 (if c then (a, b) else (c', d))` is
-- `if c then a else c'`, a tuple's tag test is True.  An `if` on a known
-- Bool, or whose arms are equal, is its arm.  Only what the duals compute
-- changes shape: each field keeps the operations, in order, that it had.
-- (sim's `move`, docs/2026-11-18-RECORD-VECTORS-AND-SORT.md.)
takeApartProducts :: Core -> Core
takeApartProducts e0 = let e1 = go e0 in if e1 == e0 then e0 else takeApartProducts e1
  where
    true = CMk 1 1 []
    false = CMk 1 0 []
    go e = case e of
      CLet x a b -> substE x (go a) (go b)
      CProj k x -> proj k (go x)
      CTagEq t v x -> tagEq t v (go x)
      CIf c a b -> iff (go c) (go a) (go b)
      CApp a b -> CApp (go a) (go b)
      CMk t v fs -> CMk t v (map go fs)
      _ -> e
    proj k x = case x of
      CMk _ _ fs | k < length fs -> fs !! k
      CIf c a b -> CIf c (proj k a) (proj k b)
      CErr _ -> x
      _ -> CProj k x
    tagEq t v x = case x of
      CMk t' v' fs | t' /= 1 || not (null fs) -> if t == t' && v == v' then true else false
      CIf c a b -> CIf c (tagEq t v a) (tagEq t v b)
      CErr _ -> x
      _ -> CTagEq t v x
    iff c a b
      | c == true = a
      | c == false = b
      | a == b = a
      | otherwise = CIf c a b

peelDeepC :: Core -> Core
peelDeepC e = case peel e of
  CApp a b -> CApp (peelDeepC a) (peelDeepC b)
  CLet x a b -> CLet x (peelDeepC a) (peelDeepC b)
  CIf c t f' -> CIf (peelDeepC c) (peelDeepC t) (peelDeepC f')
  CMk t v fs -> CMk t v (map peelDeepC fs)
  CTagEq t v x -> CTagEq t v (peelDeepC x)
  CProj k x -> CProj k (peelDeepC x)
  e' -> e'


isGpuPairSum :: SpecPlan -> Bool
isGpuPairSum p = case spSoa p of
  Just ([0, 1], [acc, c0, c1], body, _) | S.null (projectedCalls body) ->
    let inputs=M.fromList [(KFact n,[n]) | n<-[acc,c0,c1]]
    in evaluateSum (sort [acc,c0]) inputs (projectedBody body) == Just (sort [acc,c0,c1],2)
  _ -> False
  where
    -- The hook performs (acc + column0) + column1. Reassociation can
    -- change Int overflow. Count strict work too: a discarded addition in
    -- a let can overflow even if the final value has the right three terms.
    evaluateSum :: [Name] -> M.Map Key [Name] -> TE -> Maybe ([Name],Int)
    evaluateSum first env e = case e of
      PRef k -> (,0) <$> M.lookup k env
      PLet k a b -> do
        (terms,cost) <- go a
        (result,rest) <- evaluateSum first (M.insert k terms env) b
        pure (result,cost+rest)
      PIf (PBool True) t _ -> go t
      PApp "+" [a,b] -> do
        (xs,left) <- go a
        (ys,right) <- go b
        let terms=sort (xs++ys)
        guard (terms==first || length terms==3)
        pure (terms,left+right+1)
      _ -> Nothing
      where go = evaluateSum first env
