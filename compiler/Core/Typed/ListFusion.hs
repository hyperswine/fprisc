{-# LANGUAGE FlexibleContexts #-}
-- Fuse std List chains before callback specialization: fold/sum/product/length
-- consume map/filter/range pipelines without the intermediate lists,
-- map/filter transformers compose (both same-kind and cross-kind), and
-- producer-only map over range collapses to a single-pass builder. Candidate
-- globals are shape-verified against their catalog templates (std/list's
-- content hash changes on every edit, so a name alone is not an identity);
-- safety evidence and the Int-overflow relaxation are Core.Analysis's.
module Core.Typed.ListFusion (fuseListClosedAfterInline) where
import qualified Core.Typed.FusionCallback as F
import Core.Typed.FusionCallback (Callback(..))
import Core.Typed.Syntax
import Core.Typed.Close
import Core.Typed.Callback.Catalog
import Core.Typed.Callback.Model
import qualified Core.Typed.FusionSafety as Safety
import Core.Typed.Fusion (FusionNote(..),Decline(..))
import Core.Analysis (safePrimitives,safePrimitiveArity)
import Core.Typed.Walk (allBinders,mapChildrenM,renameUses)
import Core.Identity
import Type.Syntax
import Ownership.TypeShape (linShapeT)
import Control.Monad (guard)
import Control.Monad.State.Strict
import Data.Functor.Const (Const(..))
import Data.List (foldl')
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Kind
  = KFold | KMap | KFilter | KMapFilter | KFilterMapped
  | KMapRange | KForward | KBuildRange | KLengthRange | KRange | KSum | KProduct | KLength
  deriving (Eq,Show)
data Composition
  = FoldMap | FoldFilter | MapMap | FilterFilter
  | MapFilter | FilterMap | LengthMap | LengthFilter | MapRange | FilterRange
  deriving (Eq,Show)
-- old, combinator, head, arguments (fold: [f,z,xs]; map/filter: [f,xs];
-- mapFilter/filterMapped: [f,g,xs]; sum/product/length: [xs]; range: [a,b]),
-- then the peeled safe-let prefix.
data Site=Site Expr Kind Expr [Expr] [(Binder,Expr)]
data Build=Build Int (M.Map CodeId CodeFunction) [FusionNote] (M.Map String Bool) Bool

-- Capture-aware occurrence counts: ClosureValue/CodeCall/JoinCall capture
-- lists are uses exactly like Var references, so a value consumed by a
-- synthesized closure still counts. Over-counting only declines fusion.
countUses :: Expr -> M.Map BinderId Int
countUses=walk M.empty
  where
    walk counts e=foldl' walk (foldl' (\m u->M.insertWith (+) u 1 m) counts (directUses e)) (children e)

directUses :: Expr -> [BinderId]
directUses e=case exprNode e of
  Var (Local uid)->[uid]
  ClosureValue _ captures->captures
  CodeCall _ captures _->captures
  JoinCall _ captures _->captures
  _->[]

children :: Expr -> [Expr]
children e=getConst (mapChildrenM (Const . (:[])) e)

occurs :: BinderId -> Expr -> Bool
occurs uid e=uid `elem` directUses e || any (occurs uid) (children e)

occurrences :: BinderId -> Expr -> Int
occurrences uid e=length (filter (==uid) (directUses e))+sum (map (occurrences uid) (children e))

fuseListClosedAfterInline :: S.Set Target -> Bool -> Namespace -> TypeContext -> Catalog -> CodeLibrary -> ClosedFunction -> Either String (ClosedFunction,[FusionNote],Bool)
fuseListClosedAfterInline reverses inlined (Namespace namespace) types@(TypeContext linears _) snapshot library input=do
  let source=mergeClosedLibrary library input
      env=FusionEnv
        { feInlined=inlined, feReverses=reverses,
          feNamespace=namespace,
          feLinears=linears,
          feSnapshot=snapshot,
          feSafety=Safety.planSafety (catalogTemplates snapshot),
          feOwner=functionName (closedRoot input),
          feAliases=F.aliasesOf input
        }
  ((root,codes),Build _ added notes _ changed)<-runStateT (fusionPass env (closedRoot source) (closedCode source)) (Build 0 M.empty [] M.empty False)
  if not changed then pure (input,notes,False)
  else do
    result<-rewriteClosed types (\_ _->Right (root,codes)) source
    pure (result,notes,True)

-- Helpers

data FusionEnv = FusionEnv
  { feInlined :: Bool,
    feReverses :: S.Set Target,
    feNamespace :: String,
    feLinears :: [String],
    feSnapshot :: Catalog,
    feSafety :: Safety.Safety,
    feOwner :: String,
    feAliases :: M.Map BinderId Expr
  }

type FusionM a = StateT Build (Either String) a

fusionPass :: FusionEnv -> Function -> M.Map CodeId CodeFunction -> FusionM (Function, M.Map CodeId CodeFunction)
fusionPass env root codes = do
  root' <- fuseFunction env root
  codes' <- traverse (\code -> do
    changedFn <- fuseFunction env (codeAsFunction code)
    pure code {codeBody = functionBody changedFn}) codes
  Build _ added _ _ _ <- get
  pure (root', codes' `M.union` added)

fuseFunction :: FusionEnv -> Function -> FusionM Function
fuseFunction env fn = do
  exposed <- if feInlined env && hasInlineTick (functionBody fn) then canonicalizeBody env (functionBody fn) else pure (functionBody fn)
  floated <- floatProducer env (countUses exposed) exposed
  let scope0 = M.fromList [(binderId b, b) | b <- functionParameters fn ++ allBinders floated]
  folded <- goFuse env scope0 floated
  let scope1 = M.fromList [(binderId b, b) | b <- functionParameters fn ++ allBinders folded]
  crossed <- goCross env scope1 folded
  let scope2 = M.fromList [(binderId b, b) | b <- functionParameters fn ++ allBinders crossed]
  body <- goRange env scope2 crossed
  pure fn {functionBody = body}

hasInlineTick :: Expr -> Bool
hasInlineTick e = case exprNode e of
  Sequence tick _ | EntryTick <- exprNode (unNote tick) -> True
  _ -> or (getConst (mapChildrenM (Const . (: []) . hasInlineTick) e))

markChanged :: FusionM ()
markChanged = modify (\(Build n cs ns v _) -> Build n cs ns v True)

-- Checked inlining retains strict argument lets, function-clause aliases
-- and entry ticks. Remove only identity aliases; keep the tick as a Unit
-- binding so site prefixes preserve it when a surrounding chain fuses.
canonicalizeBody :: FusionEnv -> Expr -> FusionM Expr
canonicalizeBody env e = mapChildrenM (canonicalizeBody env) e >>= \x -> case exprNode x of
  Let b rhs body | Var (Local uid) <- exprNode (unNote rhs) -> do
    markChanged
    canonicalizeBody env (renameUses (M.singleton (binderId b) uid) body)
  MatchTail (FunctionMatch _) args [Alternative pats [] body] _
    | length args == length pats, Just pairs <- traverse alias (zip pats args) -> do
        markChanged
        canonicalizeBody env (renameUses (M.fromList pairs) body)
  Sequence tick body | EntryTick <- exprNode (unNote tick) -> do
    (label, ns) <- freshFusionId env 1
    let b = Binder (BinderId ns 0) (targetName (CodeTarget label) ++ ".$tick")
              (Forall [] [] (TC "Unit")) (linShapeT (feLinears env) (TC "Unit"))
    markChanged
    pure (F.generated (feLinears env) x (exprType body) (Let b tick body))
  _ -> pure x
  where
    alias (p, a) = case (patNode p, exprNode (unNote a)) of
      (Bind b, Var (Local uid)) -> Just (binderId b, uid)
      _ -> Nothing

