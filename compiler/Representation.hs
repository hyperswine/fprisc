{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE LambdaCase #-}
-- Whole-program representation inference and finite type/representation
-- specialization (C2) for the standalone ARC and raw builtin ABIs.
--
-- Type specialization is enabled by default. `FPR_NO_TYPE_SPEC=1` disables
-- cloning while preserving checked generic slots and their conversion ABI:
--   1. Each connected data-type instance (`Data tid inst`) tracks its own field
--      representations so distinct instantiations of a polymorphic container or
--      pair (e.g. `List Int` vs `List Word`, or `List IPair` vs `List WPair`)
--      do not collide on a single global `(tid, variant, field)` slot, while
--      values that meet through a shared binding, branch or `==` still unify
--      their instances and reject incompatible element kinds.
--   2. Non-exported polymorphic functions called with distinct argument
--      representations are cloned per representation signature. Expanding
--      polymorphic recursion is refused, rather than hidden behind an arbitrary
--      Core-size cap or an invalid "uniform" fallback. Checked generic graphs
--      use the typed pass's tagged fallback instead. Actual image admission
--      belongs to the selected target linker; hosted compiler cost is gated
--      by the compile-budget suite.
module Representation
  ( solveDirect,
    solveUnit,
    Kind (..),
    primitiveShape,
  ) where

import Core.Primitives (linkerSymbolPrefix)
import Control.Monad (foldM, forM, forM_, mapAndUnzipM, unless, when, zipWithM_)
import Control.Monad.State.Strict
import Core.Identity (freshLocalName)
import Core.Syntax (Core (..), Name, Prog, spineOf, representationNode, traverseCoreChildren)
import Data.List (intercalate, isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.IntMap.Strict as IM
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import qualified Arc.Uniform as UniformBoundary
import Representation.Primitives (primitiveShape)
import Representation.Types

-- Infer the representation of a unit with direct entries and no constructor
-- substitution. Ownership lowering supplies its own entry and constructor plan.
solveDirect :: Int -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature ->
  Prog -> Either String (Prog, UnitFacts, [(String,String)])
solveDirect capacity layouts typeSpec pinned declarations input =
  solveUnit (productLayouts capacity layouts) layouts typeSpec pinned M.empty
    (UniformBoundary.directEntries declarations input)

solveUnit :: M.Map String ProductShape -> LayoutTable -> Bool -> S.Set String ->
  M.Map Name (Int,Int,Int) -> UniformBoundary.EntryPlan -> Either String (Prog,UnitFacts,[(String,String)])
solveUnit shapes layouts typeSpec pinned constructors (UniformBoundary.EntryPlan declarations workers input) = do
  mapM_ (layoutKind layouts) (M.keys layouts)
  evalStateT (runSolveUnit env) initSt
  where
    -- Disabling cloning does not erase the distinction between a checked raw
    -- graph and a tagged generic graph. Conversion can coexist with rollback.
    separate = typeSpec || not (M.null layouts) || any uniformSignature (M.elems declarations)
    env = SolveEnv
      { seShapes = shapes,
        seLayouts = layouts,
        seTypeSpec = typeSpec,
        seSeparate = separate,
        sePinned = pinned,
        seConstructors = constructors,
        seDeclarations = declarations,
        seWorkers = workers,
        seInput = input
      }
    initSt = St 0 M.empty M.empty IM.empty M.empty [] M.empty M.empty M.empty S.empty S.empty [] [] layouts M.empty M.empty M.empty

-- Helpers

data SolveEnv = SolveEnv
  { seShapes :: M.Map String ProductShape,
    seLayouts :: LayoutTable,
    seTypeSpec :: Bool,
    seSeparate :: Bool,
    sePinned :: S.Set String,
    seConstructors :: M.Map Name (Int, Int, Int),
    seDeclarations :: M.Map Name CallSignature,
    seWorkers :: M.Map Name Name,
    seInput :: Prog
  }

data Ty
  = Var Int
  | Scalar Kind
  | Uniform
  | Text
  | Data Int Int
  deriving (Eq, Show)

data Storage = BoxedStorage | ScalarStorage Int deriving (Eq, Show)

-- A finite snapshot of an argument's representation graph. Labels come from
-- the finite source program (nominal types, constructor slots and scalar
-- kinds); back edges are nominal leaves, never inference-variable identities.
-- Homeomorphic embedding detects growing recursive instantiations without
-- imposing a code-size, clone-count or recursion-depth constant.
data RepTree = RepTree String [RepTree] deriving (Eq, Show)

embeds :: RepTree -> RepTree -> Bool
embeds a@(RepTree label xs) (RepTree label' ys) =
  (label == label' && length xs == length ys && and (zipWith embeds xs ys))
    || any (embeds a) ys

data St = St
  { next :: Int,
    subs :: M.Map Int Ty,
    dataSubs :: M.Map Int Int,
    marks :: OccurrenceFacts Ty,
    fields :: M.Map (Int, Int, Int, Int) Ty,
    projections :: [(Ty, Int, Ty)],
    progDefs :: Prog,
    sigs :: M.Map Name ([Ty], Ty),
    instancesBySource :: M.Map Name (M.Map [String] Name),
    inferredFns :: S.Set Name,
    activeFns :: S.Set Name,
    activeInstances :: [(Name, Name, [RepTree])],
    declined :: [(Name, String)],
    checkedLayouts :: LayoutTable,
    layoutInstances :: M.Map String Ty,
    conversions :: M.Map Int (Ty, Ty),
    storageChoices :: M.Map Int Storage
  }

type G = StateT St (Either String)

uniformSignature :: CallSignature -> Bool
uniformSignature sc = let (ps, r) = signatureParts sc in Just UniformRep `elem` (r : ps)

-- A checked declaration fixes a *parameter's* representation; the call
-- sites then agree and the uniform entry serves them, so no clone is
-- needed. The result representation never blocks cloning: a function whose
-- parameters are representation-unknown is called at more than one
-- representation, and that is exactly what a clone is for.
hasConcreteDecl :: SolveEnv -> Name -> Bool
hasConcreteDecl env n = case M.lookup n (seDeclarations env) of
  Just ClosedSignature {} -> True
  Just (CallSignature ps _) -> not (null ps) && all (/= Nothing) ps
  Nothing -> False

canClone :: SolveEnv -> Name -> Bool
canClone env n =
  seTypeSpec env
    && S.notMember n (sePinned env)
    && n `notElem` ["main", "machineInterrupt"]
    && not (hasConcreteDecl env n)
    && case M.lookup n (seInput env) of
      Just (ps, _) -> not (null ps)
      Nothing -> False

-- A checked boxed layout is not yet a uniform conversion adapter.
boundary :: LayoutTable -> Maybe Rep -> Bool
boundary layouts (Just (LayoutRep key)) = maybe False ((/= Nothing) . scalarLayout) (M.lookup key layouts)
boundary _ Nothing = False
boundary _ _ = True

freshName :: SolveEnv -> G Name
freshName env = freshLocalName "$rep." (`M.member` seInput env) freshId

withContext :: String -> G a -> G a
withContext label action = StateT $ \before -> case runStateT action before of
  Left why -> Left (why ++ "\n  while " ++ label)
  Right result -> Right result

runSolveUnit :: SolveEnv -> G (Prog, UnitFacts, [(String, String)])
runSolveUnit env = do
  validatePinnedBoundaries env
  sig0 <- traverse (\(ps, _) -> do
    as <- mapM (const fresh) ps
    r <- fresh
    pure (as, r)) (seInput env)
  modify (\s -> s {progDefs = seInput env, sigs = sig0})
  applyDeclarationConstraints env
  constrainMachineInterrupt env
  -- Infer roots first so call-site argument representations flow top-down
  -- into polymorphic helpers; then infer any remaining unreached functions.
  let rootNames =
        [n | n <- ["main", "machineInterrupt"], M.member n (seInput env)]
          ++ [n | n <- S.toList (sePinned env), M.member n (seInput env)]
          ++ [n | n <- M.keys (seInput env), hasConcreteDecl env n]
  mapM_ (inferFunction env) rootNames
  remaining <- gets (M.keys . progDefs)
  mapM_ (inferFunction env) remaining
  -- Projections may also acquire a data type through another projection.
  ps <- gets projections
  solveProjections ps
  forM_ ps $ \(obj, _, _) ->
    resolve obj >>= \t -> case t of
      Var _ -> err "cannot determine projected data layout; use a concrete data type"
      _ -> pure ()
  realizeConversions
  extractUnitFacts env

-- An external entry cannot acquire an ABI from whichever internal call
-- happens to be visited first. The current builtin boundary supports
-- checked scalar/uniform representations. Aggregate export wrappers
-- have already converted their public signatures to uniform slots.
validatePinnedBoundaries :: SolveEnv -> G ()
validatePinnedBoundaries env =
  forM_ (S.toList (sePinned env)) $ \n ->
    when (n `notElem` ["main", "machineInterrupt"] && M.member n (seInput env)) $
      case M.lookup n (seDeclarations env) of
        Just sc | let (ps, r) = signatureParts sc, all (boundary (seLayouts env)) (r : ps) -> pure ()
        _ -> err ("pinned boundary " ++ n ++ " requires a concrete checked representation; no uniform conversion is available")

applyDeclarationConstraints :: SolveEnv -> G ()
applyDeclarationConstraints env =
  forM_ (M.toList (seDeclarations env)) $ \(n, sc) -> withContext ("checking the representation of " ++ n) $ do
    let (params, result) = signatureParts sc
    sMap <- gets sigs
    case M.lookup n sMap of
      Nothing -> err ("checked representation declaration has no function: " ++ n)
      Just (as, r) -> do
        unless (length as == length params) (err ("checked representation declaration changed physical arity: " ++ n))
        zipWithM_ (\a known -> maybe (pure ()) (\rep -> repType (seSeparate env) rep >>= unify a) known) as params
        maybe (pure ()) (\rep -> repType (seSeparate env) rep >>= unify r) result

constrainMachineInterrupt :: SolveEnv -> G ()
constrainMachineInterrupt env = do
  sMap0 <- gets sigs
  case M.lookup "machineInterrupt" sMap0 of
    Nothing -> pure ()
    Just (as, result) -> do
      unless (length as == 3) $ err "machineInterrupt requires cause, pc and trap-value Word arguments"
      mapM_ (`unify` Scalar RawWord) as
      d0 <- freshData (seSeparate env) 0
      unify result d0

extractUnitFacts :: SolveEnv -> G (Prog, UnitFacts, [(String, String)])
extractUnitFacts env = do
  finalProg <- gets progDefs
  finalSigs <- gets sigs
  table <- productInstances env
  let productFor (Data _ inst) = M.lookup inst table
      productFor _ = Nothing
      facts ty = resolve ty >>= \case
        Scalar k -> pure (ValueFacts k False Nothing Nothing)
        nominal@(Data tid inst) -> do
          scalar <- scalarVariant inst
          case scalar of
            Just variant -> do
              payload <- field (tid, inst, variant, 0) >>= facts
              pure (ValueFacts (valueKind payload) True (Just (tid, variant)) (productFor nominal))
            Nothing -> pure (ValueFacts Managed (tid == 0 || tid == 1) Nothing (productFor nominal))
        _ -> pure (ValueFacts Managed False Nothing Nothing)
  values <- gets marks >>= traverse facts
  arguments <- traverse (mapM facts . fst) finalSigs
  results <- if M.null table then pure M.empty else traverse (fmap productFor . resolve . snd) finalSigs
  notes <- gets (reverse . declined)
  pure (finalProg, UnitFacts values arguments results, notes)

-- Unification only attaches unresolved type variables or data instances.
-- Each attachment adds a key. A sweep with no new keys leaves every
-- projection's inputs and candidate fields unchanged.
solveProjections :: [(Ty, Int, Ty)] -> G ()
solveProjections pending = do
  let bindings s = (M.size (subs s), M.size (dataSubs s))
  before <- gets bindings
  forM_ pending $ \(object, index, result) -> resolve object >>= \case
    Data tid inst -> constrainField tid inst index result
    Var _ -> pure ()
    _ -> err "projection from a non-algebraic representation"
  after <- gets bindings
  when (before /= after) (solveProjections pending)

constrainField :: Int -> Int -> Int -> Ty -> G ()
constrainField tid inst index result = do
  table <- gets fields
  forM_ (M.toList table) $ \((t, i, _, k), value) ->
    when (t == tid && i == inst && k == index) (unify result value)

-- Inference-instance ids connect solved occurrences to checked definitions.
productInstances :: SolveEnv -> G (M.Map Int ProductShape)
productInstances env
  | M.null (seShapes env) = pure M.empty
  | otherwise = gets layoutInstances >>= foldM add M.empty . M.toList
  where
    add table (key, ty) = case M.lookup key (seShapes env) of
      Nothing -> pure table
      Just shape -> resolve ty >>= \case
        Data _ inst -> case M.lookup inst table of
          Just other | other /= shape -> err "incompatible checked product value representations"
          _ -> pure (M.insert inst shape table)
        _ -> err "checked product layout lost its nominal representation"

hasProperty :: (Ty -> Bool) -> S.Set (Int, Int) -> Ty -> G Bool
hasProperty predicate seen ty = resolve ty >>= \t -> case t of
  Data tid inst -> do
    i <- resolveData inst
    if S.member (tid, i) seen then pure False else do
      fs <- gets fields
      or <$> mapM (hasProperty predicate (S.insert (tid, i) seen))
        [f | ((t', i', _, _), f) <- M.toList fs, t' == tid, i' == i]
  _ -> pure (predicate t)

-- A uniform slot is an explicit conversion boundary, not an equation
-- between a pointer and raw bits. Try ordinary unification transactionally
-- first; a failed attempt must not constrain either graph.
coerce :: SolveEnv -> Core -> Ty -> Ty -> G Core
coerce env expression actual expected
  | actual == expected = pure expression
  | otherwise = do
      before <- get
      case runStateT (unify actual expected) before of
        Right (_, after) -> put after >> pure expression
        Left why -> do
          sourceUniform <- hasProperty (== Uniform) S.empty actual
          targetUniform <- hasProperty (== Uniform) S.empty expected
          compatible <- uniformCompatible S.empty actual expected
          unless ((sourceUniform || targetUniform) && compatible) (lift (Left why))
          constructOrConvert env expression actual expected

markAs :: Ty -> Core -> G Core
markAs ty expression = do
  key <- case expression of
    CRepOccurrence k _ -> pure k
    _ -> freshId
  modify (\s -> s {marks = IM.insert key ty (marks s)})
  pure (CRepOccurrence key (representationNode expression))

-- Build a value directly in its destination field layout. Evaluate all
-- source fields once, in order, before promoting any of them; allocating
-- conversions must not move ahead of a later field's observable effect.
constructOrConvert :: SolveEnv -> Core -> Ty -> Ty -> G Core
constructOrConvert env expression actual expected = case representationNode expression of
  CMk tid variant values -> do
    source <- resolve actual; target <- resolve expected
    fs <- gets fields
    case (source, target) of
      (Data t i, Data u j) | tid == t && t == u -> do
        let slots inst = mapM (\k -> M.lookup (tid, inst, variant, k) fs) [0 .. length values - 1]
        case (slots i, slots j) of
          (Just from, Just to) -> do
            names <- mapM (const (freshName env)) values
            vars <- sequence (zipWith markAs from (map CVar names))
            converted <- sequence (zipWith3 (coerce env) vars from to)
            node <- markAs expected (CMk tid variant converted)
            foldM (\body (name, value) -> markAs expected (CLet name value body)) node
              (reverse (zip names values))
          _ -> defer
      _ -> defer
  CLet n a b -> coerce env b actual expected >>= markAs expected . CLet n a
  CIf c a b -> do
    annotations <- gets marks
    a' <- coerce env a (fromMaybe actual (occurrenceFact annotations a)) expected
    b' <- coerce env b (fromMaybe actual (occurrenceFact annotations b)) expected
    markAs expected (CIf c a' b')
  _ -> defer
  where
    defer = do
      n <- freshId
      let converted = CConvertRep n expression
      modify (\s -> s {conversions = M.insert n (actual, expected) (conversions s)})
      markAs expected converted

uniformCompatible :: S.Set (Int, Int, Int) -> Ty -> Ty -> G Bool
uniformCompatible seen a b = do
  x <- resolve a; y <- resolve b
  case (x, y) of
    _ | x == y -> pure True
    (Uniform, _) -> pure True
    (_, Uniform) -> pure True
    (Var _, _) -> pure True
    (_, Var _) -> pure True
    (Text, Scalar Managed) -> pure True
    (Scalar Managed, Text) -> pure True
    (Data t i, Data u j) | t == u -> do
      i' <- resolveData i; j' <- resolveData j
      let key = (t, i', j')
      if S.member key seen then pure True else do
        fs <- gets fields
        let slots instanceId = M.fromList [((v, k), f) | ((tid, inst, v, k), f) <- M.toList fs, tid == t, inst == instanceId]
        and <$> sequence (M.elems (M.intersectionWith (uniformCompatible (S.insert key seen)) (slots i') (slots j')))
    _ -> pure False

-- Reify only after all calls/projections have supplied their field
-- evidence. Unchanged managed subgraphs need no traversal or copying.
conversionShape :: Ty -> G (Rep, LayoutTable)
conversionShape root = do
  (rep, (_, table)) <- runStateT (visit root) (M.empty, M.empty)
  pure (rep, table)
  where
    visit ty = lift (resolve ty) >>= \t -> case t of
      Scalar k -> pure (ScalarRep k)
      Uniform -> pure UniformRep
      Text -> pure TextRep
      Var _ -> lift (err "unresolved representation at uniform boundary")
      Data tid inst -> do
        if tid == 0 || tid == 1 then pure (DataRep tid) else do
          i <- lift (resolveData inst)
          seen <- gets fst
          case M.lookup (tid, i) seen of
            Just key -> pure (LayoutRep key)
            Nothing -> do
              let key = "node" ++ show (M.size seen)
              modify (\(ns, ls) -> (M.insert (tid, i) key ns, ls))
              fs <- lift (gets fields)
              evidence <- lift (gets checkedLayouts)
              let observed = M.fromListWith max [(v, k + 1) | ((t', i', v, k), _) <- M.toList fs, t' == tid, i' == i]
                  declared = M.unionsWith max [M.map length vs | def <- M.elems evidence, let (t', vs) = layoutParts def, t' == tid]
                  variants = M.unionWith max observed declared
              vs <- mapM (\(v, arity) -> do
                members <- mapM (\k -> case M.lookup (tid, i, v, k) fs of
                  Just member -> Just <$> visit member
                  Nothing -> lift (err "incomplete field evidence at uniform boundary")) [0 .. arity - 1]
                pure (v, members)) (M.toAscList variants)
              choice <- lift (gets (M.lookup i . storageChoices))
              def <- case choice of
                Just (ScalarStorage variant) -> case lookup variant vs of
                  Just [Just payload] -> pure (ScalarLayoutDef tid variant payload)
                  _ -> lift (err "incomplete scalar field evidence at uniform boundary")
                _ -> pure (LayoutDef tid (M.fromList vs))
              modify (\(ns, ls) -> (ns, M.insert key def ls))
              pure (LayoutRep key)

containsScalar :: S.Set Int -> Ty -> G Bool
containsScalar seen ty = resolve ty >>= \t -> case t of
  Data tid inst | S.notMember inst seen -> do
    info <- scalarVariant inst
    if info /= Nothing then pure True else do
      fs <- gets fields
      or <$> mapM (containsScalar (S.insert inst seen))
        [f | ((t', i', _, _), f) <- M.toList fs, t' == tid, i' == inst]
  _ -> pure False

realizeConversions :: G ()
realizeConversions = do
  pending <- gets conversions
  plans <- traverse (\(a, b) -> do x <- conversionShape a; y <- conversionShape b; pure (x, y, b)) pending
  definitions <- gets progDefs
  oldMarks <- gets marks
  modify (\s -> s {marks = IM.empty})
  let rewrite (CRepOccurrence key node) = do
        ty <- maybe (err "missing representation occurrence") pure (IM.lookup key oldMarks)
        case node of
          CConvertRep conversion argument -> do
            ((source, sourceTable), (target, targetTable), result) <-
              maybe (err "missing conversion plan") pure (M.lookup conversion plans)
            value <- rewrite argument
            annotate result (UniformBoundary.convertChecked targetTable "unbox" target
              (UniformBoundary.convert sourceTable "box" source value))
          CApp (CVar op) argument | op `elem` ["print", "str"] -> do
            value <- rewrite argument
            argTy <- maybe (err "missing display argument evidence") pure (occurrenceFact oldMarks argument)
            nominal <- containsScalar S.empty argTy
            displayed <- if nominal then do
              (rep, table) <- conversionShape argTy
              annotate Uniform (UniformBoundary.convert table "box" rep value)
              else pure value
            keep key ty (CApp (CVar op) displayed)
          _ -> traverseCoreChildren (const rewrite) node >>= keep key ty
      rewrite node = traverseCoreChildren (const rewrite) node
      keep key ty node = markAs ty (CRepOccurrence key node)
      -- Conversion builders reuse the already marked operand and
      -- introduce a small tree of calls, descriptors and literals.
      annotate result node = case node of
        CRepOccurrence {} -> pure node
        CStr _ -> markAs Text node
        CInt _ -> markAs (Scalar Managed) node
        CMk tid variant fs -> mapM (annotate result) fs >>= markAs (Data tid 0) . CMk tid variant
        CApp {} -> case spineOf node of
          (CVar callee, args) -> do
            operands <- mapM (annotate result) args
            let ty = if "$uniform.box" `isPrefixOf` callee then Uniform else result
            markAs ty (foldl CApp (CVar callee) operands)
          _ -> err "invalid generated uniform conversion"
        _ -> err "unexpected generated uniform value"
  rewritten <- traverse (traverse rewrite) definitions
  modify (\s -> s {progDefs = rewritten})

inferFunction :: SolveEnv -> Name -> G ()
inferFunction env n = inferDefinition env n n

-- Resolve each binder and its representation together. A clone redirects
-- only free recursive references; parameters and lets retain lexical scope.
inferDefinition :: SolveEnv -> Name -> Name -> G ()
inferDefinition env origin n = do
  done <- gets (S.member n . inferredFns)
  active <- gets (S.member n . activeFns)
  unless (done || active) $ do
    pMap <- gets progDefs
    sMap <- gets sigs
    case (M.lookup n pMap, M.lookup n sMap) of
      (Just (ps, b), Just (as, r)) -> do
        modify (\s -> s {activeFns = S.insert n (activeFns s)})
        ns <- mapM (const (freshName env)) ps
        let localEnv = M.fromList (zip ps (zip ns as))
            -- Generated wrappers already call their worker. The constructor
            -- table is keyed by the original source entry, before redirection.
            global source
              | M.member origin (seWorkers env) = (source, Nothing)
              | otherwise =
                  let name = M.findWithDefault source source (seWorkers env)
                   in (if name == origin then n else name, M.lookup source (seConstructors env))
        b'' <- withContext ("lowering " ++ n) $ do
          (b', t) <- inferValue env False global localEnv b
          coerce env b' t r
        modify
          ( \s ->
              s
                { progDefs = M.insert n (ns, b'') (progDefs s),
                  inferredFns = S.insert n (inferredFns s),
                  activeFns = S.delete n (activeFns s)
                }
          )
      _ -> pure ()

-- The specialization name and growth proof describe the same solved
-- graph. A back edge omits storage from the name but retains it for
-- the embedding test. A zero-field constructor still writes [].
snapshot :: S.Set Int -> Ty -> G (String, RepTree)
snapshot seen ty = resolve ty >>= \case
  Scalar k -> leaf [kindTag k]
  Uniform -> leaf "u"
  Text -> leaf "s"
  Var _ -> leaf "t"
  Data tid inst -> do
    scalar <- scalarVariant inst
    let nominal = "D" ++ show tid
        label = nominal ++ if scalar == Nothing then "b" else "s"
    if S.member inst seen then pure (nominal, RepTree label []) else do
      fs <- gets fields
      children <- forM [(v, i, t) | ((t', j, v, i), t) <- M.toList fs, t' == tid, j == inst] $
        \(variant, index, child) -> do
          (key, tree) <- snapshot (S.insert inst seen) child
          let slot = show variant ++ ":" ++ show index
          pure (slot ++ ":" ++ key, RepTree slot [tree])
      pure (label ++ "[" ++ intercalate "," (map fst children) ++ "]", RepTree label (map snd children))
  where
    leaf label = pure (label, RepTree label [])

inferInstance :: SolveEnv -> Name -> Name -> [Ty] -> G ()
inferInstance env origin target actual = do
  previous <- gets activeInstances
  trees <- mapM (fmap snd . snapshot S.empty) actual
  modify (\s -> s {activeInstances = (origin, target, trees) : previous})
  inferDefinition env origin target
  modify (\s -> s {activeInstances = previous})

inferValue ::
  SolveEnv ->
  Bool ->
  (Name -> (Name, Maybe (Int, Int, Int))) ->
  M.Map Name (Name, Ty) ->
  Core ->
  G (Core, Ty)
inferValue env uniformFields global localEnv e = do
  let infer = inferValue env False global
      construct tid variant argExprs = do
        let checkField x = infer localEnv (if uniformFields then CRequireRep UniformRep x else x)
        (values, types) <- mapAndUnzipM checkField argExprs
        d <- freshData (seSeparate env) tid
        inst <- dataInstance d
        forM_ (zip [0 ..] types) $ \(i, t) -> field (tid, inst, variant, i) >>= unify t
        pure (CMk tid variant values, d)
  (e', t) <- case e of
    CInt _ -> pure (e, Scalar Managed)
    CStr _ -> pure (e, Text)
    CVar source -> case M.lookup source localEnv of
      Just (local, t) -> pure (CVar local, t)
      Nothing -> do
        let (n, _) = global source
        pMap <- gets progDefs
        case M.lookup n pMap of
          -- Every occurrence of a nullary constructor allocates its own
          -- instance: a `Nil` shared across two containers of one nominal
          -- type would otherwise make `List Int` and `List Word` meet and
          -- merge, which is exactly the case C2 must keep apart.
          Just ([], body) | CMk tid _ [] <- representationNode body -> do
            d <- freshData (seSeparate env) tid
            pure (CVar n, d)
          _ -> do
            (target, _, r) <- applyCall env n [] []
            pure (CVar target, r)
    CLet n a b -> do
      (a', t) <- infer localEnv a
      local <- freshName env
      (b', tb) <- infer (M.insert n (local, t) localEnv) b
      pure (CLet local a' b', tb)
    CIf c a b -> do
      (c', tc) <- infer localEnv c
      d1 <- freshData (seSeparate env) 1
      condition <- coerce env c' tc d1
      (a', ta) <- infer localEnv a
      (b', tb) <- infer localEnv b
      aUniform <- hasProperty (== Uniform) S.empty ta
      bUniform <- hasProperty (== Uniform) S.empty tb
      if aUniform && not bUniform
        then do converted <- coerce env a' ta tb; pure (CIf condition converted b', tb)
        else do converted <- coerce env b' tb ta; pure (CIf condition a' converted, ta)
    CMk tid v fs -> construct tid v fs
    CTagEq tid v x -> do
      (x', t) <- infer localEnv x
      rt <- resolve t
      d1 <- freshData (seSeparate env) 1
      if rt == Uniform then do
        tag <- markAs (Scalar Managed) (CInt (toInteger tid))
        variant <- markAs (Scalar Managed) (CInt (toInteger v))
        pure (foldl CApp (CVar "$uniform.tagEq") [x', tag, variant], d1)
      else do
        d <- freshData (seSeparate env) tid
        unify t d
        pure (CTagEq tid v x', d1)
    CProj i x -> do
      (x', a) <- infer localEnv x
      ra <- resolve a
      if ra == Uniform then do
        index <- markAs (Scalar Managed) (CInt (toInteger i))
        pure (foldl CApp (CVar "$uniform.project") [x', index], Uniform)
      else do
        b <- fresh
        case ra of
          Data tid inst -> constrainField tid inst i b
          _ -> pure ()
        modify (\s -> s {projections = (a, i, b) : projections s})
        pure (CProj i x', b)
    -- An open-row update dispatches over several nominal record shapes.
    -- Establish its tagged result at each branch before their unrelated
    -- native layouts meet. Lets retain their original strict evaluation.
    CRequireRep UniformRep (CIf c a b) ->
      infer localEnv (CIf c (CRequireRep UniformRep a) (CRequireRep UniformRep b))
    CRequireRep UniformRep (CLet n a b) ->
      infer localEnv (CLet n a (CRequireRep UniformRep b))
    CRepOccurrence {} -> err "unexpected occurrence in representation input"
    CConvertRep {} -> err "unresolved conversion in representation input"
    CRequireRep rep value -> do
      (value', actual) <- inferValue env (rep == UniformRep) global localEnv value
      expected <- repType (seSeparate env) rep
      converted <- coerce env value' actual expected
      pure (converted, expected)
    CApp {} ->
      let (f, as) = spineOf e
       in case f of
            CVar n | M.notMember n localEnv ->
              case global n of
                (_, Just (tid, v, arity))
                  | length as == arity -> construct tid v as
                  -- Its saturated prefix produces a value, which cannot be called.
                  | arity > 0 && length as > arity -> err "indirect calls and partial applications are not supported yet"
                (name, _) -> directCall env (infer localEnv) name as
            _ -> err "indirect calls and partial applications are not supported yet"
    CErr _ -> (\t -> (e, t)) <$> fresh
    CLam {} -> err "lambda survived lifting"
  marked <- markAs t e'
  pure (marked, t)

directCall :: SolveEnv -> (Core -> G (Core, Ty)) -> Name -> [Core] -> G (Core, Ty)
directCall env inferArgument name as = do
  (as', actualTys) <- mapAndUnzipM inferArgument as
  names <- mapM (const (freshName env)) as'
  vars <- sequence (zipWith markAs actualTys (map CVar names))
  (target, converted, r) <- applyCall env name vars actualTys
  if converted == vars
    then do
      modify (\s -> s {marks = foldr IM.delete (marks s) [key | CRepOccurrence key _ <- vars]})
      pure (foldl CApp (CVar target) as', r)
    else do
      -- Boundary checks/boxing run after source argument
      -- evaluation, including effects in later arguments.
      invocation <- markAs r (foldl CApp (CVar target) converted)
      body <- foldM (\b (argName, value) -> markAs r (CLet argName value b)) invocation
        (reverse (zip names as'))
      pure (body, r)

applyCall :: SolveEnv -> Name -> [Core] -> [Ty] -> G (Name, [Core], Ty)
applyCall env n actualExprs actual = do
  sMap <- gets sigs
  case M.lookup n sMap of
    Just (expected, result) -> do
      unless (length actual == length expected) $
        err ("partial/over-application of " ++ n ++ " is not supported yet")
      if not (canClone env n) || null actualExprs
        then do
          converted <- sequence (zipWith3 (coerce env) actualExprs actual expected)
          inferFunction env n
          pure (n, converted, result)
        else do
          views <- mapM (snapshot S.empty) actual
          let key = map fst views
          known <- gets (M.lookup n . instancesBySource)
          case known of
            Nothing -> do
              modify (registerInstance n key n)
              zipWithM_ unify actual expected
              inferInstance env n n actual
              pure (n, actualExprs, result)
            Just targets | Just target <- M.lookup key targets -> do
              let (expT, resT) = sMap M.! target
              zipWithM_ unify actual expT
              inferFunction env target
              pure (target, actualExprs, resT)
            _ -> do
              (target, resT) <- instantiateClone env n key (map snd views) actual
              pure (target, actualExprs, resT)
    Nothing | linkerSymbolPrefix `isPrefixOf` n -> do
      unless (null actual) $ err ("partial/over-application of " ++ n ++ " is not supported yet")
      pure (n, [], Scalar RawAddr)
    Nothing -> case primitiveShape n of
      Nothing -> err ("unsupported primitive or function value: " ++ n)
      Just (PrimitiveShape params result) -> do
        unless (length actual == length params) $
          err ("partial/over-application of " ++ n ++ " is not supported yet")
        anyT <- fresh
        let ty AnyValue = pure anyT
            ty (KnownValue rep) = repType (seSeparate env) rep
        expected <- mapM ty params
        resT <- ty result
        converted <- sequence (zipWith3 (coerce env) actualExprs actual expected)
        pure (n, converted, resT)

registerInstance :: Name -> [String] -> Name -> St -> St
registerInstance origin key target state = state
  { instancesBySource = M.insertWith M.union origin (M.singleton key target) (instancesBySource state) }

instantiateClone :: SolveEnv -> Name -> [String] -> [RepTree] -> [Ty] -> G (Name, Ty)
instantiateClone env n key trees actual = do
  active <- gets activeInstances
  reused <- reuseActive [target | (origin, target, _) <- active, origin == n]
  case reused of
    Just answer -> pure answer
    Nothing -> newClone env n key trees actual
  where
    -- A recursive list accumulator can expose more constructor fields
    -- than its first call did, without changing its representation. Try
    -- the active equation first, transactionally: a failed unification
    -- must not leak partial field/variable bindings into a new clone.
    reuseActive [] = pure Nothing
    reuseActive (target : rest) = do
      before <- get
      let (expected, result) = sigs before M.! target
      case runStateT (zipWithM_ unify actual expected) before of
        Left _ -> reuseActive rest
        Right (_, after) -> do
          put (registerInstance n key target after)
          pure (Just (target, result))

newClone :: SolveEnv -> Name -> [String] -> [RepTree] -> [Ty] -> G (Name, Ty)
newClone env n key trees actual = do
  let (psOrig, bodyOrig) = seInput env M.! n
  active <- gets activeInstances
  when (any (\(origin, _, earlier) -> origin == n && and (zipWith embeds earlier trees)) active) $
    err ("expanding recursive type specialization of " ++ n
      ++ "; a finite representation graph is required (no uniform conversion is available)")
  pMap <- gets progDefs
  let stem = n ++ "$typespec$" ++ intercalate "_" key
      target =
        if M.notMember stem pMap
          then stem
          else case [c | k <- [1 :: Int ..], let c = stem ++ "$" ++ show k, M.notMember c pMap] of
            (c : _) -> c
            [] -> stem
  asT <- mapM (const fresh) psOrig
  rT <- fresh
  -- Checked output evidence is a contract on every instantiation, not
  -- only on the first one. (A concrete result does not prevent cloning.)
  case M.lookup n (seDeclarations env) of
    Just sc -> do
      let (params, result) = signatureParts sc
      zipWithM_ (\a known -> maybe (pure ()) (\rep -> repType (seSeparate env) rep >>= unify a) known) asT params
      maybe (pure ()) (\rep -> repType (seSeparate env) rep >>= unify rT) result
    Nothing -> pure ()
  modify
    ( \s ->
        (registerInstance n key target s)
          { progDefs = M.insert target (psOrig, bodyOrig) (progDefs s),
            sigs = M.insert target (asT, rT) (sigs s)
          }
    )
  zipWithM_ unify actual asT
  inferInstance env n target actual
  pure (target, rT)

freshId :: G Int
freshId = do
  s <- get
  put s {next = next s + 1}
  pure (next s)

fresh :: G Ty
fresh = Var <$> freshId

freshData :: Bool -> Int -> G Ty
freshData False tid = pure (Data tid 0)
freshData True tid = Data tid <$> freshId

err :: String -> G a
err = lift . Left . ("raw ABI: " ++)

resolveData :: Int -> G Int
resolveData i =
  gets (M.lookup i . dataSubs) >>= maybe (pure i) resolveData

dataInstance :: Ty -> G Int
dataInstance (Data _ i) = resolveData i
dataInstance _ = pure 0

resolve :: Ty -> G Ty
resolve (Var n) = gets (M.lookup n . subs) >>= maybe (pure (Var n)) resolve
resolve (Data tid i) = Data tid <$> resolveData i
resolve t = pure t

prettyTy :: Ty -> String
prettyTy = \case
  Var n -> "Var " ++ show n
  Scalar k -> "Scalar " ++ show k
  Uniform -> "Uniform"
  Text -> "Text"
  Data tid _ -> "Data " ++ show tid

unify :: Ty -> Ty -> G ()
unify a b = do
  x <- resolve a
  y <- resolve b
  case (x, y) of
    _ | x == y -> pure ()
    -- Strings and tagged/managed values share the same one-word ARC
    -- representation. Result Ok/Err projections may meet both variants;
    -- the source type checker already enforces their semantic types.
    (Text, Scalar Managed) -> pure ()
    (Scalar Managed, Text) -> pure ()
    (Data t1 i1, Data t2 i2)
      | t1 == t2 -> do
          choices <- gets storageChoices
          let aChoice = M.lookup i1 choices; bChoice = M.lookup i2 choices
          case (aChoice, bChoice) of
            (Just xChoice, Just yChoice) | xChoice /= yChoice -> err "incompatible checked storage representations"
            _ -> pure ()
          let chosen = case bChoice of Just _ -> bChoice; _ -> aChoice
          modify (\s -> s {dataSubs = M.insert i1 i2 (dataSubs s),
            storageChoices = maybe (storageChoices s) (\choice -> M.insert i2 choice (storageChoices s)) chosen})
          fs <- gets fields
          let pairs = [((v, k), ty) | ((t, i, v, k), ty) <- M.toList fs, t == t1, i == i1]
          forM_ pairs $ \((v, k), ty1) -> do
            ty2 <- field (t1, i2, v, k)
            unify ty1 ty2
    (Var n, t) -> modify (\s -> s {subs = M.insert n t (subs s)})
    (t, Var n) -> modify (\s -> s {subs = M.insert n t (subs s)})
    _ ->
      err
        ( "incompatible representations "
            ++ prettyTy x
            ++ " and "
            ++ prettyTy y
            ++ "; specialize the function or data type for each representation"
        )

-- The instance supplied here has already been resolved through dataSubs.
scalarVariant :: Int -> G (Maybe Int)
scalarVariant inst = gets (M.lookup inst . storageChoices) >>= \case
  Just (ScalarStorage variant) -> pure (Just variant)
  _ -> pure Nothing

field :: (Int, Int, Int, Int) -> G Ty
field (tid, inst0, v, k) = do
  inst <- resolveData inst0
  let key = (tid, inst, v, k)
  m <- gets fields
  case M.lookup key m of
    Just t -> pure t
    Nothing -> do
      t <- fresh
      modify (\s -> s {fields = M.insert key t (fields s)})
      pure t

repType :: Bool -> Rep -> G Ty
repType typeSpec = \case
  UniformRep -> pure Uniform
  ScalarRep k -> pure (Scalar k)
  TextRep -> pure Text
  DataRep tid -> freshData typeSpec tid
  LayoutRep key -> do
    existing <- gets (M.lookup key . layoutInstances)
    case existing of
      Just ty -> resolve ty
      Nothing -> do
        table <- gets checkedLayouts
        case M.lookup key table of
          Nothing -> err ("missing checked layout " ++ key)
          Just def -> do
            let (tid, variants) = layoutParts def
            ty <- freshData typeSpec tid
            inst <- dataInstance ty
            modify (\s -> s {layoutInstances = M.insert key ty (layoutInstances s),
              storageChoices = M.insert inst (maybe BoxedStorage (ScalarStorage . fst) (scalarLayout def)) (storageChoices s)})
            forM_ (M.toList variants) $ \(v, fs) ->
              forM_ (zip [0 ..] fs) $ \(i, known) -> do
                f <- field (tid, inst, v, i)
                maybe (pure ()) (\rep -> repType typeSpec rep >>= unify f) known
            pure ty
