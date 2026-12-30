{-# LANGUAGE LambdaCase, TupleSections #-}
-- Intent: The way from a checked program to typed semantic Core. `prepareChecked`
-- makes a plan for each definition from the evidence that inference recorded, never
-- from a second look at the source; `specializeCheckedSource` copies generic
-- definitions for the structures they are used with; the `select...` functions lower
-- the definitions that a caller picks. One without a plan, or clauses that are not the
-- checked ones, is an error: there is no other lowering to fall back on.
--
-- Inference-guided semantic Core construction. This frontend owns source
-- evidence and selection, without performing native layout, closing or erasure.
module Frontend.Desugar.Typed
  (CheckedPlans,prepareChecked,checkedNames,checkedDeclines,checkedCallArities,
   CheckedUnit,selectCheckedUnit,checkedUnitTops,checkedUnitNames,
   SpecializedSource,specializeCheckedSource,specializeCheckedSourceFor,specializedTops,specializedArities,reachableSpecialized,checkedTransportCatalog,
   SourceSelection,selectionProgram,selectionConstructors,selectUnit,selectSpecialized,selectClauses) where
import Core.Identity
import qualified Type.Syntax as Calling
import Core.Typed.Parametric (Catalog(..))
import Core.Typed.Instantiate (constructorFunction)
import qualified Core.Typed.Syntax as T
import Core.Syntax (assumptionText)
import qualified Core.Typed.Program as Program
import Core.Primitives (primArities)
import qualified Core.Typed.Walk as Walk
import Core.Typed.Verify (instanceOf,sameType)
import qualified Core.Typed.Specialize as Specialize
import Compiler.VectorLayout
import Compiler.Trap
import Type.Syntax (Type(..),Row(..),Scheme(..))
import qualified Type.Substitution as Type
import Ownership.Shape (LShape(..))
import Ownership.TypeShape (linShapeT)
import Frontend.Syntax
import Frontend.Traverse (isCoveredArm, sourceGroups)
import Infer.Result
import qualified Infer.Evidence as E
import Infer.Elaboration
import Precond (checkedName, openDivision)
import qualified Struct
import Control.Monad (forM,unless)
import Data.List (sort)
import Data.Binary (encode)
import qualified Data.Map.Strict as M
import qualified Data.IntMap.Strict as IM
import qualified Data.Set as S

data CheckedPlans = Plans
  { planNamespace :: Namespace, planTypes :: T.TypeContext,
    planEntries :: M.Map String Plan, planDeclines :: [(String,String)],
    planSource :: [STop], planSpecialization :: Specialize.Context,
    planSignatures :: Struct.Sigs, planStructures :: Struct.Structs,
    planAssumptions :: M.Map ExprId Program.RecursiveAssumption,
    planDeclarations :: M.Map String Calling.Calling }

data SpecializedSource = SpecializedSource CheckedPlans [STop] Specialize.Specialized (M.Map String T.Function)

specializeCheckedSource :: CheckedPlans -> Either [String] SpecializedSource
specializeCheckedSource plans = specializeCheckedSourceWith plans (planEntries plans)

-- Specialize only the checked plans reachable from `roots` (plus structure
-- method implementations for structures actually referenced alongside a
-- reachable generic function). Unreachable prelude/lib definitions stay
-- unlowered, avoiding wasted work on small scripts.
specializeCheckedSourceFor :: S.Set String -> CheckedPlans -> Either [String] SpecializedSource
specializeCheckedSourceFor roots plans =
  let spec = planSpecialization plans
      entries = planEntries plans
      generics = M.keysSet (Specialize.genericParameters spec)
      structs = Specialize.structures spec
      membersByStruct = M.fromListWith S.union
        [ (takeWhile (/= '.') raw, S.singleton entry)
        | (raw, entry) <- M.toList (Specialize.memberEntries spec)
        ]
      go needed addedStructs =
        let globals = S.unions [planGlobals p | n <- S.toList needed, Just p <- [M.lookup n entries]]
            hasGeneric = not (S.null (needed `S.intersection` generics))
            newStructs = if hasGeneric then (globals `S.intersection` structs) S.\\ addedStructs else S.empty
         in if S.null newStructs
              then needed
              else
                let extraRoots = S.unions [M.findWithDefault S.empty s membersByStruct | s <- S.toList newStructs]
                    needed' = needed `S.union` reachablePlanNames entries extraRoots
                 in go needed' (addedStructs `S.union` newStructs)
      finalNeeded = go (reachablePlanNames entries roots) S.empty
   in specializeCheckedSourceWith plans (M.restrictKeys entries finalNeeded)

specializeCheckedSourceWith :: CheckedPlans -> M.Map String Plan -> Either [String] SpecializedSource
specializeCheckedSourceWith plans _ | declines@(_:_) <- checkedDeclines plans = Left [name ++ ": " ++ why | (name, why) <- declines]
specializeCheckedSourceWith plans selectedPlans = do
  let templates = M.mapWithKey (lowerPlan plans) selectedPlans
  typed <- either (Left . (:[])) Right (Specialize.specialize (planNamespace plans) (planSpecialization plans) templates)
  unless (null (Specialize.declines typed)) (Left [name ++ ": " ++ why | (name, why) <- Specialize.declines typed])
  if M.null (Specialize.cloneRecipes typed)
    then Right (SpecializedSource plans (Struct.erasePSig (planSource plans)) typed templates)
    else do
      let (errors, tops) = Struct.projectSpecialization (Specialize.cloneRecipes typed)
            (planSignatures plans) (planStructures plans) (planSource plans)
      case errors of
        [] -> Right (SpecializedSource plans (Struct.erasePSig tops) typed templates)
        _ -> Left errors

specializedTops :: SpecializedSource -> [STop]
specializedTops (SpecializedSource _ tops _ _) = tops

specializedArities :: SpecializedSource -> M.Map String Int
specializedArities (SpecializedSource _ _ typed _) = M.map (length . T.functionParameters) (Specialize.functions typed)

reachableSpecialized :: SpecializedSource -> S.Set String -> S.Set String
reachableSpecialized (SpecializedSource _ _ typed _) roots = go S.empty (S.toList (S.intersection roots available))
  where
    fns = Specialize.functions typed
    available = M.keysSet fns
    go seen [] = seen
    go seen (n : rest)
      | S.member n seen = go seen rest
      | otherwise = case M.lookup n fns of
          Nothing -> go seen rest
          Just fn ->
            let next = S.toList (Walk.referencedGlobals (T.functionBody fn) `S.intersection` available)
             in go (S.insert n seen) (next ++ rest)

-- The actual checked source of separately emitted imports, prior to layout or
-- callback specialization. Neither signatures nor an absent fallback body
-- certify what a library does with its abstract argument.
checkedTransportCatalog :: SpecializedSource -> Catalog
checkedTransportCatalog (SpecializedSource plans _ _ bodies) =
  Catalog bodies (Specialize.globalSchemes (planSpecialization plans)) (M.withoutKeys constructors bound)
  where
    tops = planSource plans
    T.TypeContext _ constructors = planTypes plans
    bound = S.fromList ([n | TBind n _ _ _ <- tops] ++ [n | TSig n _ _ <- tops])

-- An owned projection of one checking run, including the exact elaborated
-- clauses its plans describe. Clients cannot pair it with rewritten bodies.
data CheckedUnit = CheckedUnit CheckedPlans [STop] (S.Set String)

selectCheckedUnit :: CheckedPlans -> S.Set String -> Either String CheckedUnit
selectCheckedUnit plans names = do
  let source = planSource plans
      available = S.fromList [n | TBind n _ _ _ <- source]
      missing = names S.\\ available
  unless (S.null missing) (Left ("checked unit: absent definitions: " ++ unwords (S.toAscList missing)))
  pure (CheckedUnit plans (Struct.erasePSig [t | t@(TBind n _ _ _) <- source, n `S.member` names]) names)

checkedUnitTops :: CheckedUnit -> [STop]
checkedUnitTops (CheckedUnit _ tops _) = tops

checkedUnitNames :: CheckedUnit -> S.Set String
checkedUnitNames (CheckedUnit _ _ names) = names

checkedCallArities :: CheckedPlans -> M.Map String Int
checkedCallArities plans = M.fromList [(n, length ps) | TBind n ps _ _ <- planSource plans]

checkedNames :: CheckedPlans -> S.Set String
checkedNames = M.keysSet . planEntries

checkedDeclines :: CheckedPlans -> [(String, String)]
checkedDeclines = planDeclines

prepareChecked :: InferenceResult -> Either String CheckedPlans
prepareChecked result = do
  evidence <- case inferenceEvidence result of
    Right (Just e) -> Right e
    Left reason -> Left reason
    _ -> Left "typed Core requires a checked inference result"
  let pEnv = buildPrepEnv result evidence
      groups = prepGroups pEnv
      answers = [(name, planEntry pEnv name cls) | (name, cls) <- M.toList groups]
      types = T.TypeContext [n | TType n True _ _ <- inferenceTops result] (M.map eraseInfScheme (inferenceConstructors result))
  case [(name, why) | (name, Left (Corrupt why)) <- answers] of
    (name, why) : _ -> Left ("invalid checked lowering evidence for " ++ name ++ ": " ++ why)
    [] -> do
      let source = inferenceTops result
          layoutContracts = prepLayoutContracts pEnv
          calling = M.fromList [(name, eraseInfScheme (layoutCallingScheme c)) | (name, c) <- M.toList layoutContracts, layoutContractOwner c == GlobalLayout name]
          schemas = calling `M.union` M.map eraseInfScheme (inferenceSchemes result) `M.union` M.map eraseInfScheme (inferenceConstructors result)
          context = buildSpecializeContext pEnv types schemas
          recursive = M.fromList [(E.expressionIdentity e, Program.RecursiveAssumption (E.expressionIdentity e) owner target (eraseInfScheme scoped) (eraseInfScheme published))
            | e <- E.evidenceExpressions evidence, Just owner <- [E.expressionOwner e],
              Just (E.RecursiveReference target scoped published) <- [E.expressionReference e]]
          declarations = M.fromList [(n, decl) | (n, Forall _ _ ty) <- M.toList schemas,
            Just ((ps, _, _) : _) <- [M.lookup n groups], Just decl <- [Calling.calling (length ps) ty]]
      pure (Plans (E.evidenceNamespace evidence) types (M.fromList [(n, p) | (n, Right p) <- answers])
        [(n, why) | (n, Left (Deferred why)) <- answers] source context (inferenceSignatures result)
        (inferenceStructures result) recursive declarations)

-- A checked semantic program. Every selected owner has a typed plan: there
-- is no second lowering to fall back on, so a declined owner is an error that
-- names the owner and the reason.
data SourceSelection = SourceSelection Program.Program (S.Set String)

selectionProgram :: SourceSelection -> Program.Program
selectionProgram (SourceSelection p _) = p

selectionConstructors :: SourceSelection -> S.Set String
selectionConstructors (SourceSelection _ ns) = ns

selectUnit :: S.Set String -> CheckedUnit -> Either String SourceSelection
selectUnit constructors (CheckedUnit plans _ names) = do
  let owned = M.restrictKeys (planEntries plans) names
  requirePlanned plans (names S.\\ M.keysSet owned)
  assemble constructors plans (Specialize.globalSchemes (planSpecialization plans)) (callingArities plans)
    (M.mapWithKey (lowerPlan plans) owned)

-- Callers may submit clauses; exact evidence ownership decides whether they
-- enter the checked program. Clauses that differ from the checked owner are
-- refused.
selectClauses :: S.Set String -> CheckedPlans -> [STop] -> Either String SourceSelection
selectClauses constructors plans tops = do
  let groups = sourceGroups tops
      typed = M.fromList [(name, f) | group@(name, _) <- groups, Just f <- [typedFunction plans group]]
      declined = M.fromList (checkedDeclines plans)
  refuseDeclined (M.fromList [(name, M.findWithDefault "clauses differ from the checked owner" name declined)
    | (name, _) <- groups, name `M.notMember` typed])
  assemble constructors plans (Specialize.globalSchemes (planSpecialization plans)) (callingArities plans) typed

selectSpecialized :: S.Set String -> SpecializedSource -> S.Set String -> Either String SourceSelection
selectSpecialized constructors source@(SpecializedSource checked _ specialized _) selected = do
  let typed = Specialize.functions specialized
      available = M.keysSet typed
  unless (selected `S.isSubsetOf` available) (Left "typed specialization: requested an absent source owner")
  let wanted = M.restrictKeys typed (selected `S.union` Specialize.cloneNames specialized)
      arities = specializedArities source `M.union` callingArities checked
  assemble constructors checked (Specialize.callingSchemes specialized) arities wanted

-- Helpers

data PlanningProblem = Deferred String | Corrupt String

data Plan = Plan [T.Binder] [Clause] [([SPat],[SGuard],SExpr)]
data Clause = Clause [T.Pattern] [GuardPlan] EPlan
data GuardPlan = Boolean EPlan | Matching T.Pattern EPlan
data EPlan = EP E.ExprFact PNode
data PNode = Ref T.Reference | LitInt Integer | LitString String
  | Application EPlan EPlan | Lambda [T.Binder] EPlan
  | HiddenReference T.Reference [T.Expr] | VectorConstructor VectorBuilder T.Expr
  | GeneratedTrap TrapPlan | Assumed String
  | Binding T.Binder [T.Binder] EPlan EPlan | PatternBinding T.Pattern EPlan EPlan
  | RecursiveBinding T.Binder [T.Binder] EPlan EPlan
  | RecursiveLeaf T.Binder EPlan
  | Pipe EPlan EPlan | Sequencing EPlan EPlan | Call2 String EPlan EPlan
  | Call1 String EPlan | ProjectCall1 T.Binder String EPlan
  | NegInt EPlan | NegF64 EPlan | NegF32 EPlan
  | OperatorCall EPlan EPlan EPlan | ProjectCall T.Binder String EPlan EPlan
  | ShortCircuit Bool EPlan EPlan | ResultPipe EPlan EPlan | Cons EPlan EPlan
  | Case EPlan [(T.Pattern,EPlan)] | Note EPlan
  | Tuple [EPlan] | List [EPlan] | Record [(String,EPlan)]
  | Projection EPlan [String] | Update EPlan [([String],EPlan)]
  | Interpolation [Either String (Maybe String,EPlan)] | RenderApplication EPlan String EPlan
  | KeyedTable String EPlan
  | Delay EPlan | Force EPlan

-- A plan that is already a value: evaluating it runs nothing, so its place
-- in the order of evaluation cannot be seen. A global that is not a function
-- is a definition with no parameters, which runs where it is named.
settled :: EPlan -> Bool
settled (EP _ n) = case n of
  Ref (T.Local _) -> True
  Ref (T.Global _ (Forall _ _ (TFn _ _))) -> True
  LitInt _ -> True
  LitString _ -> True
  Lambda _ _ -> True
  Note x -> settled x
  _ -> False

inStoredOrder :: (Ord a) => [a] -> Bool
inStoredOrder ks = ks == sort ks

eraseInfType :: Type -> Type
eraseInfType = \case
  TAp (TC "Inf") a -> TFn (TC "Unit") (eraseInfType a)
  TAp a b -> TAp (eraseInfType a) (eraseInfType b)
  TFn a b -> TFn (eraseInfType a) (eraseInfType b)
  TRec r -> TRec (eraseInfRow r)
  TTupT ts -> TTupT (map eraseInfType ts)
  TLayout t -> TLayout (eraseInfType t)
  t -> t

eraseInfRow :: Row -> Row
eraseInfRow = \case
  RExt f t r -> RExt f (eraseInfType t) (eraseInfRow r)
  r -> r

eraseInfScheme :: Scheme -> Scheme
eraseInfScheme (Forall ts rs ty) = Forall ts rs (eraseInfType ty)

eraseInfShape :: LShape -> LShape
eraseInfShape = \case
  LCon "Inf" _ _ -> LU
  LCon n own as -> LCon n own (map eraseInfShape as)
  LTupS as -> LTupS (map eraseInfShape as)
  LRecS fs open -> LRecS [(f, eraseInfShape s) | (f, s) <- fs] open
  s -> s

data PrepEnv = PrepEnv
  { prepResult :: InferenceResult,
    prepEvidence :: E.Evidence,
    prepFacts :: M.Map ExprId E.ExprFact,
    prepBinders :: M.Map BinderId E.BinderFact,
    prepGlobals :: S.Set String,
    prepTargets :: IM.IntMap OpTarget,
    prepAt :: M.Map ExprId [ElaborationFact],
    prepRoots :: M.Map String [E.ExprFact],
    prepGroups :: M.Map String [([SPat], [SGuard], SExpr)],
    prepLayoutContracts :: M.Map String LayoutContract,
    prepNamespace :: String,
    prepHiddenBinders :: M.Map LayoutSlot T.Binder
  }

buildPrepEnv :: InferenceResult -> E.Evidence -> PrepEnv
buildPrepEnv result evidence = PrepEnv
  { prepResult = result,
    prepEvidence = evidence,
    prepFacts = facts,
    prepBinders = M.fromList [(E.binderIdentity b, b) | b <- E.evidenceBinders evidence],
    prepGlobals = S.fromList ([n | TBind n _ _ _ <- inferenceTops result] ++ [n | TSig n _ _ <- inferenceTops result]),
    prepTargets = IM.fromList [(elaborationSite e, elaborationTarget e) | e <- inferenceElaborations result],
    prepAt = M.fromListWith (flip (++)) [(uid, [e]) | e <- inferenceElaborations result, Just uid <- [elaborationExpression e]],
    prepRoots = M.fromListWith (flip (++)) [(owner, [e]) | uid <- E.evidenceRoots evidence, Just e <- [M.lookup uid facts], Just owner <- [E.expressionOwner e]],
    prepGroups = M.fromListWith (flip (++)) [(n, [(ps, gs, b)]) | TBind n ps gs b <- Struct.erasePSig (inferenceTops result)],
    prepLayoutContracts = layoutContracts,
    prepNamespace = namespace,
    prepHiddenBinders = M.fromList [(LayoutSlot name index, b) | name <- M.keys layoutContracts, (index, b) <- zip [0..] (hiddenParamsFor namespace layoutContracts name)]
  }
  where
    facts = M.fromList [(E.expressionIdentity e, e) | e <- E.evidenceExpressions evidence]
    layoutContracts = inferenceLayoutContracts result
    Namespace namespace = E.evidenceNamespace evidence

hiddenParamsFor :: String -> M.Map String LayoutContract -> String -> [T.Binder]
hiddenParamsFor namespace layoutContracts name = case M.lookup name layoutContracts of
  Nothing -> []
  Just contract ->
    [ T.Binder (BinderId (Namespace (namespace ++ "/layout-parameters/" ++ name)) index)
        (layoutParameterName (LayoutSlot name index)) (Forall [] [] (TLayout (eraseInfType ty))) LU
    | (index, ty) <- zip [0..] (layoutBodyRequirements contract)
    ]

globalReference :: E.Reference -> Maybe (String, Scheme)
globalReference reference = case reference of
  E.GlobalReference name sc -> Just (name, sc)
  E.RecursiveReference name scoped _ -> Just (name, scoped)
  _ -> Nothing

-- Foreign signatures can intentionally hide the runtime callable's arity.
-- Source definitions and canonical core entries supply physical evidence.
callingArities :: CheckedPlans -> M.Map String Int
callingArities plans = checkedCallArities plans `M.union` M.fromList primArities

defer :: String -> Either PlanningProblem a
defer = Left . Deferred

corrupt :: String -> Either PlanningProblem a
corrupt = Left . Corrupt

planType :: EPlan -> Type
planType (EP e _) = eraseInfType (E.expressionType e)

prepSite :: PrepEnv -> PatternSite -> Either PlanningProblem PatternInfo
prepSite pEnv key = maybe (corrupt ("missing checked pattern at " ++ show key)) Right (M.lookup key (inferencePatterns (prepResult pEnv)))

buildLayoutArg :: PrepEnv -> LayoutEvidence -> Either PlanningProblem T.Expr
buildLayoutArg pEnv proof = case proof of
  StaticLayout ty spec -> pure (T.Expr (TLayout (eraseInfType ty)) LU T.Generated Nothing (T.LayoutLiteral spec))
  ForwardLayout ty slot -> do
    b <- maybe (corrupt "missing layout parameter identity") pure (M.lookup slot (prepHiddenBinders pEnv))
    unless (sameType (T.binderType b) (TLayout (eraseInfType ty))) (corrupt "forwarded layout parameter type mismatch")
    pure (T.Expr (TLayout (eraseInfType ty)) LU T.Generated Nothing (T.Var (T.Local (T.binderId b))))

lookupBinder :: PrepEnv -> BinderId -> Either PlanningProblem T.Binder
lookupBinder pEnv uid = case M.lookup uid (prepBinders pEnv) of
  Nothing -> corrupt "missing checked binder"
  Just b ->
    let name = M.findWithDefault (E.binderSpelling b) uid (inferenceBinderNames (prepResult pEnv))
        sc = eraseInfScheme $ case M.lookup name (prepLayoutContracts pEnv) of
          Just c | layoutContractOwner c == LocalLayout uid -> layoutCallingScheme c
          _ -> E.binderScheme b
     in Right (T.Binder uid name sc (eraseInfShape (E.binderTypeShape b)))

scopedBinder :: PrepEnv -> M.Map String BinderId -> String -> Either PlanningProblem T.Binder
scopedBinder pEnv scope name = maybe (corrupt ("absent checked binder " ++ name)) (lookupBinder pEnv) (M.lookup name scope)

planPattern :: PrepEnv -> PatternInfo -> Either PlanningProblem T.Pattern
planPattern pEnv info = do
  node <- case matchedSource info of
    PWild -> pure T.Wildcard
    PVar n -> T.Bind <$> scopedBinder pEnv (matchedBindings info) n
    PSig n _ -> T.Bind <$> scopedBinder pEnv (matchedBindings info) n
    PInt n -> pure (T.IntegerPattern n)
    PStr s -> pure (T.StringPattern s)
    PCon n _ -> T.ConstructorPattern n <$> mapM (planPattern pEnv) (matchedChildren info)
    PTup _ -> T.TuplePattern <$> mapM (planPattern pEnv) (matchedChildren info)
    PRec ns -> T.RecordPattern <$> mapM (\n -> (n,) <$> scopedBinder pEnv (matchedBindings info) n) ns
  pure (T.Pattern (eraseInfType (matchedType info)) (show (matchedSource info)) node)

planChild :: PrepEnv -> ExprId -> Either PlanningProblem EPlan
planChild pEnv uid = maybe (corrupt "missing checked expression") (planExpr pEnv) (M.lookup uid (prepFacts pEnv))

planChildren :: PrepEnv -> E.ExprFact -> Either PlanningProblem [EPlan]
planChildren pEnv e = mapM (planChild pEnv) (E.expressionChildren e)

planRenderer :: PrepEnv -> E.ExprFact -> Either PlanningProblem (Maybe String)
planRenderer pEnv e = case [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) (prepAt pEnv), elaborationOperation x == "str!"] of
  [OpPrim ""] -> Right Nothing
  [OpPrim n] -> Right (Just n)
  [] -> Right Nothing
  _ -> corrupt "rendering derivation is not a single checked decision"