-- Float single-use let-bound producers to their use position before the
-- site walk: the producer's evaluation then moves across only movable
-- work (FusionPolicy-safe, or a bare function value, whose body runs
-- only when a combinator calls it), so the float is observationally
-- equivalent even when the later composition declines. Directly nested
-- sites, chained bindings and uses under arbitrary expressions (a
-- `print (sum r)`) all reduce to the same nested spine afterwards.
floatProducer :: FusionEnv -> M.Map BinderId Int -> Expr -> FusionM Expr
floatProducer env counts e = mapChildrenM (floatProducer env counts) e >>= floatHere
  where
    floatHere expr = case exprNode (unNote expr) of
      Let b rhs rest
        | Just (Site _ kind _ _ _) <- matchSite (feSafety env) rhs, kind `elem` [KRange, KMap, KFilter]
        -- A binder's occurrences cannot leave its binding's scope; this
        -- function count includes ordinary uses and closure captures.
        , M.lookup (binderId b) counts == Just 1
        , Just rest' <- tryFloat env (binderId b) rhs rest
        , not (occurs (binderId b) rest') -> do
            markChanged
            floatProducer env counts rest'
      _ -> pure expr

-- Replace binder uid's single occurrence with the producer. Only
-- positions that always run are entered, so the producer still runs
-- exactly when it ran before; children are visited in evaluation order
-- and the producer may move behind earlier siblings only while they are
-- movable. A use under a lambda, a capture list, a match, a conditional
-- branch (if, and, or), the body of a refutable pattern binding, the
-- right side of a result pipeline or an update branch refuses the float,
-- as does every node not listed here.
tryFloat :: FusionEnv -> BinderId -> Expr -> Expr -> Maybe Expr
tryFloat env uid producer e = case exprNode e of
  Note x -> (\x' -> e {exprNode = Note x'}) <$> tryFloat env uid producer x
  Var (Local u) | u == uid -> Just producer
  If c t f
    | uses t || uses f -> Nothing
    | otherwise -> (\c' -> e {exprNode = If c' t f}) <$> tryFloat env uid producer c
  LetPattern p _ body
    | uses body && not (irrefutablePat p) -> Nothing
    | otherwise -> inOrder
  ResultPipe x rest
    | uses rest -> Nothing
    | otherwise -> (\x' -> e {exprNode = ResultPipe x' rest}) <$> tryFloat env uid producer x
  PlannedUpdate x plan
    | occurs uid x && occurrences uid x == occurrences uid e ->
        (\x' -> e {exprNode = PlannedUpdate x' plan}) <$> tryFloat env uid producer x
    | otherwise -> Nothing
  CodeCall _ captures _ | uid `elem` captures -> Nothing
  JoinCall _ captures _ | uid `elem` captures -> Nothing
  node | alwaysRunsNode node -> inOrder
  _ -> Nothing
  where
    uses = occurs uid
    inOrder = fst <$> runStateT (mapChildrenM child e) True
    child x = do
      ok <- get
      x' <- if uses x
              then if ok then maybe (lift Nothing) pure (tryFloat env uid producer x)
                   else lift Nothing
              else pure x
      put (ok && isMovable env x)
      pure x'

-- strict nodes whose children all run, in order
alwaysRunsNode :: Node -> Bool
alwaysRunsNode node = case node of
  Apply {} -> True; Let {} -> True; LetRec {} -> True; Sequence {} -> True
  Construct {} -> True; TupleValue {} -> True; ListValue {} -> True; RecordValue {} -> True
  RecordField {} -> True; RecordUpdate {} -> True; BoolTest {} -> True
  CodeCall {} -> True; JoinCall {} -> True
  _ -> False

irrefutablePat :: Pattern -> Bool
irrefutablePat p = case patNode p of
  Bind _ -> True; Wildcard -> True; RecordPattern _ -> True
  TuplePattern ps -> all irrefutablePat ps
  _ -> False

-- Strict evidence: the floated producer may itself trap (a division
-- callback), so moving it past a sibling that can overflow would change
-- which error the program reports. Only trap-free work is crossed.
isMovable :: FusionEnv -> Expr -> Bool
isMovable env e = case exprNode (unNote e) of
  ClosureValue {} -> True
  Var (Global _ _) -> True
  _ -> case applicationSpine (unNote e) of
    (head', args) | Var (Global name _) <- exprNode (unNote head'), underApplied (feSnapshot env) name args -> all (isMovable env) args
    _ -> Safety.unsafeExpressionStrict (feSafety env) e == Nothing

-- A partial application only allocates the function value; the body or
-- primitive runs when a combinator saturates it, an interleaving the
-- composition rules already rule on. Saturated calls keep FusionSafety's
-- judgment (an unknown or exact-arity call is not movable by itself).
underApplied :: Catalog -> String -> [Expr] -> Bool
underApplied snapshot name args
  | Just (Template _ ps _ _ _) <- M.lookup (RootTarget name) (catalogTemplates snapshot) = length args < length ps
  | Just arity <- safePrimitiveArity name = name `elem` safePrimitives && length args < arity
  | otherwise = False

