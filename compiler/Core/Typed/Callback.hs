{-# LANGUAGE FlexibleContexts #-}
-- Callback specialization on checked closed Core. Code identities survive
-- cloning; callback object arguments survive wherever their identity escapes.
module Core.Typed.Callback
  (CallbackMode(..),Callbacks,specializeCallbacks,specializeCallbacksWith,specializeFromCatalog,specializeClosedFromCatalog,specializeClosedWithDecisions,callbackClosed,callbackClones,callbackDecisions,callbackChanged) where
import qualified Core.Typed.Syntax as D
import Core.Typed.Syntax
import Core.Typed.Callback.Model
import Core.Typed.Callback.Catalog
import Core.Typed.Callback.Analysis
import Core.Typed.Callback.Trim (trimCallbacks)
import Core.Typed.Close
import Core.Typed.Instantiate
import Core.Typed.Walk
import Core.Typed.Verify (instanceOf,sameType)
import Core.Identity
import Type.Syntax
import Type.Relation (fieldType)
import qualified Type.Substitution as U
import Ownership.Shape (isLin)
import Ownership.TypeShape (linShapeT)
import Control.Monad.State.Strict
import Control.Monad (unless,foldM,when)
import Data.Functor.Const (Const(..))
import Data.List (sortOn)
import Data.Monoid (Sum(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data CallbackMode=PreserveCallbacks | SpecializeCallbacks deriving (Eq,Show)
data Callbacks=Callbacks ClosedFunction (S.Set CodeId) [D.Decision] Bool

callbackClosed :: Callbacks -> ClosedFunction
callbackClosed (Callbacks p _ _ _)=p

callbackClones :: Callbacks -> S.Set CodeId
callbackClones (Callbacks _ ns _ _)=ns

callbackDecisions :: Callbacks -> [D.Decision]
callbackDecisions (Callbacks _ _ ds _)=ds

callbackChanged :: Callbacks -> Bool
callbackChanged (Callbacks _ _ _ c)=c

specializeCallbacks :: CallbackMode -> Namespace -> TypeContext -> M.Map String Int -> ClosedFunction -> Either String Callbacks
specializeCallbacks mode namespace types arities=specializeCallbacksWith mode namespace types arities []

-- Provider bodies are checked closed products. Imported code is declared, not
-- copied: a cloned source body still constructs its original home closure.
specializeCallbacksWith :: CallbackMode -> Namespace -> TypeContext -> M.Map String Int -> [ClosedFunction] -> ClosedFunction -> Either String Callbacks
specializeCallbacksWith PreserveCallbacks _ types arities _ input=do
  verifyClosed types input
  unless (all (>=0) arities) (Left "typed callbacks: negative physical arity")
  pure (Callbacks input S.empty [] False)
specializeCallbacksWith _ namespace types arities providers input=do
  snapshot<-catalog types (M.insert (functionName (closedRoot input)) input
    (M.fromList [(functionName (closedRoot p),p) | p<-providers]))
  specializeFromCatalog namespace types arities snapshot (functionName (closedRoot input))

specializeFromCatalog :: Namespace -> TypeContext -> M.Map String Int -> Catalog -> String -> Either String Callbacks
specializeFromCatalog namespace types arities snapshot name=do
  original<-maybe (Left ("typed callbacks: absent catalog owner "++name)) Right (M.lookup name (catalogOwners snapshot))
  specializeClosedFromCatalog namespace types arities snapshot original

-- A linked snapshot has one emitting template owner per constructor, while
-- each artifact retains its own original elided stub and root identities.
specializeClosedFromCatalog :: Namespace -> TypeContext -> M.Map String Int -> Catalog -> ClosedFunction -> Either String Callbacks
specializeClosedFromCatalog=specializeClosedWithDecisions False

specializeClosedWithDecisions :: Bool -> Namespace -> TypeContext -> M.Map String Int -> Catalog -> ClosedFunction -> Either String Callbacks
specializeClosedWithDecisions = runCallbacks

-- Helpers

data Known=Known Target [BinderId] [Expr] | KnownRec [(String,Known)] deriving Show
data KeyVal=KeyFn Target Int | KeyRec [(String,Target,Int)] deriving (Eq,Ord)
data Use = AsCall | AsClosure deriving (Eq,Ord)
type Key=(Use,Target,[(Slot,KeyVal)])
data Scope=Scope (M.Map BinderId Binder) (M.Map BinderId Known) (S.Set BinderId)
data Work=Work
  { code :: M.Map CodeId CodeFunction, keys :: M.Map Key CodeId,
    plans :: M.Map CodeId ClonePlan, origins :: M.Map CodeId CloneOrigin,
    nextType :: Int,nextTerm :: Int,nextCode :: Int,weight :: Int, removable :: S.Set BinderId, decisions :: [D.Decision], changed :: Bool }

type CbM = StateT Work (Either String)

data CbEnv = CbEnv
  { cbReporting :: Bool,
    cbNs :: String,
    cbTypes :: TypeContext,
    cbLinears :: [String],
    cbArities :: M.Map String Int,
    cbCatalog :: Catalog,
    cbRoot :: Function,
    cbOriginal :: M.Map CodeId CodeFunction,
    cbNominalFields :: M.Map String [Type],
    cbConstructorCounts :: M.Map String Int
  }

buildCbEnv :: Bool -> Namespace -> TypeContext -> M.Map String Int -> Catalog -> ClosedFunction -> CbEnv
buildCbEnv reporting (Namespace ns) types@(TypeContext linears constructorSchemes) arities catalogView input = CbEnv
  { cbReporting = reporting,
    cbNs = ns,
    cbTypes = types,
    cbLinears = linears,
    cbArities = arities,
    cbCatalog = catalogView,
    cbRoot = closedRoot input,
    cbOriginal = closedCode input,
    cbNominalFields = nominalFields,
    cbConstructorCounts = constructorCounts
  }
  where
    nominalFields = M.fromListWith (++)
      [ (n, fields)
      | Forall _ _ sc <- M.elems constructorSchemes
      , let (fields, result) = arrows sc
      , n : _ <- [headName result]
      ]
    constructorCounts = M.fromListWith (+)
      [ (h, 1)
      | Forall _ _ sc <- M.elems constructorSchemes
      , Just h <- [resultHead (snd (arrows sc))]
      ]

runCallbacks :: Bool -> Namespace -> TypeContext -> M.Map String Int -> Catalog -> ClosedFunction -> Either String Callbacks
runCallbacks reporting namespace types arities catalogView input = do
  unless (all (>= 0) arities) (Left "typed callbacks: negative physical arity")
  let env = buildCbEnv reporting namespace types arities catalogView input
      root = cbRoot env
      original = cbOriginal env
      initial = Work original M.empty M.empty M.empty (catalogFirstType catalogView) 0 0 0 S.empty [] False
      convert f = do
        body <- walkExpr env 0 (scopeOf (codeCaptures f ++ codeParameters f)) (codeBody f)
        modify (\w -> w {code = M.insert (codeId f) (f {codeBody = body}) (code w)})
  (rootBody, work) <- runStateT (do
    body <- walkExpr env 0 (scopeOf (functionParameters root)) (functionBody root)
    mapM_ convert (M.elems original)
    pure body) initial
  if not (changed work) && M.null (plans work) then
    pure (Callbacks input S.empty (reverse (decisions work)) False)
  else do
    let root' = root {functionBody = rootBody}
    (finished, codes, retained) <- trimCallbacks types arities (catalogSchemas catalogView) (catalogTemplates catalogView) (plans work) (removable work) root' (code work)
    let retain label origin =
          let present = S.fromList (map binderId (codeCaptures (codes M.! label) ++ codeParameters (codes M.! label)))
           in origin {cloneBindings = [(old, uid >>= \u -> if u `S.member` present then Just u else Nothing) | (old, uid) <- cloneBindings origin]}
        cloneOrigins = M.mapWithKey retain (M.restrictKeys (origins work) retained)
    -- Provider contracts are candidates, not dependencies. Only merge
    -- before rewriting, where the actual code references filter imports.
    let prepared = mergeClosedLibrary (catalogLibrary catalogView) input
    output <- rewriteClosedWithOrigins types (\_ _ previous -> Right (finished, codes, cloneOrigins `M.union` previous)) prepared
    let restored = [D.CallbackDecision (functionName root) (targetName target) D.RetainedArityOverflow
          | ClonePlan target _ <- M.elems (M.withoutKeys (plans work) retained)]
    pure (Callbacks output retained (reverse (decisions work) ++ if reporting then restored else []) True)

targetName :: Target -> String
targetName (RootTarget n) = n
targetName (CodeTarget (CodeId n)) = n

scopeOf :: [Binder] -> Scope
scopeOf bs = Scope (M.fromList [(binderId b, b) | b <- bs]) M.empty S.empty

extendScope :: [Binder] -> Scope -> Scope
extendScope bs (Scope env known safe) = Scope (M.union (M.fromList [(binderId b, b) | b <- bs]) env) known safe

knowBinder :: Binder -> Known -> Scope -> Scope
knowBinder b k (Scope env known safe) = Scope (M.insert (binderId b) b env) (M.insert (binderId b) k known) safe

recordDecision :: CbEnv -> String -> D.CallbackReason -> CbM ()
recordDecision env target why =
  when (cbReporting env) (modify (\w -> w {decisions = D.CallbackDecision (functionName (cbRoot env)) target why : decisions w}))

cbBad :: CbEnv -> String -> CbM a
cbBad env reason = lift (Left ("typed callbacks " ++ functionName (cbRoot env) ++ ": " ++ reason))

cbRequire :: CbEnv -> String -> Bool -> CbM ()
cbRequire env reason ok = unless ok (cbBad env reason)

cbGenerated :: CbEnv -> Type -> Node -> Expr
cbGenerated env ty node = Expr ty (linShapeT (cbLinears env) ty) Generated Nothing node

cbRef :: CbEnv -> Binder -> Expr
cbRef env b = cbGenerated env (binderType b) (Var (Local (binderId b)))

cloneNamespace :: CbEnv -> CodeId -> Namespace
cloneNamespace env label = Namespace (cbNs env ++ "/callbacks/" ++ show label)

freshBinder :: CbEnv -> Scheme -> CbM Binder
freshBinder env scheme@(Forall _ _ ty) = do
  n <- gets nextTerm
  modify (\w -> w {nextTerm = n + 1, changed = True})
  let tempNamespace = Namespace (cbNs env ++ "/callbacks/" ++ functionName (cbRoot env) ++ "/temps")
      uid = BinderId tempNamespace n
      name = "$typed_cb_" ++ show n
  if uid `S.member` catalogBinderIds (cbCatalog env) || name `S.member` catalogNames (cbCatalog env)
    then freshBinder env scheme
    else pure (Binder uid name scheme (linShapeT (cbLinears env) ty))

freshCode :: CbEnv -> CbM CodeId
freshCode env = do
  n <- gets nextCode
  modify (\w -> w {nextCode = n + 1})
  let label = CodeId ("$typed.mono." ++ functionName (cbRoot env) ++ "." ++ show n)
  exists <- gets (M.member label . code)
  let namespaceUsed = cloneNamespace env label `S.member` catalogNamespaces (cbCatalog env)
      CodeId spelling = label
  if exists || namespaceUsed || spelling `S.member` catalogNames (cbCatalog env) then freshCode env else pure label

lookupTemplate :: CbEnv -> Target -> CbM Template
lookupTemplate env t = maybe (cbBad env "missing template") pure (M.lookup t (catalogTemplates (cbCatalog env)))

targetArity :: CbEnv -> Target -> Maybe Int
targetArity env t = case t of
  RootTarget n | n == functionName (cbRoot env) -> Just (length (functionParameters (cbRoot env)))
  RootTarget n -> M.lookup n (cbArities env)
  CodeTarget label -> length . contractParameters <$> M.lookup label (catalogContracts (cbCatalog env))

knownExpr :: CbEnv -> Scope -> Expr -> Maybe Known
knownExpr env s@(Scope _ values _) e = case exprNode (unNote e) of
  Var (Local uid) -> M.lookup uid values
  Var (Global n _) | Just nArgs <- M.lookup n (cbArities env), nArgs > 0,
    Just signature <- M.lookup n (catalogSchemas (cbCatalog env)), instanceOf signature (exprType e) -> Just (Known (RootTarget n) [] [])
  ClosureValue label caps | Just c <- M.lookup label (catalogContracts (cbCatalog env)), contractKind c == ClosureCode -> Just (Known (CodeTarget label) caps [])
  RecordValue fs | not (null fs), Just ks <- mapM (\(n, x) -> (,) n <$> knownFn x) (sortOn fst fs) -> Just (KnownRec ks)
  RecordField base [field] | Just (KnownRec fs) <- knownExpr env s base -> lookup field fs
  Apply {} -> let (head', args) = applicationSpine e in do
    Known t caps leading <- knownExpr env s head'
    n <- targetArity env t
    if length leading + length args < n then Just (Known t caps (leading ++ args)) else Nothing
  _ -> Nothing
  where
    knownFn x = case knownExpr env s x of Just k@(Known {}) -> Just k; _ -> Nothing

binderAt :: CbEnv -> Scope -> BinderId -> CbM Binder
binderAt env (Scope bEnv _ _) uid = maybe (cbBad env "absent value identity") pure (M.lookup uid bEnv)

-- Intent: only widen already evaluated local captures. A closed,
-- arrow-free type plus a non-linear shape permits passing the same value
-- into the specialized walker. Keep computed PAP arguments conservative.
safeValue :: CbEnv -> Scope -> S.Set BinderId -> Expr -> Bool
safeValue env s@(Scope bEnv values assumed) visited e = case exprNode (unNote e) of
  Var (Local uid)
    | uid `S.member` assumed -> True
    | uid `S.member` visited -> False
    | Just b <- M.lookup uid bEnv, captureValue env (binderType b), not (isLin (binderShape b)) -> True
    | Just k <- M.lookup uid values -> safeKnown env s (S.insert uid visited) k
    | otherwise -> False
  _ | Just k <- knownExpr env s e -> safeKnown env s visited k
    | otherwise -> plain (exprType e) && not (isLin (exprShape e))

safeKnown :: CbEnv -> Scope -> S.Set BinderId -> Known -> Bool
safeKnown env s@(Scope bEnv _ _) visited (Known _ caps leading) =
  all (\uid -> case M.lookup uid bEnv of Just b -> safeValue env s visited (cbRef env b); _ -> False) caps
    && all (safeValue env s visited) leading
safeKnown env s visited (KnownRec fs) = all (safeKnown env s visited . snd) fs

-- A local closure can be called directly with already evaluated captures
-- even when a capture is an opaque non-linear container. This does not
-- authorize cloning callbacks through that container or rebuilding an
-- escaping closure. Partially applied values retain the stricter rule.
localClosure :: CbEnv -> Scope -> Known -> Bool
localClosure env (Scope bEnv _ _) (Known (CodeTarget label) caps []) =
  maybe False ((== ClosureCode) . contractKind) (M.lookup label (catalogContracts (cbCatalog env)))
    && all (\uid -> maybe False (\b -> not (isLin (binderShape b)) && captureValue env (binderType b)) (M.lookup uid bEnv)) caps
localClosure _ _ _ = False

-- The direct call passes each capture as an argument instead of storing
-- it in a closure object. Ownership shapes describe a closed, arrow-free
-- value exactly, nominal ones included (Ownership.TypeShape), so either
-- place holds the same non-linear value. An arrow's shape is LU whatever
-- its environment holds, and an open variable can still become linear:
-- a capture whose type reaches either, directly or through a nominal
-- type's constructor fields, keeps the closure.
captureValue :: CbEnv -> Type -> Bool
captureValue env ty = let (vs, rs) = U.variables ty in S.null vs && S.null rs && arrowFree S.empty ty
  where
    arrowFree seen t = case t of
      TFn _ _ -> False
      TV _ -> True -- a constructor field's parameter: its argument is checked
      TLayout _ -> True
      TTupT xs -> all (arrowFree seen) xs
      TRec row -> rowFree row
      TAp f a -> arrowFree seen f && arrowFree seen a
      TC n
        | n `S.member` seen || n == "List" -> True -- List's element is the argument checked beside it
        | Just fields <- M.lookup n (cbNominalFields env) -> all (arrowFree (S.insert n seen)) fields
        | n `elem` ["I32","I64","Addr"] -> True
        | otherwise -> plain t -- a type without constructors here proves nothing
      where rowFree r = case r of RExt _ ft rest -> arrowFree seen ft && rowFree rest; _ -> True

usableKnown :: CbEnv -> Scope -> Known -> Bool
usableKnown env s k = safeKnown env s S.empty k || localClosure env s k

buildKnownValue :: CbEnv -> Scope -> Type -> Known -> CbM Expr
buildKnownValue env _ desired (Known target caps leading) = do
  let fullType = foldr (TFn . exprType) desired leading
  head' <- case target of
    RootTarget n -> do
      sc <- maybe (cbBad env ("missing callback schema: " ++ n)) pure (M.lookup n (catalogSchemas (cbCatalog env)))
      cbRequire env ("callback global schema: " ++ n ++ " " ++ show sc ++ " at " ++ show fullType) (instanceOf sc fullType)
      pure (cbGenerated env fullType (Var (Global n sc)))
    CodeTarget label -> pure (cbGenerated env fullType (ClosureValue label caps))
  applyChecked env head' leading
buildKnownValue env s desired (KnownRec fs) = do
  fields <- mapM (\(n, k) -> do
    ft <- maybe (cbBad env ("missing record callback field type: " ++ n)) pure (fieldType desired [n])
    (,) n <$> buildKnownValue env s ft k) fs
  pure (cbGenerated env desired (RecordValue fields))

applyChecked :: CbEnv -> Expr -> [Expr] -> CbM Expr
applyChecked env = foldM (\fn arg -> case exprType fn of
  TFn ty result -> do
    cbRequire env "application argument" (sameType ty (exprType arg))
    pure (cbGenerated env result (Apply fn arg))
  _ -> cbBad env "application has no checked arrow")

snapshot :: CbEnv -> Scope -> Expr -> (Scope -> Expr -> CbM Expr) -> CbM Expr
snapshot env s e continuation
  | evaluated (cbArities env) e = continuation s e
  | otherwise = do
      b <- freshBinder env (Forall [] [] (exprType e))
      case knownExpr env s e of
        Just k | usableKnown env s k -> modify (\w -> w {removable = S.insert (binderId b) (removable w)})
        _ -> pure ()
      body <- continuation (extendScope [b] s) (cbRef env b)
      pure (cbGenerated env (exprType body) (Let b e body))

snapshotMany :: CbEnv -> Scope -> [Expr] -> (Scope -> [Expr] -> CbM Expr) -> CbM Expr
snapshotMany _ s [] continuation = continuation s []
snapshotMany env s (x : xs) continuation = snapshot env s x $ \scope' value' ->
  snapshotMany env scope' xs (\scope'' values -> continuation scope'' (value' : values))

peelArg :: CbEnv -> Scope -> Expr -> (Scope, Expr -> Expr, Expr, Bool)
peelArg env s0 arg = case exprNode (unNote arg) of
  Sequence tick rest | EntryTick <- exprNode (unNote tick) ->
    let (s1, w, core, _) = peelArg env s0 rest
     in (s1, \x -> cbGenerated env (exprType x) (Sequence tick (w x)), core, True)
  Let b rhs rest | EntryTick <- exprNode (unNote rhs) ->
    let (s1, w, core, _) = peelArg env (extendScope [b] s0) rest
     in (s1, \x -> cbGenerated env (exprType x) (Let b rhs (w x)), core, True)
  Let b rhs rest | evaluated (cbArities env) rhs ->
    let s' = case knownExpr env s0 rhs of
          Just k | usableKnown env s0 k -> knowBinder b k s0
          _ -> extendScope [b] s0
        (s1, w, core, _) = peelArg env s' rest
     in (s1, \x -> cbGenerated env (exprType x) (Let b rhs (w x)), core, True)
  MatchTail (FunctionMatch _) margs [Alternative ps [] rest] _
    | length ps == length margs, all (evaluated (cbArities env)) margs,
      Just pairs <- zipBinders ps margs ->
        let s' = foldl (\sc (b, a) -> case knownExpr env sc a of Just k | usableKnown env sc k -> knowBinder b k sc; _ -> extendScope [b] sc) s0 pairs
            (s1, w, core, _) = peelArg env s' rest
         in (s1, \x -> foldr (\(b, a) acc -> cbGenerated env (exprType acc) (Let b a acc)) (w x) pairs, core, True)
  _ -> (s0, id, arg, False)
  where
    zipBinders ps margs = mapM (\(p, a) -> case patNode p of
      Bind b | sameType (binderType b) (exprType a) -> Just (b, a)
      _ -> Nothing) (zip ps margs)

hoistArgs :: CbEnv -> Scope -> [Expr] -> (Scope, Expr -> Expr, [Expr], Bool)
hoistArgs _ s0 [] = (s0, id, [], False)
hoistArgs env s0 (a : rest) =
  let (s1, w1, a', p1) = peelArg env s0 a
   in if evaluated (cbArities env) a'
      then let (s2, w2, rest', p2) = hoistArgs env s1 rest in (s2, w1 . w2, a' : rest', p1 || p2)
      else (s1, w1, a' : rest, p1)

walkExpr :: CbEnv -> Int -> Scope -> Expr -> CbM Expr
walkExpr env depth s e = case exprNode e of
  Let b rhs body -> do
    rhs' <- walkExpr env depth s rhs
    case knownExpr env s rhs' of
      Just k | usableKnown env s k -> modify (\w -> w {removable = S.insert (binderId b) (removable w)})
      _ -> pure ()
    case knownExpr env s rhs' of
      Just k@(Known t caps leading) | usableKnown env s k,
        not (poly (binderScheme b) && not (null leading)) ->
          snapshotMany env s leading $ \scope' saved -> do
            let k' = Known t caps saved
                originalAlias = case exprNode (unNote rhs') of Var (Local _) -> True; _ -> False
            initializer <- if originalAlias then pure rhs' else modify (\w -> w {changed = True}) >> buildKnownValue env scope' (exprType rhs') k'
            body' <- walkExpr env depth (knowBinder b k' scope') body
            if binderId b `notElem` localUses body' then modify (\w -> w {changed = True}) >> pure body' else pure e {exprNode = Let b initializer body'}
      Just k@(KnownRec _) | usableKnown env s k, not (poly (binderScheme b)) -> do
        body' <- walkExpr env depth (knowBinder b k s) body
        if binderId b `notElem` localUses body' then modify (\w -> w {changed = True}) >> pure body' else pure e {exprNode = Let b rhs' body'}
      _ -> do
        body' <- walkExpr env depth (extendScope [b] s) body
        pure e {exprNode = Let b rhs' body'}
  Apply {} -> do
    let (head0, args0) = applicationSpine e
    head' <- walkExpr env depth s head0
    args1 <- mapM (walkExpr env depth s) args0
    let (s', wrapArgs, args, hoisted) = if evaluated (cbArities env) head' then hoistArgs env s args1 else (s, id, args1, False)
    when hoisted (modify (\w -> w {changed = True}))
    res <- case knownExpr env s' head' of
      Just k@(Known {}) | safeKnown env s' S.empty k -> invokeKnown env depth s' e k args
                        | localClosure env s' k -> directCall env s' e k args
      _ -> do
        recordDecision env "<dynamic>" D.UnknownTarget
        result <- applyChecked env head' args
        pure result {exprOrigin = exprOrigin e, exprOffset = exprOffset e}
    pure (wrapArgs res)
  ClosureValue label caps | not (null caps) -> do
    let target = CodeTarget label
        analysis = catalogAnalysis (cbCatalog env)
        needed = M.findWithDefault S.empty target (callbackDemands analysis)
        Scope _ values _ = s
        picks = [(slot, cb) | (i, uid) <- zip [0..] caps, let slot = CaptureSlot i,
                 S.member slot needed, Just cb@(Known (RootTarget _) [] []) <- [M.lookup uid values],
                 stableCallback analysis target slot]
    case M.lookup target (catalogTemplates (cbCatalog env)) of
      Just (Template cs ps _ _ ClosureCode)
        | not (null picks), length cs == length caps, length cs + length ps <= 64,
          S.notMember target (recursiveCallbacks analysis) -> do
            result <- getClone env depth AsClosure target picks
            recordDecision env (targetName target) (either id (const D.Specialized) result)
            pure $ case result of
              Right specialized -> e {exprNode = ClosureValue specialized caps}
              Left _ -> e
      _ -> pure e
  CodeCall label caps args -> mapM (walkExpr env depth s) args >>= invokeKnown env depth s e (Known (CodeTarget label) caps [])
  JoinCall label caps args -> mapM (walkExpr env depth s) args >>= invokeKnown env depth s e (Known (CodeTarget label) caps [])
  MatchTail style args alternatives fallback -> do
    args' <- mapM (walkExpr env depth s) args
    alternatives' <- mapM (walkAlt env depth s args') alternatives
    fallback' <- walkExpr env depth s fallback
    pure e {exprNode = MatchTail style args' alternatives' fallback'}
  LetPattern p rhs body -> do
    rhs' <- walkExpr env depth s rhs
    body' <- walkExpr env depth (patternScope env s p rhs') body
    pure e {exprNode = LetPattern p rhs' body'}
  _ -> mapChildrenM (walkExpr env depth s) e

patternScope :: CbEnv -> Scope -> Pattern -> Expr -> Scope
patternScope env s p argument = case patNode p of
  Bind b | Just k <- knownExpr env s argument,
    all (evaluated (cbArities env)) (knownLeading k) -> knowBinder b k (extendScope [b] s)
  _ -> extendScope (patternBinders p) s

walkAlt :: CbEnv -> Int -> Scope -> [Expr] -> Alternative -> CbM Alternative
walkAlt env depth s args (Alternative ps guards body) = do
  let start = foldl (\scope' (p, a) -> patternScope env scope' p a) s (zip ps args)
      go scope' [] = do b <- walkExpr env depth scope' body; pure ([], b)
      go scope' (BoolGuard x : rest) = do
        x' <- walkExpr env depth scope' x
        (rest', b) <- go scope' rest
        pure (BoolGuard x' : rest', b)
      go scope' (PatternGuard p x : rest) = do
        x' <- walkExpr env depth scope' x
        (rest', b) <- go (patternScope env scope' p x') rest
        pure (PatternGuard p x' : rest', b)
  (guards', body') <- go start guards
  pure (Alternative ps guards' body')

-- Clone only checked templates. The root is an explicit target too; its
-- private references retain their imported or locally owned identities.
invokeKnown :: CbEnv -> Int -> Scope -> Expr -> Known -> [Expr] -> CbM Expr
invokeKnown env depth s old k@(Known target caps leading) args = do
  let ordinary = leading ++ args
      analysis = catalogAnalysis (cbCatalog env)
      demands = callbackDemands analysis
      stable = stableCallback analysis
  case M.lookup target (catalogTemplates (cbCatalog env)) of
    Just (Template _ parameters _ _ _) | length ordinary == length parameters -> do
      capExprs <- mapM (fmap (cbRef env) . binderAt env s) caps
      let actuals = M.fromList (zip (map CaptureSlot [0 ..]) capExprs ++ zip (map ArgumentSlot [0 ..]) ordinary)
          picks = [(slot, cb) | slot <- S.toAscList (M.findWithDefault S.empty target demands),
            Just argument <- [M.lookup slot actuals], Just cb <- [knownExpr env s argument],
            safeKnown env s S.empty cb, stable target slot]
      clone <- if null picks && variantClone env target ordinary then do
          result <- getClone env depth AsCall target []
          recordDecision env (targetName target) (either id (const D.Specialized) result)
          pure result
        else if null picks then do
          let wanted = S.toAscList (M.findWithDefault S.empty target demands)
              knowns = [(slot, cb) | slot <- wanted, Just argument <- [M.lookup slot actuals], Just cb <- [knownExpr env s argument]]
              why | any (not . stable target . fst) knowns = D.Unstable
                  | any (not . safeKnown env s S.empty . snd) knowns = D.UnsafeArgument
                  | otherwise = D.NoKnownArgument
          when (not (null wanted)) (recordDecision env (targetName target) why)
          pure (Left D.NoKnownArgument)
        else do
          result <- getClone env depth AsCall target picks
          recordDecision env (targetName target) (either id (const D.Specialized) result)
          pure result
      case clone of
        Right label -> prepareArguments env s picks ordinary $ \_ saved leadingBySlot -> do
          let extraCaps = concat [knownCaps cb | (_, cb) <- picks]
              savedLeading = concat [M.findWithDefault [] slot leadingBySlot | (slot, _) <- picks]
          kind <- gets (codeKind . (M.! label) . code)
          pure old {exprNode = if kind == JoinCode then JoinCall label (caps ++ extraCaps) (saved ++ savedLeading)
            else CodeCall label (caps ++ extraCaps) (saved ++ savedLeading)}
        Left _ -> directCall env s old k args
    _ -> directCall env s old k args
invokeKnown env _ _ _ (KnownRec _) _ = cbBad env "invoke on callback record"

knownCaps :: Known -> [BinderId]
knownCaps (Known _ cs _) = cs
knownCaps (KnownRec fs) = concatMap (knownCaps . snd) fs

knownLeading :: Known -> [Expr]
knownLeading (Known _ _ ls) = ls
knownLeading (KnownRec fs) = concatMap (knownLeading . snd) fs

knownKeyVal :: Known -> KeyVal
knownKeyVal (Known t _ ls) = KeyFn t (length ls)
knownKeyVal (KnownRec fs) = KeyRec [(n, t, length ls) | (n, Known t _ ls) <- fs]

-- A small, non-recursive imported function whose result is a sum type
-- (String.toInt's Result, Map.get's Option) is cloned even without a
-- callback to specialize: the private clone may return its variant in
-- registers, where the home unit's exported entry returns a cell.  Only
-- the program's own functions clone (their names carry no module hash):
-- library bodies keep the names the owned-map rewriting recognises.
variantClone :: CbEnv -> Target -> [Expr] -> Bool
variantClone env target ordinary = case target of
  RootTarget n | n /= functionName (cbRoot env), '@' `elem` n, '@' `notElem` functionName (cbRoot env),
    Just (Template [] parameters body contract _) <- M.lookup target (catalogTemplates (cbCatalog env)),
    length ordinary == length parameters, nodes body <= 160,
    n `S.notMember` referencedGlobals body, sumType (contractResult contract) -> True
  _ -> False
  where
    sumType ty = case resultHead ty of
      Just h -> M.findWithDefault (0 :: Int) h (cbConstructorCounts env) >= 2
        && not (null (M.findWithDefault [] h (cbNominalFields env))) -- Ordering's answers are statics: nothing saved
        && not (any (mentions h) (M.findWithDefault [] h (cbNominalFields env))) -- List and trees gain nothing
      Nothing -> False
    mentions h ty = case ty of
      TC n -> n == h
      TAp f a -> mentions h f || mentions h a
      TFn a b -> mentions h a || mentions h b
      TTupT xs -> any (mentions h) xs
      _ -> False

-- Preserve the argument positions before rearranging private capture and
-- parameter banks. Callback objects stay available for identity uses.
prepareArguments :: CbEnv -> Scope -> [(Slot, Known)] -> [Expr] -> (Scope -> [Expr] -> M.Map Slot [Expr] -> CbM Expr) -> CbM Expr
prepareArguments env s picks ordinary continuation = go s 0 ordinary [] captured
  where
    choices = M.fromList picks
    captured = M.fromList [(slot, knownLeading cb) | (slot@(CaptureSlot _), cb) <- picks]
    go scope' _ [] saved leading = continuation scope' (reverse saved) leading
    go scope' i (argument : rest) saved leading = case M.lookup (ArgumentSlot i) choices of
      Nothing -> snapshot env scope' argument $ \scope'' value' -> go scope'' (i + 1) rest (value' : saved) leading
      Just (Known target caps supplied) -> snapshotMany env scope' supplied $ \scope'' supplied' -> do
        originalValue <- case exprNode (unNote argument) of
          Var (Local _) -> pure argument
          _ -> buildKnownValue env scope'' (exprType argument) (Known target caps supplied')
        snapshot env scope'' originalValue $ \scope''' value' ->
          go scope''' (i + 1) rest (value' : saved) (M.insert (ArgumentSlot i) supplied' leading)
      Just (KnownRec fs) -> snapshotRec scope' fs [] $ \scope'' fs' supplied' -> do
        originalValue <- case exprNode (unNote argument) of
          Var (Local _) -> pure argument
          _ -> buildKnownValue env scope'' (exprType argument) (KnownRec fs')
        snapshot env scope'' originalValue $ \scope''' value' ->
          go scope''' (i + 1) rest (value' : saved) (M.insert (ArgumentSlot i) supplied' leading)
    snapshotRec scope' [] acc cont = cont scope' (reverse acc) (concatMap (knownLeading . snd) (reverse acc))
    snapshotRec scope' ((n, Known target caps supplied) : more) acc cont =
      snapshotMany env scope' supplied $ \scope'' supplied' ->
        snapshotRec scope'' more ((n, Known target caps supplied') : acc) cont
    snapshotRec scope' ((n, other) : more) acc cont = snapshotRec scope' more ((n, other) : acc) cont

directCall :: CbEnv -> Scope -> Expr -> Known -> [Expr] -> CbM Expr
directCall env s old k@(Known target caps leading) args = case target of
  RootTarget _ -> do
    head' <- buildKnownValue env s (foldr (TFn . exprType) (exprType old) args) k
    result <- applyChecked env head' args
    pure result {exprOrigin = exprOrigin old, exprOffset = exprOffset old}
  CodeTarget label -> do
    let ordinary = leading ++ args
    case M.lookup label (catalogContracts (cbCatalog env)) of
      Just c | length ordinary == length (contractParameters c) -> do
        modify (\w -> w {changed = True})
        pure old {exprNode =
          if contractKind c == JoinCode then JoinCall label caps ordinary else CodeCall label caps ordinary}
      _ -> do
        head' <- buildKnownValue env s (foldr (TFn . exprType) (exprType old) args) k
        result <- applyChecked env head' args
        pure result {exprOrigin = exprOrigin old, exprOffset = exprOffset old}
directCall env _ _ (KnownRec _) _ = cbBad env "direct call on callback record"

getClone :: CbEnv -> Int -> Use -> Target -> [(Slot, Known)] -> CbM (Either D.CallbackReason CodeId)
getClone env depth use target picks = do
  let key = (use,target, [(slot, knownKeyVal cb) | (slot, cb) <- picks])
  existing <- gets (M.lookup key . keys)
  case existing of
    Just label -> pure (Right label)
    Nothing -> do
      Template caps ps body _ _ <- lookupTemplate env target
      st <- get
      let extra = sum [length (knownCaps cb) + length (knownLeading cb) | (_, cb) <- picks]
          minimumArity = length caps + length ps - length picks + extra
          spent = weight st + nodes body
          refusal | minimumArity > 64 = Just (D.OverArity minimumArity 64)
                  | depth >= 12 = Just (D.TooDeep depth 12)
                  | M.size (keys st) >= 256 = Just (D.TooManyClones (M.size (keys st)) 256)
                  | spent > 60000 = Just (D.OverNodeBudget spent 60000)
                  | otherwise = Nothing
      case refusal of
        Just why -> pure (Left why)
        Nothing -> do
          built <- prepareClone env target picks
          case built of
            Left why -> put st >> pure (Left why)
            Right (label, entry, scope', trimmed, origin) -> do
              -- Escaping closures keep their original capture positions,
              -- identity-bearing values and calling convention.
              let (clone,candidates) = case use of
                    AsCall -> (entry,trimmed)
                    AsClosure -> (entry {codeKind = ClosureCode}, S.empty)
              modify (\w -> w {keys = M.insert key label (keys w), code = M.insert label clone (code w),
                plans = M.insert label (ClonePlan target candidates) (plans w), origins = M.insert label origin (origins w), weight = spent})
              body' <- walkExpr env (depth + 1) scope' (codeBody clone)
              modify (\w -> w {code = M.insert label (clone {codeBody = body'}) (code w)})
              pure (Right label)

prepareClone :: CbEnv -> Target -> [(Slot, Known)] -> CbM (Either D.CallbackReason (CodeId, CodeFunction, Scope, S.Set BinderId, CloneOrigin))
prepareClone env target picks = do
  Template caps ps body contract kind <- lookupTemplate env target
  label <- freshCode env
  first <- gets nextType
  let (qs, rs) = contractQuantifiers contract
      originalFn = Function "template" (caps ++ ps) body
      (sub, flex, after) = U.freshSubstitution first (Forall qs rs (functionType originalFn))
      copied = instantiateFunction (cloneNamespace env label) (cbTypes env) sub originalFn
      (copiedCaps, copiedPs) = splitAt (length caps) (functionParameters copied)
      selected slot = case slot of CaptureSlot i -> copiedCaps !! i; ArgumentSlot i -> copiedPs !! i
  modify (\w -> w {nextType = after})
  descriptors <- mapM (\(slot, cb) -> case cb of
    Known {} -> do d <- freshCallback env cb; pure (slot, Left (cb, d))
    KnownRec fs -> do
      ds <- mapM (\(n, f) -> do d <- freshCallback env f; pure (n, f, d)) fs
      pure (slot, Right ds)) picks
  let descList = concat [case item of Left (_, d) -> [d]; Right ds -> [d | (_, _, d) <- ds] | (_, item) <- descriptors]
      flexible = flex <> mconcat [vs | (_, _, _, vs) <- descList]
      pairsResult = concat <$> mapM (\(slot, item) -> case item of
        Left (_, (_, _, remaining, _)) -> Right [(binderType (selected slot), remaining)]
        Right ds -> mapM (\(n, _, (_, _, remaining, _)) -> case fieldType (binderType (selected slot)) [n] of
          Just ft -> Right (ft, remaining)
          Nothing -> Left D.Unification) ds) descriptors
  case pairsResult of
    Left why -> pure (Left why)
    Right pairs -> do
      next <- gets nextType
      case U.unifyTypes flexible next pairs of
        Left _ -> pure (Left D.Unification)
        Right (solution, afterSolution) -> do
          let private = mconcat [let Forall tv rv _ = binderScheme (selected slot) in (S.fromList tv, S.fromList rv) | (slot, _) <- descriptors]
              extraVars = mconcat [mconcat (map (U.schemeVariables . U.applyScheme solution) captureSchemes)
                <> mconcat (map (U.variables . U.applyType solution) leadingTypes) | (captureSchemes, leadingTypes, _, _) <- descList]
          if not (S.null (fst private `S.intersection` fst extraVars) && S.null (snd private `S.intersection` snd extraVars))
            then pure (Left D.EscapingType) else do
              modify (\w -> w {nextType = afterSolution})
              let instantiated = substituteFunction (cbTypes env) solution copied
                  (baseCaps, basePs) = splitAt (length caps) (functionParameters instantiated)
                  selected' slot = case slot of CaptureSlot i -> baseCaps !! i; ArgumentSlot i -> basePs !! i
              added <- mapM (\(slot, item) -> case item of
                Left (Known cb _ _, (captureSchemes, leadingTypes, _, _)) -> do
                  cs <- mapM (freshBinder env . U.applyScheme solution) captureSchemes
                  ls <- mapM (freshBinder env . Forall [] [] . U.applyType solution) leadingTypes
                  pure (selected' slot, Known cb (map binderId cs) (map (cbRef env) ls), cs, ls)
                Right ds -> do
                  built <- mapM (\(n, Known cb _ _, (captureSchemes, leadingTypes, _, _)) -> do
                    cs <- mapM (freshBinder env . U.applyScheme solution) captureSchemes
                    ls <- mapM (freshBinder env . Forall [] [] . U.applyType solution) leadingTypes
                    pure ((n, Known cb (map binderId cs) (map (cbRef env) ls)), cs, ls)) ds
                  pure (selected' slot, KnownRec [x | (x, _, _) <- built], concat [cs | (_, cs, _) <- built], concat [ls | (_, _, ls) <- built])
                _ -> cbBad env "unexpected callback descriptor") descriptors
              let allCaps = baseCaps ++ concat [cs | (_, _, cs, _) <- added]
                  allPs = basePs ++ concat [ls | (_, _, _, ls) <- added]
                  knowns = M.fromList [(binderId b, k) | (b, k, _, _) <- added]
                  assumed = S.fromList [binderId b | (_, _, cs, ls) <- added, b <- cs ++ ls]
                  scope' = case scopeOf (allCaps ++ allPs) of Scope bEnv _ _ -> Scope bEnv knowns assumed
                  clone = CodeFunction label (if kind == JoinCode then JoinCode else EntryCode) allCaps allPs (functionBody instantiated)
                  (source, templateId) = case target of RootTarget n -> (n, CodeId n); CodeTarget k -> (catalogHomes (cbCatalog env) M.! k, k)
                  origin = CloneOrigin source templateId (zip (map binderId (caps ++ ps)) (map (Just . binderId) (baseCaps ++ basePs)))
              pure (Right (label, clone, scope', S.fromList (map (binderId . selected' . fst) picks), origin))

freshCallback :: CbEnv -> Known -> CbM ([Scheme], [Type], Type, (S.Set Int, S.Set Int))
freshCallback env (Known target _ leading) = do
  first <- gets nextType
  (captureSchemes, parameters, result, flex, next) <- case target of
    CodeTarget label -> do
      let c = catalogContracts (cbCatalog env) M.! label
          (qs, rs) = contractQuantifiers c
          full = foldr TFn (contractResult c) (contractParameters c)
          (sub, vars, next) = U.freshSubstitution first (Forall qs rs full)
      pure (map (U.applyScheme sub . fst) (contractCaptures c), map (U.applyType sub) (contractParameters c), U.applyType sub (contractResult c), vars, next)
    RootTarget n -> do
      sc <- maybe (cbBad env ("missing callback signature: " ++ n)) pure (M.lookup n (catalogSchemas (cbCatalog env)))
      nArgs <- maybe (cbBad env "callback has no physical arity") pure (targetArity env target)
      let (full, vars, next) = U.freshen first sc
          peel 0 ty = Just ([], ty)
          peel k (TFn a b) = do (as, r) <- peel (k - 1) b; pure (a : as, r)
          peel _ _ = Nothing
      (as, r) <- maybe (cbBad env "callback physical interface exceeds its type") pure (peel nArgs full)
      pure ([], as, r, vars, next)
  modify (\w -> w {nextType = next})
  cbRequire env "callback is already saturated" (length leading < length parameters)
  pure (captureSchemes, take (length leading) parameters, foldr TFn result (drop (length leading) parameters), flex)
freshCallback env (KnownRec _) = cbBad env "freshCallback on callback record"

arrows :: Type -> ([Type], Type)
arrows t = case t of TFn a b -> let (as, r) = arrows b in (a : as, r); _ -> ([], t)

headName :: Type -> [String]
headName t = case t of TC n -> [n]; TAp f _ -> headName f; _ -> []

resultHead :: Type -> Maybe String
resultHead ty = case ty of TC h -> Just h; TAp f _ -> resultHead f; _ -> Nothing

poly :: Scheme -> Bool
poly (Forall ts rs _) = not (null ts && null rs)

plain :: Type -> Bool
plain ty = case ty of
  TC n -> n `elem` ["Int", "Bool", "String", "F32", "F64", "Unit"]
  TLayout _ -> True
  TTupT xs -> all plain xs
  TRec row -> fields row
  _ -> False
  where
    fields RNil = True
    fields (RExt _ t rest) = plain t && fields rest
    fields (RV _) = False

nodes :: Expr -> Int
nodes e = 1 + getSum (getConst (mapChildrenM (Const . Sum . nodes) e))