planGlobal :: PrepEnv -> String -> Type -> Either PlanningProblem T.Reference
planGlobal pEnv name ty = case M.lookup name (inferenceSchemes (prepResult pEnv)) of
  Just sc | let sc' = eraseInfScheme sc, instanceOf sc' ty -> Right (T.Global name sc')
  _ -> defer ("generated call lacks a matching checked signature: " ++ name)

checkRenderable :: PrepEnv -> Maybe String -> EPlan -> Either PlanningProblem ()
checkRenderable pEnv mname p = do
  let input = planType p
  converted <- case mname of
    Nothing -> Right input
    Just n -> planGlobal pEnv n (TFn input (TC "String")) >> Right (TC "String")
  _ <- planGlobal pEnv "str" (TFn converted (TC "String"))
  pure ()

planExpr :: PrepEnv -> E.ExprFact -> Either PlanningProblem EPlan
planExpr pEnv e = case E.expressionSource e of
  SVar name | Just arity <- M.lookup name (inferenceConstructorTraps (prepResult pEnv)) -> do
    case E.expressionReference e of
      Just reference | Just (actual, sc) <- globalReference reference ->
        unless (actual == name && instanceOf (eraseInfScheme sc) (eraseInfType (E.expressionType e))) (corrupt "constructor trap reference/type mismatch")
      _ -> corrupt "constructor trap lacks a checked global reference"
    contract <- either corrupt pure (constructorTrap name arity (eraseInfType (E.expressionType e)))
    make (GeneratedTrap contract)
  SVar _ -> case [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at] of
    [OpDictionary name proofs] -> do
      ref <- case E.expressionReference e of
        Just (E.LocalReference _ uid) -> do
          b <- lookupBinder pEnv uid
          unless (name == T.binderName b) (corrupt "layout reference identity/target mismatch")
          pure (T.Local uid)
        Just reference | Just (original, sc) <- globalReference reference -> do
          unless (name == original) (corrupt "global layout reference target mismatch")
          case M.lookup name (prepLayoutContracts pEnv) of
            Just c -> do
              unless (layoutContractOwner c == GlobalLayout name) (corrupt "global layout reference owner mismatch")
              pure (T.Global name (eraseInfScheme (layoutCallingScheme c)))
            Nothing -> pure (T.Global name (eraseInfScheme sc))
        _ -> corrupt "layout reference lacks checked callee"
      args <- mapM (buildLayoutArg pEnv) proofs
      if null args then make (Ref ref) else make (HiddenReference ref args)
    [OpVector builder proof] | not (plainBuilder builder proof) -> buildLayoutArg pEnv proof >>= make . VectorConstructor builder
    [OpGlobal g] -> planGlobal pEnv g (eraseInfType (E.expressionType e)) >>= make . Ref
    _ -> case (E.expressionReference e, applySites (prepGlobals pEnv) (prepTargets pEnv) (E.expressionRewritten e)) of
      (Just (E.LocalReference _ uid), SVar n) -> do
        b <- lookupBinder pEnv uid
        if n == T.binderName b then make (Ref (T.Local uid)) else defer "local layout reference not yet migrated"
      (Just reference, SVar n) | Just (_, sc) <- globalReference reference -> make (Ref (T.Global n (eraseInfScheme sc)))
      _ -> defer "generated reference wrapper not yet migrated"
  SInt n -> make (LitInt n)
  SStrI segs -> do
    cs <- planChildren pEnv e
    let rs = [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at, elaborationOperation x == "str!"]
        parts [] [] [] = Right []
        parts (SegStr s : rest) xs choices = (Left s :) <$> parts rest xs choices
        parts (SegExpr _ : rest) (x : xs) (OpPrim name : choices) = do
          let r = if null name then Nothing else Just name
          checkRenderable pEnv r x
          (Right (r, x) :) <$> parts rest xs choices
        parts _ _ _ = corrupt "interpolation derivation"
    ps <- parts segs cs rs
    _ <- planGlobal pEnv "String.cat" (TFn (TC "String") (TFn (TC "String") (TC "String")))
    make (Interpolation ps)
  SMark _ _ -> planChildren pEnv e >>= \case [a] -> make (Note a); _ -> corrupt "source mark derivation"
  SApp (SVar "Path") (SStrI [SegStr s]) | sameType (eraseInfType (E.expressionType e)) (TC "String") -> make (LitString s)
  SApp (SVar mark) (SBin _ _ _) | mark == openDivision -> planChildren pEnv e >>= \case [a] -> make (Note a); _ -> corrupt "marked division derivation"
  SApp (SVar "?hole") (SStrI [SegStr ""]) -> make (GeneratedTrap (anonymousTrap (eraseInfType (E.expressionType e))))
  -- the failing arm of an assumption (Precond.assumeAtoms) is a dead arm
  SApp (SVar "error") (SStrI [SegStr "", SegStr t]) -> make (Assumed t)
  -- the keyed-list fold (Frontend/KeyedListFold.hs): the decided site
  -- keeps the fold as written, or applies the rewritten one to a new table
  SApp (SApp (SVar "fprKeyedFold#") _) _ -> planChildren pEnv e >>= \case
    [o, f] -> case [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at, elaborationOperation x == "keyedfold!"] of
      [OpPrim ""] -> make (Note o)
      [OpPrim ctor] -> case planType f of
        TFn arg _ -> planGlobal pEnv ctor (TFn (TC "Int") arg) >> make (KeyedTable ctor f)
        _ -> corrupt "keyed-list fold derivation"
      _ -> corrupt "keyed-list fold is not a single checked decision"
    _ -> corrupt "keyed-list fold derivation"
  SApp _ _ | [OpDeclaredVector proof] <- [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at] ->
    buildLayoutArg pEnv proof >>= make . VectorConstructor BuildEmpty
  SApp _ _ -> planChildren pEnv e >>= \case
    [f, a] -> do
      r <- planRenderer pEnv e
      case r of
        Nothing -> make (Application f a)
        Just name -> do
          _ <- planGlobal pEnv name (TFn (planType a) (TC "String"))
          case f of
            EP _ (Ref (T.Global fn sc)) | instanceOf sc (TFn (TC "String") (eraseInfType (E.expressionType e))) -> make (RenderApplication f name a)
            _ -> defer "rendering would change a non-polymorphic function contract"
    _ -> defer "synthesized application not yet migrated"
  SLam names _ -> planChildren pEnv e >>= \case
    [b@(EP body _)] -> do ps <- mapM (scopedBinder pEnv (E.expressionScope body)) names; make (Lambda ps b)
    _ -> corrupt "lambda derivation"
  SDelay _ -> planChildren pEnv e >>= \case
    [a] -> make (Delay a)
    _ -> corrupt "delay derivation"
  SForce _ -> planChildren pEnv e >>= \case
    [a] -> make (Force a)
    _ -> corrupt "force derivation"
  SBlock ss _ -> planChildren pEnv e >>= planBlock pEnv e 0 ss
  SCase _ arms -> planChildren pEnv e >>= \case
    scrut : bs | length bs == length arms -> do
      taken <- sequence [(,b) <$> (prepSite pEnv (ArmOf (E.expressionIdentity e) i) >>= planPattern pEnv) | (i, (_, arm), b) <- zip3 [0 ..] arms bs, not (isCoveredArm arm)]
      make (Case scrut taken)
    _ -> corrupt "case derivation"
  SBin op _ _ -> do
    cs <- planChildren pEnv e
    case (op, cs) of
      ("|>", [a, b]) -> make (Pipe a b)
      (">>", [a, b]) -> make (Sequencing a b)
      ("::", [a, b]) -> make (Cons a b)
      ("|>?", [a, b]) -> make (ResultPipe a b)
      ("and", [a, b]) -> make (ShortCircuit True a b)
      ("or", [a, b]) -> make (ShortCircuit False a b)
      (_, [f, a, b]) | EP ff _ <- f, SVar n <- E.expressionSource ff, n == op -> make (OperatorCall f a b)
      ("*", [a, b, _]) | SApp (SApp (SVar name) _) _ <- E.expressionRewritten e, name `elem` ["mulMM", "mulMV"] -> make (Call2 name a b)
      (_, [a, b]) -> case [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at, elaborationOperation x == op] of
        [OpPrim name] -> make (Call2 name a b)
        [OpGlobal name] -> make (Call2 (let checked = checkedName name 0 in if S.member checked (prepGlobals pEnv) then checked else name) a b)
        [OpProj name field] -> do p <- scopedBinder pEnv (E.expressionScope e) name; make (ProjectCall p field a b)
        _ -> corrupt "binary operator derivation"
      _ -> corrupt "binary operator child derivation"
  SUnary op _ -> planChildren pEnv e >>= \case
    [a] ->
      let key = if op == "-" then "neg" else op
       in case [elaborationTarget x | x <- M.findWithDefault [] (E.expressionIdentity e) at, elaborationOperation x == key] of
            [OpPrim "neg"] -> make (NegInt a)
            [OpPrim "F64.neg"] -> make (NegF64 a)
            [OpPrim "F32.neg"] -> make (NegF32 a)
            [OpPrim name] -> make (Call1 name a)
            [OpGlobal name] -> make (Call1 (let checked = checkedName name 0 in if S.member checked (prepGlobals pEnv) then checked else name) a)
            [OpProj name field] -> do p <- scopedBinder pEnv (E.expressionScope e) name; make (ProjectCall1 p field a)
            _ -> corrupt "unary operator derivation"
    _ -> corrupt "unary operator child derivation"
  STup _ -> planChildren pEnv e >>= make . Tuple
  SList _ -> planChildren pEnv e >>= make . List
  SRec fs -> planChildren pEnv e >>= \xs -> make (Record (zip (map fst fs) xs))
  SProj _ path -> planChildren pEnv e >>= \case [base] -> make (Projection base path); _ -> corrupt "projection derivation"
  SUpd _ fields -> planChildren pEnv e >>= \case
    base : xs | length xs == length fields -> make (Update base (zip (map fst fields) xs))
    _ -> corrupt "record update derivation"
  where
    at = prepAt pEnv
    make n = Right (EP e n)

planBlock :: PrepEnv -> E.ExprFact -> Int -> [SStmt] -> [EPlan] -> Either PlanningProblem EPlan
planBlock _ _ _ [] [last'] = Right last'
planBlock pEnv e index (SBind n _ _ : rest) (rhs : more) = do
  info <- prepSite pEnv (LocalOf (E.expressionIdentity e) index)
  b <- scopedBinder pEnv (matchedBindings info) n
  ps0 <- mapM (\p -> case matchedSource p of PVar v -> scopedBinder pEnv (matchedBindings p) v; _ -> corrupt "local parameter derivation") (matchedChildren info)
  body <- planBlock pEnv e (index + 1) rest more
  let localHidden = case M.lookup (T.binderName b) (prepLayoutContracts pEnv) of
        Just c | layoutContractOwner c == LocalLayout (T.binderId b) -> hiddenParamsFor (prepNamespace pEnv) (prepLayoutContracts pEnv) (T.binderName b)
        _ -> []
      ps = localHidden ++ ps0
      recursive = planUses (T.binderId b) rhs
      isLambda (EP _ (Note x)) = isLambda x
      isLambda (EP _ (Lambda (_ : _) _)) = True
      isLambda _ = False
  if recursive && null ps && not (isLambda rhs) then do
    initializer <- tieInitializer b rhs
    pure (EP e (Binding b [] initializer body))
  else pure (EP e ((if recursive then RecursiveBinding else Binding) b ps rhs body))
planBlock pEnv e index (SBindPat _ _ : rest) (rhs : more) = do
  p <- prepSite pEnv (BindingOf (E.expressionIdentity e) index) >>= planPattern pEnv
  body <- planBlock pEnv e (index + 1) rest more
  pure (EP e (PatternBinding p rhs body))
planBlock pEnv e index (SUnit _ : rest) (rhs : more) = do
  body <- planBlock pEnv e (index + 1) rest more
  pure (EP e (Sequencing rhs body))
planBlock _ _ _ _ _ = corrupt "block derivation"

planEntry :: PrepEnv -> String -> [([SPat], [SGuard], SExpr)] -> Either PlanningProblem Plan
planEntry pEnv name clauses = do
  case M.lookup name (prepLayoutContracts pEnv) of
    Just c -> unless (layoutContractOwner c == GlobalLayout name) (corrupt "layout entry owner mismatch")
    Nothing -> pure ()
  let hidden = hiddenParamsFor (prepNamespace pEnv) (prepLayoutContracts pEnv) name
      build _ [] [] = Right []
      build index ((ps, gs, _) : rest) rootFacts = do
        let (here, more) = splitAt (length gs + 1) rootFacts
        unless (length here == length gs + 1) (corrupt "clause root derivation")
        let prefix = map (\p -> case p of PVar n -> Just n; _ -> Nothing) (take (length hidden) ps)
        unless (prefix == map (Just . T.binderName) hidden) (corrupt "layout entry parameter order")
        pats <- mapM (\i -> prepSite pEnv (ParameterOf name index i) >>= planPattern pEnv) [0 .. length ps - length hidden - 1]
        guardPlans <- forM (zip3 [0..] gs (take (length gs) here)) $ \(i, g, expr) -> case g of
          GBool _ -> Boolean <$> planExpr pEnv expr
          GPat _ _ -> do p <- prepSite pEnv (GuardOf name index i) >>= planPattern pEnv; Matching p <$> planExpr pEnv expr
        b <- planExpr pEnv (last here)
        (Clause pats guardPlans b :) <$> build (index + 1) rest more
      build _ _ _ = corrupt "clause count derivation"
  cls <- build 0 clauses (M.findWithDefault [] name (prepRoots pEnv))
  pure (Plan hidden cls clauses)

buildSpecializeContext :: PrepEnv -> T.TypeContext -> M.Map String Scheme -> Specialize.Context
buildSpecializeContext pEnv types schemas =
  Specialize.Context types schemas (M.map (map fst) (Struct.genericTable source))
    (M.keysSet (inferenceStructures result)) entries (S.fromList (concatMap eligible (E.evidenceRoots evidence)))
  where
    result = prepResult pEnv
    evidence = prepEvidence pEnv
    facts = prepFacts pEnv
    globals = prepGlobals pEnv
    source = inferenceTops result
    entries = M.fromList [(raw, let checked = checkedName raw 0 in if checked `S.member` globals then checked else raw)
      | (name, (_, fs)) <- M.toList (inferenceStructures result), field <- fs, let raw = name ++ "." ++ field]
    -- Match the existing surface pass's spine traversal: visit the
    -- arguments, not partial application prefixes or computed heads.
    spine uid = case M.lookup uid facts of
      Just e | SApp _ _ <- E.expressionSource e, [f, a] <- E.expressionChildren e -> let (h, args) = spine f in (h, args ++ [a])
      _ -> (uid, [])
    opaque = S.fromList [E.expressionIdentity e | e <- E.evidenceExpressions evidence,
      Just (E.RecursiveReference _ _ published) <- [E.expressionReference e], not (instanceOf (eraseInfScheme published) (eraseInfType (E.expressionType e)))]
    eligible uid = case M.lookup uid facts of
      Just e | SApp _ _ <- E.expressionSource e ->
        let (headId, args) = spine uid
         in [uid | headId `S.notMember` opaque] ++ concatMap eligible args
      Just e -> concatMap eligible (E.expressionChildren e)
      _ -> []

planUses :: BinderId -> EPlan -> Bool
planUses uid (EP _ n) =
  (case n of
    Ref (T.Local v) -> v == uid
    HiddenReference (T.Local v) _ -> v == uid
    ProjectCall1 p _ _ -> T.binderId p == uid
    ProjectCall p _ _ _ -> T.binderId p == uid
    _ -> False)
    || any (planUses uid) (planKids n)

-- Evaluate the selector and block prefixes exactly once, then tie the
-- selected closure to itself. No recursive value exists in strict prefixes.
-- Safety.callGraphOf's `selected` walks the same shapes to find the recursion
-- made here: a shape added to one belongs in the other.
tieInitializer :: T.Binder -> EPlan -> Either PlanningProblem EPlan
tieInitializer b rhs@(EP e n)
  | not (planUses (T.binderId b) rhs) = Right rhs
  | otherwise = case n of
      Lambda (_ : _) _ -> Right (EP e (RecursiveLeaf b rhs))
      Note x -> EP e . Note <$> tieInitializer b x
      Case x arms | ready x -> EP e . Case x <$> mapM (traverse (tieInitializer b)) arms
      Binding p ps x y | ready x -> EP e . Binding p ps x <$> tieInitializer b y
      PatternBinding p x y | ready x -> EP e . PatternBinding p x <$> tieInitializer b y
      Sequencing x y | ready x -> EP e . Sequencing x <$> tieInitializer b y
      _ -> defer ("recursive initializer for " ++ T.binderName b ++ " must produce a function without reading itself during initialization")
  where
    ready x = not (planUses (T.binderId b) x)

planKids :: PNode -> [EPlan]
planKids n = case n of
  Application a b -> [a, b]; Lambda _ b -> [b]; Binding _ _ a b -> [a, b]; RecursiveBinding _ _ a b -> [a, b]; RecursiveLeaf _ x -> [x]; PatternBinding _ a b -> [a, b]
  Pipe a b -> [a, b]; Sequencing a b -> [a, b]; Call2 _ a b -> [a, b]; Call1 _ a -> [a]; ProjectCall1 _ _ a -> [a]
  NegInt a -> [a]; NegF64 a -> [a]; NegF32 a -> [a]; OperatorCall f a b -> [f, a, b]
  ProjectCall _ _ a b -> [a, b]; ShortCircuit _ a b -> [a, b]; ResultPipe a b -> [a, b]; Cons a b -> [a, b]
  Case a bs -> a : map snd bs; Note a -> [a]; Tuple xs -> xs; List xs -> xs; Record fs -> map snd fs
  Projection a _ -> [a]; Update a fs -> a : map snd fs
  Interpolation ps -> [x | Right (_, x) <- ps]; RenderApplication f _ a -> [f, a]
  KeyedTable _ f -> [f]
  Delay a -> [a]; Force a -> [a]
  _ -> []

reachablePlanNames :: M.Map String Plan -> S.Set String -> S.Set String
reachablePlanNames entries roots = go S.empty (S.toList (S.intersection roots available))
  where
    available = M.keysSet entries
    go seen [] = seen
    go seen (n : rest)
      | S.member n seen = go seen rest
      | otherwise = case M.lookup n entries of
          Nothing -> go seen rest
          Just p ->
            let next = S.toList (planGlobals p `S.intersection` available)
             in go (S.insert n seen) (next ++ rest)

planGlobals :: Plan -> S.Set String
planGlobals (Plan _ cls _) = S.unions [S.unions (eplanGlobals b : map guardGlobals gs) | Clause _ gs b <- cls]
  where
    guardGlobals (Boolean e) = eplanGlobals e
    guardGlobals (Matching _ e) = eplanGlobals e
    eplanGlobals (EP _ n) =
      let own = case n of
            Ref (T.Global g _) -> S.singleton g
            HiddenReference (T.Global g _) _ -> S.singleton g
            Call2 g _ _ -> S.singleton g
            Call1 g _ -> S.singleton g
            RenderApplication _ g _ -> S.fromList [g, "str"]
            KeyedTable ctor _ -> S.singleton ctor
            Interpolation ps -> S.insert "String.cat" (S.insert "str" (S.fromList [g | Right (Just g, _) <- ps]))
            _ -> S.empty
       in S.unions (own : map eplanGlobals (planKids n))

refuseDeclined :: M.Map String String -> Either String ()
refuseDeclined declined = unless (M.null declined)
  (Left (unlines ["typed source: " ++ name ++ " has no typed plan: " ++ why | (name, why) <- M.toAscList declined]))

requirePlanned :: CheckedPlans -> S.Set String -> Either String ()
requirePlanned plans missing = unless (S.null missing) (Left (unlines
  [name ++ ": " ++ M.findWithDefault "no checked source plan" name declines | name <- S.toAscList missing]))
  where declines = M.fromList (checkedDeclines plans)

assemble :: S.Set String -> CheckedPlans -> M.Map String Scheme -> M.Map String Int -> M.Map String T.Function -> Either String SourceSelection
assemble constructors plans schemas arities typed = do
  -- Value lookup prefers source bindings to constructors. Keep layout
  -- authority for patterns, but do not manufacture a conflicting value stub.
  let valueBindings = S.fromList [n | TBind n _ _ _ <- planSource plans]
  generated <- M.fromList <$> mapM (\n -> (n,) <$> constructorDefinition plans n) (S.toAscList (constructors S.\\ valueBindings))
  let functions = typed `M.union` generated
      -- Physical constructor arities come from the checked type authority,
      -- not from local stubs: a unit that only references a constructor its
      -- owner emits still publishes the arity the linker cross-checks.
      T.TypeContext _ constructorSchemas = planTypes plans
      constructorArities = M.map (\(Forall _ _ t) -> peel t) constructorSchemas
      peel (TFn _ rest) = 1 + peel rest
      peel _ = 0
      ownArities = M.map (length . T.functionParameters) functions `M.union` constructorArities `M.union` arities
  input <- Program.programWithAssumptions (planNamespace plans) (planTypes plans) schemas ownArities functions (planAssumptions plans)
  pure (SourceSelection input (M.keysSet generated))

constructorDefinition :: CheckedPlans -> String -> Either String T.Function
constructorDefinition plans name = maybe (Left ("typed source: missing constructor schema " ++ name)) Right
  (constructorFunction (planNamespace plans) (planTypes plans) name)

typedFunction :: CheckedPlans -> (String, [([SPat], [SGuard], SExpr)]) -> Maybe T.Function
typedFunction checked (name, clauses) = case M.lookup name (planEntries checked) of
  Just p@(Plan _ _ expected) | encode clauses == encode expected -> Just (lowerPlan checked name p)
  _ -> Nothing

lowerPlan :: CheckedPlans -> String -> Plan -> T.Function
lowerPlan checked name (Plan hidden cls _) =
    let args = case cls of
          Clause ps _ _ : _ -> [T.Binder (BinderId (Namespace (ns ++ "/core/" ++ name)) i) ("$typed_argument_" ++ show i)
            (Forall [] [] (T.patType p)) (shape (T.patType p)) | (i, p) <- zip [0..] ps]
          _ -> error "typed Core: empty clause plan"
        alts = [T.Alternative ps (map lowerGuard gs) (lower b) | Clause ps gs b <- cls]
        body = case cls of Clause _ _ b : _ -> gen (ty b) (T.Match (T.FunctionMatch name) (map ref args) alts); _ -> error "empty typed clauses"
        fn = T.Function name (hidden ++ args) body
    in fn
  where
    Namespace ns = planNamespace checked
    types = planTypes checked
    T.TypeContext linearTypes _ = types
    shape = linShapeT linearTypes
    gen t n = T.Expr t (shape t) T.Generated Nothing n
    ty (EP e _) = eraseInfType (E.expressionType e)
    ref b = gen (T.binderType b) (T.Var (T.Local (T.binderId b)))
    -- Generated operators have no lexical environment. Preserve a declared
    -- source/constructor scheme when available; otherwise quantify the checked
    -- intrinsic instance rather than inventing ambient rigid variables from
    -- its occurrence. Unknown/user calls retain their monomorphic evidence.
    call n t = T.Var (T.Global n scheme)
      where
        declared = M.lookup n (Specialize.globalSchemes (planSpecialization checked))
        (ts, rs) = Type.variables t
        scheme = case declared of
          Just sc | instanceOf sc t -> sc
          _ | n `elem` map fst primArities -> Forall (S.toAscList ts) (S.toAscList rs) t
            | otherwise -> Forall [] [] t
    apply2 f a b result = T.Apply (gen (TFn (T.exprType b) result) (T.Apply f a)) b
    lowerGuard (Boolean e) = T.BoolGuard (lower e)
    lowerGuard (Matching p e) = T.PatternGuard p (lower e)
    lower (EP e (RecursiveLeaf outer initializer)) =
      let ExprId (Namespace home) index = E.expressionIdentity e
          inner = outer {T.binderId = BinderId (Namespace (home ++ "/recursive-initializer")) index}
          lambda = Walk.renameUses (M.singleton (T.binderId outer) (T.binderId inner)) (lower initializer)
      in gen (T.exprType lambda) (T.LetRec inner lambda (gen (T.exprType lambda) (T.Var (T.Local (T.binderId inner)))))
    lower (EP e n) = T.Expr ety (eraseInfShape (E.expressionTypeShape e)) (T.Checked (E.expressionIdentity e)) (E.expressionOffset e) node
      where
        ety = eraseInfType (E.expressionType e)
        -- A binder made here to fix the order of evaluation: one name
        -- space per construct and expression, numbered within it.
        orderBinder what i t =
          let ExprId (Namespace sourceNs) index = E.expressionIdentity e
          in T.Binder (BinderId (Namespace (sourceNs ++ "/order-" ++ what ++ "/" ++ show index)) i) ("$" ++ what) (Forall [] [] t) (shape t)
        orderField what i (k, x)
          | settled x = ([], (k, lower x))
          | otherwise = let v = orderBinder what i (ty x) in ([(v, lower x)], (k, ref v))
        node = case n of
          Ref r -> T.Var r
          Assumed t -> T.Fail (assumptionText t)
          GeneratedTrap contract ->
            let ExprId (Namespace sourceNs) index = E.expressionIdentity e
                parameters = [T.Binder (BinderId (Namespace (sourceNs ++ "/trap/" ++ show index)) i)
                  ("$trap_" ++ show i) (Forall [] [] arg) (shape arg) | (i, arg) <- zip [0..] (trapArguments contract)]
                failure = gen (trapResult contract) (T.Fail (trapMessage (trapOrigin contract)))
                delayed = foldr (\p body -> gen (TFn (T.binderType p) (T.exprType body)) (T.Lambda [p] body)) failure parameters
            in T.exprNode delayed
          HiddenReference r args ->
            let physical = foldr (TFn . T.exprType) ety args
                base = gen physical (T.Var r)
                applied = foldl (\f arg -> case T.exprType f of
                  TFn _ rest -> gen rest (T.Apply f arg)
                  _ -> error "invalid checked layout application") base args
            in T.exprNode applied
          VectorConstructor builder layout -> case builder of
            BuildEmpty -> case ety of
              TFn unit result ->
                let ExprId (Namespace sourceNs) index = E.expressionIdentity e
                    b = T.Binder (BinderId (Namespace (sourceNs ++ "/vector-unit/" ++ show index)) 0) "$vectorUnit" (Forall [] [] unit) (shape unit)
                in T.Lambda [b] (gen result (T.VectorBuild BuildEmpty layout))
              _ -> T.VectorBuild BuildEmpty layout
            _ -> T.VectorBuild builder layout
          LitInt v -> T.IntValue v
          LitString s -> T.StringValue s
          Application a b -> T.Apply (lower a) (lower b)
          Lambda ps b -> T.Lambda ps (lower b)
          Delay a ->
            let ExprId (Namespace sourceNs) index = E.expressionIdentity e
                u = T.Binder (BinderId (Namespace (sourceNs ++ "/delay/" ++ show index)) 0) "$delay_u" (Forall [] [] (TC "Unit")) LU
            in T.Lambda [u] (lower a)
          Force a -> T.Apply (lower a) (gen (TC "Unit") (T.Var (T.Global "Unit" (Forall [] [] (TC "Unit")))))
          Binding p ps a b ->
            let rhs = lower a
                value = if null ps then rhs else gen (foldr (TFn . T.binderType) (T.exprType rhs) ps) (T.Lambda ps rhs)
            in T.Let p value (lower b)
          RecursiveBinding p ps a b ->
            let rhs = lower a
                value = if null ps then rhs else gen (foldr (TFn . T.binderType) (T.exprType rhs) ps) (T.Lambda ps rhs)
            in T.LetRec p value (lower b)
          PatternBinding p a b -> T.LetPattern p (lower a) (lower b)
          -- Source order (docs/2026-11-26-V1-SEMANTICS.md §4): `a |> f`
          -- evaluates `a` before `f`. As `f a` it ran `f` first. The binding
          -- is left out when either side is already a value, where no order
          -- can be seen; list fusion floats a single-use binding back in.
          Pipe a b
            | settled a || settled b -> T.Apply (lower b) (lower a)
            | otherwise ->
                let v = orderBinder "pipe" 0 (ty a)
                in T.Let v (lower a) (gen ety (T.Apply (lower b) (ref v)))
          Sequencing a b -> T.Sequence (lower a) (lower b)
          Call2 name a b -> let x = lower a; y = lower b; ft = TFn (ty a) (TFn (ty b) ety)
                            in apply2 (gen ft (call name ft)) x y ety
          Call1 name a -> let x = lower a; ft = TFn (ty a) ety
                          in T.Apply (gen ft (call name ft)) x
          ProjectCall1 p field a -> let ft = TFn (ty a) ety
                                    in T.Apply (gen ft (T.RecordField (ref p) [field])) (lower a)
          NegInt a -> let z = gen (TC "Int") (T.IntValue 0); x = lower a; ft = TFn (TC "Int") (TFn (TC "Int") (TC "Int"))
                      in apply2 (gen ft (call "-" ft)) z x (TC "Int")
          NegF64 a -> let fb = TFn (TC "Int") (TFn (TC "Int") (TC "F64"))
                          z = gen (TC "F64") (apply2 (gen fb (call "f64frombits" fb)) (gen (TC "Int") (T.IntValue 0x80000000)) (gen (TC "Int") (T.IntValue 0)) (TC "F64"))
                          x = lower a; ft = TFn (TC "F64") (TFn (TC "F64") (TC "F64"))
                      in apply2 (gen ft (call "F64.-" ft)) z x (TC "F64")
          NegF32 a -> let fb = TFn (TC "Int") (TC "F32")
                          z = gen (TC "F32") (T.Apply (gen fb (call "f32frombits" fb)) (gen (TC "Int") (T.IntValue 0x80000000)))
                          x = lower a; ft = TFn (TC "F32") (TFn (TC "F32") (TC "F32"))
                      in apply2 (gen ft (call "F32.-" ft)) z x (TC "F32")
          OperatorCall f a b -> apply2 (lower f) (lower a) (lower b) ety
          ProjectCall p field a b -> let ft = TFn (ty a) (TFn (ty b) ety)
                                     in apply2 (gen ft (T.RecordField (ref p) [field])) (lower a) (lower b) ety
          ShortCircuit andThen a b ->
            let bt = TC "Bool"
                p n = T.Pattern bt ("PCon " ++ show n ++ " []") (T.ConstructorPattern n [])
                v n = gen bt (T.Var (T.Global n (Forall [] [] bt)))
                arms = if andThen then [(p "True", lower b), (p "False", v "False")] else [(p "True", v "True"), (p "False", lower b)]
            in T.Match T.CaseMatch [lower a] [T.Alternative [p'] [] x | (p', x) <- arms]
          ResultPipe a b -> T.ResultPipe (lower a) (lower b)
          Cons a b -> let ft = TFn (ty a) (TFn (ty b) ety)
                      in apply2 (gen ft (call "Cons" ft)) (lower a) (lower b) ety
          Case a bs -> T.Match T.CaseMatch [lower a] [T.Alternative [p] [] (lower b) | (p, b) <- bs]
          Note a -> T.Note (lower a)
          Tuple xs -> T.TupleValue (map lower xs)
          List xs -> T.ListValue (map lower xs)
          -- Source order: the fields of a literal are evaluated as written.
          -- The cell stores them by name, so fields that are not yet values
          -- are bound first, in the written order, when that differs.
          Record fs
            | inStoredOrder [n | (n, x) <- fs, not (settled x)] -> T.RecordValue [(n, lower x) | (n, x) <- fs]
            | otherwise ->
                let (binds, fs') = unzip (zipWith (orderField "field") [0 ..] fs)
                in T.exprNode (foldr (\(v, x) k -> gen ety (T.Let v x k)) (gen ety (T.RecordValue fs')) (concat binds))
          Projection a path -> T.RecordField (lower a) path
          -- Source order: the base record, then the new fields as written.
          Update a fs
            | inStoredOrder [path | (path, x) <- fs, not (settled x)] -> T.RecordUpdate (lower a) [(path, lower x) | (path, x) <- fs]
            | otherwise ->
                let base = orderBinder "base" 0 (ty a)
                    (binds, fs') = unzip (zipWith (orderField "set") [0 ..] fs)
                    update = gen ety (T.RecordUpdate (ref base) fs')
                in T.Let base (lower a) (foldr (\(v, x) k -> gen ety (T.Let v x k)) update (concat binds))
          Interpolation ps -> let parts = map part ps
                              in case parts of [] -> T.StringValue ""; x : xs -> T.exprNode (foldl concatString x xs)
          KeyedTable ctor f -> case ty f of
            TFn arg _ -> let ft = TFn (TC "Int") arg
                             table = gen arg (T.Apply (gen ft (call ctor ft)) (gen (TC "Int") (T.IntValue 0)))
                         in T.Apply (lower f) table
            _ -> error "typed Core: keyed-list fold without a table parameter"
          RenderApplication f renderer a ->
            let x = render renderer (lower a)
                ft = TFn (TC "String") ety
                EP ff (Ref (T.Global name sc)) = f
                callee = T.Expr ft LU (T.Reinstantiated (E.expressionIdentity ff)) (E.expressionOffset ff) (T.Var (T.Global name sc))
            in T.Apply callee x
        part (Left s) = gen (TC "String") (T.StringValue s)
        part (Right (r, x)) = let a = maybe (lower x) (\n -> render n (lower x)) r
                              in render "str" a
        render name x = let ft = TFn (T.exprType x) (TC "String") in gen (TC "String") (T.Apply (gen ft (call name ft)) x)
        concatString a b = let st = TC "String"; ft = TFn st (TFn st st)
                           in gen st (apply2 (gen ft (call "String.cat" ft)) a b st)