goFuse :: FusionEnv -> M.Map BinderId Binder -> Expr -> FusionM Expr
goFuse env scope e = mapChildrenM (goFuse env scope) e >>= \e' -> case matchSite (feSafety env) e' of
  Nothing -> pure e'
  Just s -> do
    rewritten <- fuseSite env scope s
    maybe (pure e') (goFuse env scope) rewritten

goCross :: FusionEnv -> M.Map BinderId Binder -> Expr -> FusionM Expr
goCross env scope e = mapChildrenM (goCross env scope) e >>= \e' -> case matchSite (feSafety env) e' of
  Nothing -> pure e'
  Just s -> do
    rewritten <- fuseCross env scope s
    maybe (pure e') (goCross env scope) rewritten

goRange :: FusionEnv -> M.Map BinderId Binder -> Expr -> FusionM Expr
goRange env scope e = mapChildrenM (goRange env scope) e >>= \e' -> case matchSite (feSafety env) e' of
  Nothing -> pure e'
  Just s -> do
    rewritten <- fuseRange env scope s
    pure (maybe e' id rewritten)

globalName :: Expr -> String
globalName e = case exprNode (unNote e) of Var (Global n _) -> n; _ -> ""

baseName :: String -> String
baseName = takeWhile (/= '@')

moduleHash :: String -> String
moduleHash name = case dropWhile (/= '@') name of '@' : h -> h; _ -> ""

kindOf :: String -> Maybe Kind
kindOf name = case baseName name of
  "fold" -> Just KFold; "map" -> Just KMap; "filter" -> Just KFilter
  "mapFilter" -> Just KMapFilter; "filterMapped" -> Just KFilterMapped
  "mapRange" -> Just KMapRange; "lengthRange" -> Just KLengthRange
  "buildRange" -> Just KBuildRange
  "sum" -> Just KSum; "product" -> Just KProduct; "length" -> Just KLength
  "range" -> Just KRange
  _ -> Nothing

matchSite :: Safety.Safety -> Expr -> Maybe Site
matchSite safety e = peel [] e
  where
    peel prefix old = case exprNode (unNote old) of
      Let b rhs rest | Safety.unsafeExpressionStrict safety rhs == Nothing -> peel (prefix ++ [(b, rhs)]) rest
      _ -> case applicationSpine old of
        (head', args) | Var (Global name _) <- exprNode head' -> case (kindOf name, args) of
          (Just KFold, [_, _, _]) -> Just (Site e KFold head' args prefix)
          (Just KMap, [_, _]) -> Just (Site e KMap head' args prefix)
          (Just KFilter, [_, _]) -> Just (Site e KFilter head' args prefix)
          (Just KMapFilter, [_, _, _]) -> Just (Site e KMapFilter head' args prefix)
          (Just KFilterMapped, [_, _, _]) -> Just (Site e KFilterMapped head' args prefix)
          (Just KSum, [_]) -> Just (Site e KSum head' args prefix)
          (Just KProduct, [_]) -> Just (Site e KProduct head' args prefix)
          (Just KLength, [_]) -> Just (Site e KLength head' args prefix)
          (Just KRange, [_, _]) -> Just (Site e KRange head' args prefix)
          _ -> Nothing
        _ -> Nothing

lookupTemplates :: FusionEnv -> FusionM (Target -> Maybe Template)
lookupTemplates env = gets (\(Build _ added _ _ _) -> F.lookupTemplate (feSnapshot env) added)

lookupTemplate :: FusionEnv -> Target -> FusionM (Maybe Template)
lookupTemplate env key = ($ key) <$> lookupTemplates env

safeTarget :: FusionEnv -> Target -> FusionM (Maybe Safety.Reason)
safeTarget env key = do
  Build _ added _ _ _ <- get
  pure $ case key of
    CodeTarget label | M.member label added -> Nothing
    _ -> Safety.unsafeTarget (feSafety env) key

-- a callback this pass generated was admitted with ordinary evidence only
safeTargetStrict :: FusionEnv -> Target -> FusionM (Maybe Safety.Reason)
safeTargetStrict env key = do
  Build _ added _ _ _ <- get
  pure $ case key of
    CodeTarget label | M.member label added -> Just (Safety.Unsupported "a callback generated by fusion")
    _ -> Safety.unsafeTargetStrict (feSafety env) key

lookupCallback :: FusionEnv -> Int -> M.Map BinderId Binder -> Expr -> FusionM (Maybe Callback)
lookupCallback env arity scope expr =
  (\lt -> F.callbackFor (feLinears env) (feAliases env) lt arity scope expr) <$> lookupTemplates env

fuseSite :: FusionEnv -> M.Map BinderId Binder -> Site -> FusionM (Maybe Expr)
fuseSite env scope (Site old kind head' args prefix) = case (kind, args) of
  (KFold, [f, z, src]) -> foldWith env scope old head' f z src prefix
  (KSum, [src]) -> expandFold env scope old "sum" head' src prefix
  (KProduct, [src]) -> expandFold env scope old "product" head' src prefix
  (KLength, [src]) -> lengthWith env scope old head' src prefix
  (KMap, [f, src]) -> transformWith env scope old KMap head' f src prefix
  (KFilter, [p, src]) -> transformWith env scope old KFilter head' p src prefix
  _ -> pure Nothing

-- sum/product are one-line fold wrappers; splice the checked body (its
-- +/* closure included) instead of synthesizing primitive callbacks.
expandFold :: FusionEnv -> M.Map BinderId Binder -> Expr -> String -> Expr -> Expr -> [(Binder, Expr)] -> FusionM (Maybe Expr)
expandFold env scope old which head' src prefix
  | Just _ <- matchSite (feSafety env) src = do
      verifiedWrapper <- verifiedCombinator env (globalName head') (if which == "sum" then KSum else KProduct)
      if not verifiedWrapper then pure Nothing else do
        source <- lookupTemplate env (RootTarget (which ++ "@" ++ moduleHash (globalName head')))
        case source of
          Just (Template [] [param] body _ EntryCode) ->
            case functionClause (feSafety env) [param] body of
              Just ([param'], body') -> case applicationSpine (stripSafe (feSafety env) body') of
                (h, [f, z, v]) | kindOf (globalName h) == Just KFold, isLocalOf param' v ->
                  fuseSite env scope (Site old KFold h [f, z, src] prefix)
                _ -> pure Nothing
              _ -> pure Nothing
          _ -> pure Nothing
  | otherwise = pure Nothing

foldWith :: FusionEnv -> M.Map BinderId Binder -> Expr -> Expr -> Expr -> Expr -> Expr -> [(Binder, Expr)] -> FusionM (Maybe Expr)
foldWith env scope old head' f z src prefix = do
  foldOk <- verifiedCombinator env (globalName head') KFold
  if not foldOk then pure Nothing else case matchSite (feSafety env) src of
    Just (Site _ KRange rh [a, b] innerPrefix) -> do
      rangeOk <- verifiedCombinator env (globalName rh) KRange
      if not rangeOk then pure Nothing else do
        -- The fold callback needs no safety evidence here: the only
        -- producer-side effect is range's own admitted Int overflow.
        let accTy = exprType old
            intTy = TC "Int"
            ty = TFn (TFn accTy (TFn intTy accTy)) (TFn accTy (TFn intTy (TFn intTy accTy)))
            fr = F.generated (feLinears env) old ty (Var (Global ("foldRange@" ++ moduleHash (globalName rh)) (Forall [] [] ty)))
            call = foldl (F.apply (feLinears env) old) fr [f, z, a, b]
        markChanged
        pure (Just (foldr (F.bind (feLinears env) old) call (prefix ++ innerPrefix)))
    Just (Site _ KMap mh [g, src'] innerPrefix) ->
      composeTwo env scope old KFold head' f (Just z) mh g src' (prefix ++ innerPrefix) FoldMap
    Just (Site _ KFilter ph [p, src'] innerPrefix) ->
      composeTwo env scope old KFold head' f (Just z) ph p src' (prefix ++ innerPrefix) FoldFilter
    _ -> pure Nothing

lengthWith :: FusionEnv -> M.Map BinderId Binder -> Expr -> Expr -> Expr -> [(Binder, Expr)] -> FusionM (Maybe Expr)
lengthWith env scope old head' src prefix = do
  lenOk <- verifiedCombinator env (globalName head') KLength
  if not lenOk then pure Nothing else case matchSite (feSafety env) src of
    Just (Site _ KRange rh [a, b] innerPrefix) -> do
      rangeOk <- verifiedCombinator env (globalName rh) KRange
      let lrName = "lengthRange@" ++ moduleHash (globalName rh)
      lrOk <- verifiedCombinator env lrName KLengthRange
      if not (rangeOk && lrOk) then pure Nothing else do
        let intTy = TC "Int"
            ty = TFn intTy (TFn intTy intTy)
            lrSc = M.findWithDefault (Forall [] [] ty) lrName (catalogSchemas (feSnapshot env))
            lr = F.generated (feLinears env) old ty (Var (Global lrName lrSc))
            call = foldl (F.apply (feLinears env) old) lr [a, b]
        markChanged
        pure (Just (foldr (F.bind (feLinears env) old) call (prefix ++ innerPrefix)))
    Just (Site _ KMap mh [f, src'] innerPrefix) -> do
      mapOk <- verifiedCombinator env (globalName mh) KMap
      if not mapOk then pure Nothing else do
        let prefixes = prefix ++ innerPrefix
            scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
        checked <- checkSingleCallback env scope' (globalName head') f LengthMap
        case checked of
          Nothing -> pure Nothing
          Just _ -> do
            let ty = TFn (exprType src') (TC "Int")
                lnName = globalName head'
                lnSc = M.findWithDefault (Forall [] [] ty) lnName (catalogSchemas (feSnapshot env))
                ln = F.generated (feLinears env) head' ty (Var (Global lnName lnSc))
                call = F.apply (feLinears env) old ln src'
            markChanged
            pure (Just (foldr (F.bind (feLinears env) old) call prefixes))
    Just (Site _ KFilter ph [p, src'] innerPrefix) -> do
      filterOk <- verifiedCombinator env (globalName ph) KFilter
      let foldName = "fold@" ++ moduleHash (globalName head')
      foldOk <- verifiedCombinator env foldName KFold
      if not (filterOk && foldOk) then pure Nothing else do
        let prefixes = prefix ++ innerPrefix
            scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
        checked <- checkSingleCallback env scope' (globalName head') p LengthFilter
        case checked of
          Nothing -> pure Nothing
          Just cb -> Just <$> buildLengthFilter env old foldName src' cb prefixes
    _ -> pure Nothing

transformWith :: FusionEnv -> M.Map BinderId Binder -> Expr -> Kind -> Expr -> Expr -> Expr -> [(Binder, Expr)] -> FusionM (Maybe Expr)
transformWith env scope old kind head' f src prefix = case matchSite (feSafety env) src of
  Just (Site _ KMap mh [g, src'] innerPrefix) | kind == KMap ->
    composeTwo env scope old KMap head' f Nothing mh g src' (prefix ++ innerPrefix) MapMap
  Just (Site _ KFilter ph [q, src'] innerPrefix) | kind == KFilter ->
    composeTwo env scope old KFilter head' f Nothing ph q src' (prefix ++ innerPrefix) FilterFilter
  _ -> pure Nothing

-- Cross-kind map/filter composition on remaining list-producing chains.
fuseCross :: FusionEnv -> M.Map BinderId Binder -> Site -> FusionM (Maybe Expr)
fuseCross env scope (Site old kind head' [f, src] prefix) = case (kind, matchSite (feSafety env) src) of
  (KMap, Just (Site _ KFilter ph [p, src'] innerPrefix)) -> do
    outerOk <- verifiedCombinator env (globalName head') KMap
    innerOk <- verifiedCombinator env (globalName ph) KFilter
    let mfName = "mapFilter@" ++ moduleHash (globalName head')
    mfOk <- verifiedCombinator env mfName KMapFilter
    if not (outerOk && innerOk && mfOk) then pure Nothing else do
      let prefixes = prefix ++ innerPrefix
          scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
      checked <- checkTwoCallbacks env scope' f p MapFilter
      case checked of
        Nothing -> pure Nothing
        Just _ -> do
          let ty = TFn (exprType f) (TFn (exprType p) (TFn (exprType src') (exprType old)))
              mfSc = M.findWithDefault (Forall [] [] ty) mfName (catalogSchemas (feSnapshot env))
              mf = F.generated (feLinears env) old ty (Var (Global mfName mfSc))
              call = foldl (F.apply (feLinears env) old) mf [f, p, src']
          markChanged
          pure (Just (foldr (F.bind (feLinears env) old) call prefixes))
  (KFilter, Just (Site _ KMap mh [g, src'] innerPrefix)) -> do
    outerOk <- verifiedCombinator env (globalName head') KFilter
    innerOk <- verifiedCombinator env (globalName mh) KMap
    let fmName = "filterMapped@" ++ moduleHash (globalName head')
    fmOk <- verifiedCombinator env fmName KFilterMapped
    if not (outerOk && innerOk && fmOk) then pure Nothing else do
      let prefixes = prefix ++ innerPrefix
          scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
      checked <- checkTwoCallbacks env scope' f g FilterMap
      case checked of
        Nothing -> pure Nothing
        Just _ -> do
          let ty = TFn (exprType f) (TFn (exprType g) (TFn (exprType src') (exprType old)))
              fmSc = M.findWithDefault (Forall [] [] ty) fmName (catalogSchemas (feSnapshot env))
              fm = F.generated (feLinears env) old ty (Var (Global fmName fmSc))
              call = foldl (F.apply (feLinears env) old) fm [f, g, src']
          markChanged
          pure (Just (foldr (F.bind (feLinears env) old) call prefixes))
  _ -> pure Nothing
fuseCross _ _ _ = pure Nothing

-- Producer-only map over range (after consumer and cross-transformer passes).
fuseRange :: FusionEnv -> M.Map BinderId Binder -> Site -> FusionM (Maybe Expr)
fuseRange env scope (Site old KMap head' [f, src] prefix) = case matchSite (feSafety env) src of
  Just (Site _ KRange rh [a, b] innerPrefix) -> do
    mapOk <- verifiedCombinator env (globalName head') KMap
    rangeOk <- verifiedCombinator env (globalName rh) KRange
    let mrName = "mapRange@" ++ moduleHash (globalName rh)
    mrOk <- verifiedCombinator env mrName KMapRange
    if not (mapOk && rangeOk && mrOk) then pure Nothing else do
      let prefixes = prefix ++ innerPrefix
          scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
      checked <- checkSingleCallback env scope' (globalName head') f MapRange
      let hash = moduleHash (globalName rh)
          forward = "mapRangeForward@" ++ hash
      forwardOk <- case checked of
        Nothing | not (null hash), moduleHash (globalName head') == hash ->
          verifiedCombinator env forward KForward
        _ -> pure False
      let target = case checked of
            Just _ -> Just mrName
            Nothing | forwardOk -> Just forward
            _ -> Nothing
      case target of
        Nothing -> pure Nothing
        Just name -> do
          let intTy = TC "Int"
              ty = TFn (exprType f) (TFn intTy (TFn intTy (exprType old)))
              mrSc = M.findWithDefault (Forall [] [] ty) name (catalogSchemas (feSnapshot env))
              mr = F.generated (feLinears env) old ty (Var (Global name mrSc))
              call = foldl (F.apply (feLinears env) old) mr [f, a, b]
          markChanged
          pure (Just (foldr (F.bind (feLinears env) old) call prefixes))
  _ -> pure Nothing
fuseRange env scope (Site old kind head' args prefix)
  | kind `elem` [KFilter, KMapFilter, KFilterMapped]
  , not (null args)
  , Just (Site _ KRange rh [a, b] innerPrefix) <- matchSite (feSafety env) (last args) = do
      outerOk <- verifiedCombinator env (globalName head') kind
      rangeOk <- verifiedCombinator env (globalName rh) KRange
      let brName = "buildRange@" ++ moduleHash (globalName rh)
      buildOk <- verifiedCombinator env brName KBuildRange
      if not (outerOk && rangeOk && buildOk) then pure Nothing else do
        let prefixes = prefix ++ innerPrefix
            scope' = foldl (\s (binder, _) -> M.insert (binderId binder) binder s) scope prefixes
        checked <- case (kind, init args) of
          (KFilter, [p]) -> fmap (fmap (: [])) (checkSingleCallback env scope' (globalName head') p FilterRange)
          (KMapFilter, [f, p]) -> fmap (fmap (\(x, y) -> [x, y])) (checkTwoCallbacks env scope' f p MapFilter)
          (KFilterMapped, [p, f]) -> fmap (fmap (\(x, y) -> [x, y])) (checkTwoCallbacks env scope' p f FilterMap)
          _ -> pure Nothing
        case checked of
          Nothing -> pure Nothing
          Just callbacks -> Just <$> buildRangeBuilder env old kind brName a b callbacks prefixes
fuseRange _ _ _ = pure Nothing

-- length after map never calls the callback. The Int-overflow relaxation
-- lets fusion move where an overflow traps, never drop it, so that rule
-- takes the strict (no overflow) evidence. (mapRange calls its callback
-- from the top of the range down: an overflow still traps, at another
-- element, which is the relaxation; docs/2026-11-02-LIST-FUSION-TRAP-SAFETY.md.)
checkSingleCallback :: FusionEnv -> M.Map BinderId Binder -> String -> Expr -> Composition -> FusionM (Maybe Callback)
checkSingleCallback env scope' outerName innerCb composition = do
  ic <- lookupCallback env 1 scope' innerCb
  let strict = composition == LengthMap
      capture = if strict then Safety.unsafeExpressionStrict (feSafety env) else Safety.unsafeExpression (feSafety env)
  case ic of
    Just b@(Callback innerKey _ bc _ _) -> do
      g <- if strict then safeTargetStrict env innerKey else safeTarget env innerKey
      let refusal = case g of
            Just why -> Just (CallbackEffect (targetName innerKey) why)
            _ | any ((/= Nothing) . capture . fst) bc -> Just CaptureEffect
              | length bc > 7 -> Just CaptureBudget
              | otherwise -> Nothing
      case refusal of
        Just why -> do
          modify (\(Build n cs ns v ch) -> Build n cs (ListNote (feOwner env) (compositionName composition) outerName (targetName innerKey) why : ns) v ch)
          pure Nothing
        Nothing -> pure (Just b)
    _ -> pure Nothing

checkTwoCallbacks :: FusionEnv -> M.Map BinderId Binder -> Expr -> Expr -> Composition -> FusionM (Maybe (Callback, Callback))
checkTwoCallbacks env scope' outerCb innerCb composition = do
  oc <- lookupCallback env 1 scope' outerCb
  ic <- lookupCallback env 1 scope' innerCb
  case (oc, ic) of
    (Just a@(Callback outerKey _ ac _ _), Just b@(Callback innerKey _ bc _ _)) -> do
      g <- safeTarget env innerKey
      f <- safeTarget env outerKey
      let refusal = case (g, f) of
            (Just why, _) -> Just (CallbackEffect (targetName innerKey) why)
            (_, Just why) -> Just (CallbackEffect (targetName outerKey) why)
            _ | any ((/= Nothing) . Safety.unsafeExpression (feSafety env) . fst) (ac ++ bc) -> Just CaptureEffect
              | length ac + length bc > 7 -> Just CaptureBudget
              | otherwise -> Nothing
      case refusal of
        Just why -> do
          modify (\(Build n cs ns v ch) -> Build n cs (ListNote (feOwner env) (compositionName composition) (targetName outerKey) (targetName innerKey) why : ns) v ch)
          pure Nothing
        Nothing -> pure (Just (a, b))
    _ -> pure Nothing

composeTwo :: FusionEnv -> M.Map BinderId Binder -> Expr -> Kind -> Expr -> Expr -> Maybe Expr -> Expr -> Expr -> Expr -> [(Binder, Expr)] -> Composition -> FusionM (Maybe Expr)
composeTwo env scope old consumerKind consumerHead outerCb seed innerHead innerCb innerSrc prefixes composition = do
  outerOk <- verifiedCombinator env (globalName consumerHead) consumerKind
  innerOk <- verifiedCombinator env (globalName innerHead) (case composition of FoldMap -> KMap; FoldFilter -> KFilter; MapMap -> KMap; FilterFilter -> KFilter; _ -> KMap)
  if not (outerOk && innerOk) then pure Nothing else do
    let scope' = foldl (\s (b, _) -> M.insert (binderId b) b s) scope prefixes
        arity = case consumerKind of KFold -> 2; _ -> 1
    oc <- lookupCallback env arity scope' outerCb
    ic <- lookupCallback env 1 scope' innerCb
    case (oc, ic) of
      (Just a@(Callback outerKey _ ac _ _), Just b@(Callback innerKey _ bc _ _)) -> do
        g <- safeTarget env innerKey
        f <- safeTarget env outerKey
        let refusal = case (g, f) of
              (Just why, _) -> Just (CallbackEffect (targetName innerKey) why)
              (_, Just why) -> Just (CallbackEffect (targetName outerKey) why)
              _ | any ((/= Nothing) . Safety.unsafeExpression (feSafety env) . fst) (ac ++ bc) -> Just CaptureEffect
                | length ac + length bc > 7 -> Just CaptureBudget
                | otherwise -> Nothing
        case refusal of
          Just why -> do
            modify (\(Build n cs ns v ch) -> Build n cs (ListNote (feOwner env) (compositionName composition) (targetName outerKey) (targetName innerKey) why : ns) v ch)
            pure Nothing
          Nothing -> Just <$> buildComposite env old consumerHead seed innerSrc a b composition prefixes
      _ -> pure Nothing

targetName :: Target -> String
targetName (RootTarget n) = n
targetName (CodeTarget (CodeId n)) = n

compositionName :: Composition -> String
compositionName FoldMap = "fold after map"
compositionName FoldFilter = "fold after filter"
compositionName MapMap = "map after map"
compositionName FilterFilter = "filter after filter"
compositionName MapFilter = "map after filter"
compositionName FilterMap = "filter after map"
compositionName LengthMap = "length after map"
compositionName LengthFilter = "length after filter"
compositionName MapRange = "map after range"
compositionName FilterRange = "filter after range"

-- The synthesized step owns no mutable cursor: it either constructs a
-- fresh cons or passes the accumulator through. Each mapped value is
-- evaluated once, including when both the predicate and result use it.
buildRangeBuilder :: FusionEnv -> Expr -> Kind -> String -> Expr -> Expr -> [Callback] -> [(Binder, Expr)] -> FusionM Expr
buildRangeBuilder env old kind buildName lo hi callbacks prefixes = do
  let linears = feLinears env
      values = concat [cs | Callback _ _ cs _ _ <- callbacks]
      count = length values
      intTy = TC "Int"
      listTy = exprType old
  (label, ns) <- freshFusionId env (2 * count + length prefixes + 3)
  let spelling i = targetName (CodeTarget label) ++ ".$" ++ show i
      make i scheme = Binder (BinderId ns i) (spelling i) scheme
        (linShapeT linears (case scheme of Forall _ _ ty -> ty))
      caps = zipWith (\i (_, scheme) -> make i scheme) [0 ..] values
      lane = make count (Forall [] [] intTy)
      acc = make (count + 1) (Forall [] [] listTy)
      x = F.local linears old lane
      z = F.local linears old acc
      cons y = F.generated linears old listTy (Construct "Cons" [y, z])
      choose test y = F.generated linears old listTy (If test (cons y) z)
      call cb cs = F.invoke linears old cb cs
      body = case callbacks of
        [p] -> choose (call p caps [x]) x
        [first@(Callback _ _ firstCaps _ _), second] ->
          let (cs1, cs2) = splitAt (length firstCaps) caps
           in case kind of
                KMapFilter -> choose (call second cs2 [x]) (call first cs1 [x])
                KFilterMapped ->
                  let y = call second cs2 [x]
                      mapped = make (count + 2) (Forall [] [] (exprType y))
                   in F.bind linears old (mapped, y) (choose (call first cs1 [F.local linears old mapped]) (F.local linears old mapped))
                _ -> error "list fusion: unexpected range builder"
        _ -> error "list fusion: unexpected range callbacks"
      code = CodeFunction label ClosureCode caps [lane, acc] body
      staged = F.stageCaptures linears ns spelling (count + 3) values
      stepTy = TFn intTy (TFn listTy listTy)
      closure = F.generated linears old stepTy (ClosureValue label (map fst staged))
      ty = TFn stepTy (TFn intTy (TFn intTy listTy))
      scheme = M.findWithDefault (Forall [] [] ty) buildName (catalogSchemas (feSnapshot env))
      head' = F.generated linears old ty (Var (Global buildName scheme))
      result = foldl (F.apply linears old) head' [closure, lo, hi]
  modify (\(Build n cs notes v _) -> Build n (M.insert label code cs) notes v True)
  pure (foldr (F.bind linears old) result (prefixes ++ concatMap snd staged))

buildLengthFilter :: FusionEnv -> Expr -> String -> Expr -> Callback -> [(Binder, Expr)] -> FusionM Expr
buildLengthFilter env old foldName innerSrc b@(Callback _ _ bc _ _) prefixes = do
  let linears = feLinears env
      count = length bc
  (label, ns) <- freshFusionId env (2 * count + length prefixes + 2)
  let spelling i = targetName (CodeTarget label) ++ ".$" ++ show i
      capture i (_, scheme) = Binder (BinderId ns i) (spelling i) scheme
        (linShapeT linears (case scheme of Forall _ _ ty -> ty))
      capsB = zipWith capture [0 ..] bc
      elementTy = case exprType innerSrc of
        TAp (TC "List") element -> element
        _ -> error "list fusion: source lost its checked List type"
      intTy = TC "Int"
      lane = Binder (BinderId ns count) (spelling count) (Forall [] [] elementTy) (linShapeT linears elementTy)
      laneVar = F.local linears old lane
      acc = Binder (BinderId ns (count + 1)) (spelling (count + 1)) (Forall [] [] intTy) (linShapeT linears intTy)
      plusTy = TFn intTy (TFn intTy intTy)
      plusSc = M.findWithDefault (Forall [] [] plusTy) "+" (catalogSchemas (feSnapshot env))
      plusFn = F.generated linears old plusTy (Var (Global "+" plusSc))
      inc = F.apply linears old (F.apply linears old plusFn (F.local linears old acc)) (F.generated linears old intTy (IntValue 1))
      body = F.generated linears old intTy (If (F.invoke linears old b capsB [laneVar]) inc (F.local linears old acc))
      params = [acc, lane]
      code = CodeFunction label ClosureCode capsB params body
      staged = F.stageCaptures linears ns spelling (count + 2) bc
      closureTy = foldr (TFn . binderType) intTy params
      closure = F.generated linears old closureTy (ClosureValue label (map fst staged))
      zero = F.generated linears old intTy (IntValue 0)
      args = [closure, zero, innerSrc]
      headTy = foldr (TFn . exprType) intTy args
      foldSc = M.findWithDefault (Forall [] [] headTy) foldName (catalogSchemas (feSnapshot env))
      head' = F.generated linears old headTy (Var (Global foldName foldSc))
      result = foldl (F.apply linears old) head' args
      renamed = [(binder {binderName = spelling (2 * count + 2 + i)}, rhs) | (i, (binder, rhs)) <- zip [0 ..] prefixes]
  modify (\(Build n cs notes v _) -> Build n (M.insert label code cs) notes v True)
  pure (foldr (F.bind linears old) result (renamed ++ concatMap snd staged))

buildComposite :: FusionEnv -> Expr -> Expr -> Maybe Expr -> Expr -> Callback -> Callback -> Composition -> [(Binder, Expr)] -> FusionM Expr
buildComposite env old consumerHead seed innerSrc a@(Callback _ _ ac _ _) b@(Callback _ _ bc _ _) composition prefixes = do
  let linears = feLinears env
      values = ac ++ bc
      count = length values
  (label, ns) <- freshFusionId env (2 * count + length prefixes + 2)
  let spelling i = targetName (CodeTarget label) ++ ".$" ++ show i
      capture i (_, scheme) = Binder (BinderId ns i) (spelling i) scheme
        (linShapeT linears (case scheme of Forall _ _ ty -> ty))
      caps = zipWith capture [0 ..] values
      capsA = take (length ac) caps
      capsB = drop (length ac) caps
      elementTy = case exprType innerSrc of
        TAp (TC "List") element -> element
        _ -> error "list fusion: source lost its checked List type"
      lane = Binder (BinderId ns count) (spelling count) (Forall [] [] elementTy) (linShapeT linears elementTy)
      laneVar = F.local linears old lane
      accTy = case seed of Just z -> exprType z; Nothing -> error "list fusion: fold composition without a seed"
      acc = Binder (BinderId ns (count + 1)) (spelling (count + 1)) (Forall [] [] accTy) (linShapeT linears accTy)
      (params, body) = case composition of
        MapMap -> ([lane], F.invoke linears old a capsA [F.invoke linears old b capsB [laneVar]])
        FilterFilter -> ([lane], F.generated linears old (TC "Bool")
          (If (F.invoke linears old b capsB [laneVar]) (F.invoke linears old a capsA [laneVar]) (F.generated linears old (TC "Bool") (BoolValue False))))
        FoldMap -> ([acc, lane], F.invoke linears old a capsA [F.local linears old acc, F.invoke linears old b capsB [laneVar]])
        FoldFilter -> ([acc, lane], F.generated linears old (exprType old)
          (If (F.invoke linears old b capsB [laneVar]) (F.invoke linears old a capsA [F.local linears old acc, laneVar]) (F.local linears old acc)))
        _ -> error "list fusion: unexpected composite rule"
      code = CodeFunction label ClosureCode caps params body
      staged = F.stageCaptures linears ns spelling (count + 2) values
      closureTy = foldr (TFn . binderType) (exprType body) params
      closure = F.generated linears old closureTy (ClosureValue label (map fst staged))
      args = closure : maybe [] (: []) seed ++ [innerSrc]
      headTy = foldr (TFn . exprType) (exprType old) args
      head' = F.generated linears consumerHead headTy (exprNode consumerHead)
      result = foldl (F.apply linears old) head' args
      renamed = [(binder {binderName = spelling (2 * count + 2 + i)}, rhs) | (i, (binder, rhs)) <- zip [0 ..] prefixes]
  modify (\(Build n cs notes v _) -> Build n (M.insert label code cs) notes v True)
  pure (foldr (F.bind linears old) result (renamed ++ concatMap snd staged))

freshFusionId :: FusionEnv -> Int -> FusionM (CodeId, Namespace)
freshFusionId env count = do
  Build serial codes notes v ch <- get
  let (label, ns, next) = F.freshComposite "listfusion" (feSnapshot env) (feNamespace env) (feOwner env) count serial
  put (Build next codes notes v ch)
  pure (label, ns)

-- Shape verification: a same-named user combinator must not fuse. The
-- wrapper bodies and their workers are matched structurally against
-- std/list's definitions; the result is cached per global name.
verifiedCombinator :: FusionEnv -> String -> Kind -> FusionM Bool
verifiedCombinator env name kind = do
  Build _ _ _ cache _ <- get
  case M.lookup name cache of
    Just ok -> pure ok
    Nothing -> do
      source <- lookupTemplate env (RootTarget name)
      let ok = maybe False (checkCombinatorShape (feReverses env) (feSnapshot env) (feSafety env) kind) source
      modify (\(Build n cs ns v ch) -> Build n cs ns (M.insert name ok v) ch)
      pure ok

isLocalOf :: Binder -> Expr -> Bool
isLocalOf b e = case exprNode (unNote e) of Var (Local uid) -> uid == binderId b; _ -> False

stripSafe :: Safety.Safety -> Expr -> Expr
stripSafe safety e = case exprNode (unNote e) of
  Let _ rhs rest | Safety.unsafeExpression safety rhs == Nothing -> stripSafe safety rest
  _ -> unNote e

-- Catalog recognition may ignore harmless clause aliases/ticks, but a
-- replacement target must not hide an overflowing let in those prefixes.
-- The generated builder's argument order and body are otherwise exact.
strictLets :: Safety.Safety -> Expr -> Bool
strictLets safety e = (case exprNode e of
  Let _ rhs _ -> Safety.unsafeExpressionStrict safety rhs == Nothing
  _ -> True) && all (strictLets safety) (children e)

-- A checked function retains its FunctionMatch clause. Validate that it
-- only rebinds the entry parameters, then match the body against those
-- bound identities rather than the outer entry binders.
functionClause :: Safety.Safety -> [Binder] -> Expr -> Maybe ([Binder], Expr)
functionClause safety params body = case exprNode (stripSafe safety body) of
  MatchTail (FunctionMatch _) scruts [Alternative pats [] rhs] _ -> clause scruts pats rhs
  Match (FunctionMatch _) scruts [Alternative pats [] rhs] -> clause scruts pats rhs
  _ -> Nothing
  where
    clause scruts pats rhs
      | length params == length scruts, length params == length pats,
        and (zipWith isLocalOf params scruts) = do
          bs <- mapM bindPattern pats
          pure (bs, unNote rhs)
      | otherwise = Nothing
    bindPattern p = case patNode p of Bind b -> Just b; _ -> Nothing

checkCombinatorShape :: S.Set Target -> Catalog -> Safety.Safety -> Kind -> Template -> Bool
checkCombinatorShape reverses snapshot safety kind (Template [] params body _ EntryCode) = case functionClause safety params body of
  Just (ps, body') -> case kind of
    KFold -> case ps of
      [f, z, xs] -> case applicationSpine (stripSafe safety body') of
        (h, [vf, vz, vxs]) | isLocalOf f vf, isLocalOf z vz, isLocalOf xs vxs ->
          workerShape snapshot safety (globalName h) "foldGo" (foldWorker safety (globalName h))
        _ -> False
      _ -> False
    KMap -> wrapperNil snapshot safety ps body' "mapGo" (mapWorker reverses safety)
    KFilter -> wrapperNil snapshot safety ps body' "filterGo" (const (filterWorker safety))
    KMapFilter -> wrapperNil2 snapshot safety ps body' "mapFilterGo" (mapFilterWorker safety)
    KFilterMapped -> wrapperNil2 snapshot safety ps body' "filterMappedGo" (filterMappedWorker safety)
    KForward -> strictLets safety body && forwardShape reverses snapshot safety ps body'
    KMapRange -> case ps of
      [f, a, b] -> case applicationSpine (stripSafe safety body') of
        (h, [vf, va, vb, vnil]) | isLocalOf f vf, isLocalOf a va, isLocalOf b vb, isNilExpr vnil ->
          workerShape snapshot safety (globalName h) "mapRangeGo" (mapRangeWorker safety (globalName h))
        _ -> False
      _ -> False
    KBuildRange | strictLets safety body -> case ps of
      [f, a, b] -> case applicationSpine (stripSafe safety body') of
        (h, [vf, va, vb, vnil]) | isLocalOf f vf, isLocalOf a va, isLocalOf b vb, isNilExpr vnil ->
          case M.lookup (RootTarget (globalName h)) (catalogTemplates snapshot) of
            Just (Template [] wparams worker _ EntryCode)
              | baseName (globalName h) == "buildRangeGo", strictLets safety worker ->
                maybe False (uncurry (buildRangeWorker safety (globalName h))) (functionClause safety wparams worker)
            _ -> False
        _ -> False
      _ -> False
    KBuildRange -> False
    KLengthRange -> case ps of
      [a, b] -> case applicationSpine (stripSafe safety body') of
        (h, [va, vb, vzero]) | isLocalOf a va, isLocalOf b vb, isIntLiteral vzero ->
          workerShape snapshot safety (globalName h) "lengthRangeGo" (lengthRangeWorker safety)
        _ -> False
      _ -> False
    KRange -> case ps of
      [a, b] -> case applicationSpine (stripSafe safety body') of
        (h, [va, vb, vnil]) | isLocalOf a va, isLocalOf b vb, isNilExpr vnil ->
          workerShape snapshot safety (globalName h) "rangeGo" (rangeWorker safety (globalName h))
        _ -> False
      _ -> False
    KLength -> case ps of
      [xs] -> case applicationSpine (stripSafe safety body') of
        (h, [vxs, vzero]) | isLocalOf xs vxs, isIntLiteral vzero ->
          workerShape snapshot safety (globalName h) "lengthGo" (lengthWorker safety)
        _ -> False
      _ -> False
    KSum -> sumProductShape safety ps body'
    KProduct -> sumProductShape safety ps body'
  Nothing -> False
checkCombinatorShape _ _ _ _ _ = False

-- map f xs = mapGo f xs Nil (filter likewise); the worker carries the
-- semantic evidence, so the wrapper only has to forward its parameters.
wrapperNil :: Catalog -> Safety.Safety -> [Binder] -> Expr -> String -> (String -> [Binder] -> Expr -> Bool) -> Bool
wrapperNil snapshot safety [f, xs] body worker check = case applicationSpine (stripSafe safety body) of
  (h, [vf, vxs, vnil]) | isLocalOf f vf, isLocalOf xs vxs, isNilExpr vnil ->
    workerShape snapshot safety (globalName h) worker (check (globalName h))
  _ -> False
wrapperNil _ _ _ _ _ _ = False

wrapperNil2 :: Catalog -> Safety.Safety -> [Binder] -> Expr -> String -> ([Binder] -> Expr -> Bool) -> Bool
wrapperNil2 snapshot safety [f, g, xs] body worker check = case applicationSpine (stripSafe safety body) of
  (h, [vf, vg, vxs, vnil]) | isLocalOf f vf, isLocalOf g vg, isLocalOf xs vxs, isNilExpr vnil ->
    workerShape snapshot safety (globalName h) worker check
  _ -> False
wrapperNil2 _ _ _ _ _ _ = False

sumProductShape :: Safety.Safety -> [Binder] -> Expr -> Bool
sumProductShape safety [xs] body = case applicationSpine (stripSafe safety body) of
  (h, [_, z, v]) | kindOf (globalName h) == Just KFold, isLocalOf xs v, isIntLiteral z -> True
  _ -> False
sumProductShape _ _ _ = False

isNilExpr :: Expr -> Bool
isNilExpr e = case exprNode (unNote e) of
  Var (Global "Nil" _) -> True
  Construct "Nil" [] -> True
  _ -> False

isIntLiteral :: Expr -> Bool
isIntLiteral e = case exprNode (unNote e) of IntValue _ -> True; _ -> False

workerShape :: Catalog -> Safety.Safety -> String -> String -> ([Binder] -> Expr -> Bool) -> Bool
workerShape snapshot safety name worker check = baseName name == worker && case M.lookup (RootTarget name) (catalogTemplates snapshot) of
  Just (Template [] params body _ EntryCode) -> maybe False (uncurry check) (functionClause safety params body)
  _ -> False

-- foldGo f z xs = case xs of Nil -> z | x::r -> foldGo f (f z x) r
foldWorker :: Safety.Safety -> String -> [Binder] -> Expr -> Bool
foldWorker safety name [f, z, xs] body = case listCase safety body of
  Just (scrut, nilExpr, x, r, consExpr) | isLocalOf xs scrut, isLocalOf z nilExpr ->
    case applicationSpine (stripSafe safety consExpr) of
      (self, [vf, update, vr]) | globalName self == name, isLocalOf f vf, isLocalOf r vr ->
        case applicationSpine (stripSafe safety update) of
          (fu, [uz, ux]) | isLocalOf f fu, isLocalOf z uz, isLocalOf x ux -> True
          _ -> False
      _ -> False
  _ -> False
foldWorker _ _ _ _ = False

-- lengthGo xs n = case xs of Nil -> n | _::r -> lengthGo r (n + 1)
lengthWorker :: Safety.Safety -> [Binder] -> Expr -> Bool
lengthWorker safety [xs, n] body = case listTailCase safety body of
  Just (scrut, nilExpr, r, consExpr) | isLocalOf xs scrut, isLocalOf n nilExpr ->
    case applicationSpine (stripSafe safety consExpr) of
      (_, [vr, inc]) | isLocalOf r vr ->
        case applicationSpine (stripSafe safety inc) of
          (add, [vn, one]) | globalName add == "+", isLocalOf n vn, isIntLiteral one -> True
          _ -> False
      _ -> False
  _ -> False
lengthWorker _ _ _ = False

-- rangeGo a b acc = case b < a of True -> acc | False -> rangeGo a (b-1) (b::acc)
rangeWorker :: Safety.Safety -> String -> [Binder] -> Expr -> Bool
rangeWorker safety name [a, b, acc] body = case boolCase safety body of
  Just (test, thenExpr, elseExpr) | isLocalOf acc thenExpr ->
    case applicationSpine (stripSafe safety test) of
      (lt, [vb, va]) | globalName lt == "<", isLocalOf b vb, isLocalOf a va ->
        case applicationSpine (stripSafe safety elseExpr) of
          (self, [va', dec, cons]) | globalName self == name, isLocalOf a va' ->
            case applicationSpine (stripSafe safety dec) of
              (sub, [vb', one]) | globalName sub == "-", isLocalOf b vb', IntValue 1 <- exprNode (unNote one) ->
                case consArgs safety cons of
                  Just (hd, tl) -> isLocalOf b hd && isLocalOf acc tl
                  Nothing -> False
              _ -> False
          _ -> False
      _ -> False
  _ -> False
rangeWorker _ _ _ _ = False

-- Accept the ascending variant only when its complete call chain preserves
-- order. In particular the lower-end check precedes every callback and the
-- last element is visited without incrementing the upper endpoint.
forwardShape :: S.Set Target -> Catalog -> Safety.Safety -> [Binder] -> Expr -> Bool
forwardShape reverses snapshot safety [f,a,b] body
  | (rev,[folded]) <- spine body
  , RootTarget (globalName rev) `S.member` reverses
  , (foldHead,[step,nil,lo,hi]) <- spine folded
  , isNilExpr nil, isLocalOf a lo, isLocalOf b hi
  , ClosureValue key [captured] <- exprNode (unNote step), captured == binderId f
  , Just (Template [fun] [acc,i] cell _ ClosureCode) <- M.lookup (CodeTarget key) (catalogTemplates snapshot)
  , strictLets safety cell
  , Just (value,rest) <- consArgs safety cell, isLocalOf acc rest
  , (apply,[arg]) <- spine value, isLocalOf fun apply, isLocalOf i arg
  , Just ([cb,z,l,h],wrapper) <- clause foldHead
  , Just (empty,done,nonempty) <- branch wrapper
  , binary ">" l h empty, isLocalOf z done
  , Just (guarded,call,fallback) <- branch nonempty, isLocalOf z fallback
  , (lt,[dec,upper]) <- spine guarded, globalName lt == "<", isLocalOf h upper
  , offset "-" l dec
  , (worker,args) <- spine call, locals [cb,z,l,h] args
  , Just ([g,s,x,y],loop) <- clause worker
  , Just (test,more,lastStep) <- branch loop, binary "<" x y test
  , (self,[vg,update,inc,vy]) <- spine more, globalName self == globalName worker
  , isLocalOf g vg, offset "+" x inc, isLocalOf y vy
  = applies g s x update && applies g s x lastStep
  where
    spine = applicationSpine . unNote
    -- The second comparison deliberately checks a - 1. Match the
    -- scrutinee binding itself rather than discarding a possibly trapping let.
    branch e = case exprNode (unNote e) of
      Let v rhs rest | isLocalOf v rest -> branch rhs
      Let v rhs rest
        | MatchTail CaseMatch [scrut] [Alternative [tp] [] t, Alternative [fp] [] no] _ <- exprNode (unNote rest)
        , isLocalOf v scrut, ConstructorPattern "True" [] <- patNode tp
        , ConstructorPattern "False" [] <- patNode fp -> Just (rhs,t,no)
      If test t no -> Just (test,t,no)
      _ -> Nothing
    clause e = do
      Template [] params raw _ EntryCode <- M.lookup (RootTarget (globalName e)) (catalogTemplates snapshot)
      guard (case exprNode (unNote raw) of MatchTail (FunctionMatch _) _ _ _ -> True; _ -> False)
      functionClause safety params raw
    locals bs es = length bs == length es && and (zipWith isLocalOf bs es)
    binary op x y e = let (h,args) = spine e in globalName h == op && locals [x,y] args
    applies g s x e = let (h,args) = spine e in isLocalOf g h && locals [s,x] args
    offset op x e = case spine e of
      (h,[v,one]) | IntValue 1 <- exprNode (unNote one) -> globalName h == op && isLocalOf x v
      _ -> False
forwardShape _ _ _ _ _ = False

-- mapRangeGo f a b acc = case b < a of True -> acc | False -> mapRangeGo f a (b-1) (f b::acc)
mapRangeWorker :: Safety.Safety -> String -> [Binder] -> Expr -> Bool
mapRangeWorker safety name [f, a, b, acc] body = case boolCase safety body of
  Just (test, thenExpr, elseExpr) | isLocalOf acc thenExpr ->
    case applicationSpine (stripSafe safety test) of
      (lt, [vb, va]) | globalName lt == "<", isLocalOf b vb, isLocalOf a va ->
        case applicationSpine (stripSafe safety elseExpr) of
          (self, [vf, va', dec, cons]) | globalName self == name, isLocalOf f vf, isLocalOf a va' ->
            case applicationSpine (stripSafe safety dec) of
              (sub, [vb', one]) | globalName sub == "-", isLocalOf b vb', IntValue 1 <- exprNode (unNote one) ->
                case consArgs safety cons of
                  Just (hd, tl) -> case applicationSpine (stripSafe safety hd) of
                    (fu, [vb'']) | isLocalOf f fu, isLocalOf b vb'' -> isLocalOf acc tl
                    _ -> False
                  Nothing -> False
              _ -> False
          _ -> False
      _ -> False
  _ -> False
mapRangeWorker _ _ _ _ = False

buildRangeWorker :: Safety.Safety -> String -> [Binder] -> Expr -> Bool
buildRangeWorker safety name [f, a, b, acc] body = case boolCase safety body of
  Just (test, done, next) | isLocalOf acc done -> case applicationSpine (stripSafe safety test) of
    (lt, [vb, va]) | globalName lt == "<", isLocalOf b vb, isLocalOf a va ->
      case applicationSpine (stripSafe safety next) of
        (self, [vf, va', dec, step]) | globalName self == name, isLocalOf f vf, isLocalOf a va' ->
          case (applicationSpine (stripSafe safety dec), applicationSpine (stripSafe safety step)) of
            ((sub, [vb', one]), (fun, [vb'', vz]))
              | globalName sub == "-", isLocalOf b vb', IntValue 1 <- exprNode (unNote one),
                isLocalOf f fun, isLocalOf b vb'', isLocalOf acc vz -> True
            _ -> False
        _ -> False
    _ -> False
  _ -> False
buildRangeWorker _ _ _ _ = False

-- lengthRangeGo a b n = case b < a of True -> n | False -> lengthRangeGo a (b-1) (n+1)
lengthRangeWorker :: Safety.Safety -> [Binder] -> Expr -> Bool
lengthRangeWorker safety [a, b, n] body = case boolCase safety body of
  Just (test, thenExpr, elseExpr) | isLocalOf n thenExpr ->
    case applicationSpine (stripSafe safety test) of
      (lt, [vb, va]) | globalName lt == "<", isLocalOf b vb, isLocalOf a va ->
        case applicationSpine (stripSafe safety elseExpr) of
          (_, [va', dec, inc]) | isLocalOf a va' ->
            case (applicationSpine (stripSafe safety dec), applicationSpine (stripSafe safety inc)) of
              ((sub, [vb', one]), (add, [vn, one']))
                | globalName sub == "-", isLocalOf b vb', isIntLiteral one,
                  globalName add == "+", isLocalOf n vn, isIntLiteral one' -> True
              _ -> False
          _ -> False
      _ -> False
  _ -> False
lengthRangeWorker _ _ _ = False

-- mapGo f xs acc = case xs of Nil -> reverse acc | x::r -> mapGo f r (f x::acc)
mapWorker :: S.Set Target -> Safety.Safety -> String -> [Binder] -> Expr -> Bool
mapWorker reverses safety name [f, xs, acc] body = case listCase safety body of
  Just (scrut, nilExpr, x, r, consExpr) | isLocalOf xs scrut ->
    case applicationSpine (stripSafe safety nilExpr) of
      (rev, [va]) | RootTarget (globalName rev) `S.member` reverses, isLocalOf acc va ->
        case applicationSpine (stripSafe safety consExpr) of
          (self, [vf, vr, cons]) | globalName self == name, isLocalOf f vf, isLocalOf r vr ->
            case consArgs safety cons of
              Just (hd, tl) -> case applicationSpine (stripSafe safety hd) of
                (fu, [vx]) | isLocalOf f fu, isLocalOf x vx -> isLocalOf acc tl
                _ -> False
              Nothing -> False
          _ -> False
      _ -> False
  _ -> False
mapWorker _ _ _ _ _ = False

-- filterGo p xs acc = case xs of Nil -> reverse acc | x::r ->
--   case p x of True -> filterGo p r (x::acc) | False -> filterGo p r acc
filterWorker :: Safety.Safety -> [Binder] -> Expr -> Bool
filterWorker safety [p, xs, acc] body = case listCase safety body of
  Just (scrut, nilExpr, x, r, consExpr) | isLocalOf xs scrut ->
    case applicationSpine (stripSafe safety nilExpr) of
      (rev, [va]) | baseName (globalName rev) == "reverse", isLocalOf acc va ->
        case boolCase safety consExpr of
          Just (test, thenExpr, elseExpr) ->
            case applicationSpine (stripSafe safety test) of
              (pu, [vx]) | isLocalOf p pu, isLocalOf x vx ->
                filterBranch p r x acc thenExpr True && filterBranch p r x acc elseExpr False
              _ -> False
          Nothing -> False
      _ -> False
  _ -> False
  where
    filterBranch bp br bx bacc e keep = case applicationSpine (stripSafe safety e) of
      (_, [vp, vr, tail']) | isLocalOf bp vp, isLocalOf br vr ->
        if keep then case consArgs safety tail' of
          Just (hd, tl) -> isLocalOf bx hd && isLocalOf bacc tl
          Nothing -> False
        else isLocalOf bacc tail'
      _ -> False
filterWorker _ _ _ = False

-- mapFilterGo f p xs acc = case xs of Nil -> reverse acc | x::r ->
--   case p x of True -> mapFilterGo f p r (f x::acc) | False -> mapFilterGo f p r acc
mapFilterWorker :: Safety.Safety -> [Binder] -> Expr -> Bool
mapFilterWorker safety [f, p, xs, acc] body = case listCase safety body of
  Just (scrut, nilExpr, x, r, consExpr) | isLocalOf xs scrut ->
    case applicationSpine (stripSafe safety nilExpr) of
      (rev, [va]) | baseName (globalName rev) == "reverse", isLocalOf acc va ->
        case boolCase safety consExpr of
          Just (test, thenExpr, elseExpr) ->
            case applicationSpine (stripSafe safety test) of
              (pu, [vx]) | isLocalOf p pu, isLocalOf x vx ->
                mapFilterBranch f p r x acc thenExpr True && mapFilterBranch f p r x acc elseExpr False
              _ -> False
          Nothing -> False
      _ -> False
  _ -> False
  where
    mapFilterBranch bf bp br bx bacc e keep = case applicationSpine (stripSafe safety e) of
      (_, [vf, vp, vr, tail']) | isLocalOf bf vf, isLocalOf bp vp, isLocalOf br vr ->
        if keep then case consArgs safety tail' of
          Just (hd, tl) -> case applicationSpine (stripSafe safety hd) of
            (fu, [vx]) | isLocalOf bf fu, isLocalOf bx vx -> isLocalOf bacc tl
            _ -> False
          Nothing -> False
        else isLocalOf bacc tail'
      _ -> False
mapFilterWorker _ _ _ = False

-- filterMappedGo p f xs acc = case xs of Nil -> reverse acc | x::r ->
--   y = f x; case p y of True -> filterMappedGo p f r (y::acc) | False -> filterMappedGo p f r acc
filterMappedWorker :: Safety.Safety -> [Binder] -> Expr -> Bool
filterMappedWorker safety [p, f, xs, acc] body = case listCase safety body of
  Just (scrut, nilExpr, x, r, consExpr) | isLocalOf xs scrut ->
    case applicationSpine (stripSafe safety nilExpr) of
      (rev, [va]) | baseName (globalName rev) == "reverse", isLocalOf acc va ->
        case exprNode (stripSafe safety consExpr) of
          Let y rhs rest ->
            case applicationSpine (stripSafe safety rhs) of
              (fu, [vx]) | isLocalOf f fu, isLocalOf x vx ->
                case boolCase safety rest of
                  Just (test, thenExpr, elseExpr) ->
                    case applicationSpine (stripSafe safety test) of
                      (pu, [vy]) | isLocalOf p pu, isLocalOf y vy ->
                        filterMappedBranch p f r y acc thenExpr True && filterMappedBranch p f r y acc elseExpr False
                      _ -> False
                  Nothing -> False
              _ -> False
          _ -> False
      _ -> False
  _ -> False
  where
    filterMappedBranch bp bf br by bacc e keep = case applicationSpine (stripSafe safety e) of
      (_, [vp, vf, vr, tail']) | isLocalOf bp vp, isLocalOf bf vf, isLocalOf br vr ->
        if keep then case consArgs safety tail' of
          Just (hd, tl) -> isLocalOf by hd && isLocalOf bacc tl
          Nothing -> False
        else isLocalOf bacc tail'
      _ -> False
filterMappedWorker _ _ _ = False

consArgs :: Safety.Safety -> Expr -> Maybe (Expr, Expr)
consArgs safety e = case applicationSpine (stripSafe safety e) of
  (h, [hd, tl]) | globalName h == "Cons" -> Just (hd, tl)
  _ -> case exprNode (unNote e) of
    Construct "Cons" [hd, tl] -> Just (hd, tl)
    _ -> Nothing

-- A two-alternative list case: Nil, then Cons x r. Closure conversion
-- introduces a temporary for every case scrutinee; resolve only that
-- alias and let the worker's identity check validate its source.
listCase :: Safety.Safety -> Expr -> Maybe (Expr, Expr, Binder, Binder, Expr)
listCase safety e = case exprNode (unNote e) of
  Let b rhs rest ->
    case listCase safety rest of
      Just (scrut, nilExpr, x, r, consExpr) | isLocalOf b scrut -> Just (rhs, nilExpr, x, r, consExpr)
      _ -> Nothing
  _ -> case exprNode (stripSafe safety e) of
    Match _ [scrut] alts -> listAlts scrut alts
    MatchTail _ [scrut] alts _ -> listAlts scrut alts
    _ -> Nothing
  where
    listAlts scrut [Alternative [np] [] nilExpr, Alternative [cp] [] consExpr] = case (patNode np, patNode cp) of
      (ConstructorPattern "Nil" [], ConstructorPattern "Cons" [px, pr]) ->
        case (patNode px, patNode pr) of
          (Bind x, Bind r) -> Just (scrut, unNote nilExpr, x, r, unNote consExpr)
          _ -> Nothing
      _ -> Nothing
    listAlts _ _ = Nothing

listTailCase :: Safety.Safety -> Expr -> Maybe (Expr, Expr, Binder, Expr)
listTailCase safety e = case exprNode (unNote e) of
  Let b rhs rest ->
    case listTailCase safety rest of
      Just (scrut, nilExpr, r, consExpr) | isLocalOf b scrut -> Just (rhs, nilExpr, r, consExpr)
      _ -> Nothing
  _ -> case exprNode (stripSafe safety e) of
    Match _ [scrut] alts -> listTailAlts scrut alts
    MatchTail _ [scrut] alts _ -> listTailAlts scrut alts
    _ -> Nothing
  where
    listTailAlts scrut [Alternative [np] [] nilExpr, Alternative [cp] [] consExpr] = case (patNode np, patNode cp) of
      (ConstructorPattern "Nil" [], ConstructorPattern "Cons" [px, pr]) ->
        case (patNode px, patNode pr) of
          (Wildcard, Bind r) -> Just (scrut, unNote nilExpr, r, unNote consExpr)
          (Bind _, Bind r) -> Just (scrut, unNote nilExpr, r, unNote consExpr)
          _ -> Nothing
      _ -> Nothing
    listTailAlts _ _ = Nothing

boolCase :: Safety.Safety -> Expr -> Maybe (Expr, Expr, Expr)
boolCase safety e = case exprNode (unNote e) of
  Let b rhs rest ->
    case boolCase safety rest of
      Just (scrut, t, f) | isLocalOf b scrut -> Just (rhs, t, f)
      _ -> Nothing
  _ -> case exprNode (stripSafe safety e) of
    If test thenExpr elseExpr -> Just (stripSafe safety test, stripSafe safety thenExpr, stripSafe safety elseExpr)
    Match _ [scrut] [Alternative [tp] [] t, Alternative [fp] [] f] -> boolAlts scrut tp fp t f
    MatchTail _ [scrut] [Alternative [tp] [] t, Alternative [fp] [] f] _ -> boolAlts scrut tp fp t f
    _ -> Nothing
  where
    boolAlts scrut tp fp t f = case (patNode tp, patNode fp) of
      (ConstructorPattern "True" [], ConstructorPattern "False" []) -> Just (scrut, stripSafe safety t, stripSafe safety f)
      _ -> Nothing
