-- Check existing annotations and lexical identity. This never solves an
-- untyped body or guesses a representation from an optimized expression.
module Core.Typed.Verify (verifyFunction, verifyFunctionWith, instanceOf, sameType, fieldType) where
import Core.Identity (BinderId)
import Core.Typed.Syntax
import Core.Typed.TrmcProof (verifyBuilderFunction)
import Core.Typed.Contract (checkInstance)
import Ownership.TypeShape (linShapeT)
import Type.Syntax (Type(..), Row(..), Scheme(..))
import Control.Monad (unless, foldM)
import Type.Relation
import Data.List (nub,sort)
import Compiler.VectorLayout (VectorBuilder(..),validLayout)
import qualified Core.VectorRead as Read
import qualified Core.Region.Types as Region
import qualified Data.Map.Strict as M
import qualified Data.Set as S

verifyFunction :: TypeContext -> Function -> Either String ()
verifyFunction = verifyFunctionWith M.empty

verifyFunctionWith :: M.Map CodeId CodeContract -> TypeContext -> Function -> Either String ()
verifyFunctionWith contracts types@(TypeContext linearTypes constructors) f = do
  verifyBuilderFunction f
  let vEnv = VerifyEnv contracts linearTypes constructors (functionName f) (Region.valueModel types)
  (env,used) <- introduceBinders vEnv M.empty S.empty (functionParameters f)
  _ <- checkExpr vEnv env used (functionBody f)
  pure ()

-- Helpers

data VerifyEnv = VerifyEnv
  { vContracts :: M.Map CodeId CodeContract,
    vLinearTypes :: [String],
    vConstructors :: M.Map String Scheme,
    vFunctionName :: String,
    vRegionModel :: Either String Region.ValueModel
  }

type ScopeEnv = M.Map BinderId Binder
type UsedSet = S.Set BinderId

verifyBad :: VerifyEnv -> String -> Either String a
verifyBad vEnv reason = Left ("typed Core " ++ vFunctionName vEnv ++ ": " ++ reason)

verifyRequire :: VerifyEnv -> String -> Bool -> Either String ()
verifyRequire vEnv reason ok = unless ok (verifyBad vEnv reason)

plainExpr :: Expr -> Expr
plainExpr x = case exprNode x of Note y -> plainExpr y; _ -> x

introduceBinders :: VerifyEnv -> ScopeEnv -> UsedSet -> [Binder] -> Either String (ScopeEnv, UsedSet)
introduceBinders vEnv env used = foldM step (env, used)
  where
    step (scope, seen) b = do
      verifyRequire vEnv "binder ownership shape" (binderShape b == linShapeT (vLinearTypes vEnv) (binderType b))
      verifyRequire vEnv "duplicate binder identity" (S.notMember (binderId b) seen)
      pure (M.insert (binderId b) b scope, S.insert (binderId b) seen)

checkExpr :: VerifyEnv -> ScopeEnv -> UsedSet -> Expr -> Either String UsedSet
checkExpr vEnv env used e = do
  verifyRequire vEnv "expression ownership shape" (exprShape e == linShapeT (vLinearTypes vEnv) (exprType e))
  checkNode vEnv env used e

-- the value of a let or a pattern binding, or the value a sequence only
-- evaluates, where a local pack may be:
-- a tree of lets and tests whose every product is a tuple or record
-- of two to eight fields, or an update planned over one record layout
-- of two to eight fields (its type is the tree's), with no `case` arm
-- erasure would give a join (more than one test, not the last arm)
checkBound :: VerifyEnv -> ScopeEnv -> UsedSet -> Expr -> Either String UsedSet
checkBound vEnv env used rhs = case exprNode rhs of
  LocalPack x -> do
    verifyRequire vEnv "expression ownership shape" (exprShape rhs == linShapeT (vLinearTypes vEnv) (exprType rhs))
    verifyRequire vEnv "local pack type" (sameType (exprType x) (exprType rhs))
    verifyRequire vEnv "a local pack ends in tuples or records of two to eight fields" (validLocalPack x)
    checkExpr vEnv env used x
  _ -> checkExpr vEnv env used rhs

validLocalPack :: Expr -> Bool
validLocalPack x = case exprNode x of
  Note y -> validLocalPack y
  Let _ _ rest -> validLocalPack rest
  Sequence _ rest -> validLocalPack rest
  If _ a b -> validLocalPack a && validLocalPack b
  Match CaseMatch [_] alts ->
    and [patternTests p + length gs <= 1 | Alternative [p] gs _ <- drop 1 (reverse alts)]
      && all (\(Alternative _ _ arm) -> validLocalPack arm) alts
  MatchTail CaseMatch [_] alts k ->
    validLocalPack k && all (\(Alternative _ _ arm) -> validLocalPack arm) alts
  Fail _ -> True
  TupleValue fs -> length fs >= 2 && length fs <= 8
  RecordValue fs -> length fs >= 2 && length fs <= 8
  PlannedUpdate _ (UpdatePlan _ [UpdateBranch _ fs]) -> length fs >= 2 && length fs <= 8
  _ -> False

patternTests :: Pattern -> Int
patternTests p = case patNode p of
  IntegerPattern _ -> 1
  StringPattern _ -> 1
  ConstructorPattern _ ps -> 1 + sum (map patternTests ps)
  TuplePattern ps -> 1 + sum (map patternTests ps)
  _ -> 0

checkNode :: VerifyEnv -> ScopeEnv -> UsedSet -> Expr -> Either String UsedSet
checkNode vEnv env used e = case exprNode e of
  Var (Local uid) -> do
    b <- maybe (bad ("out-of-scope local identity " ++ show uid)) Right (M.lookup uid env)
    require "local reference type disagrees with its scheme" (instanceOf (binderScheme b) (exprType e))
    pure used
  Var (Global name sc) -> do
    require "code identity requires an explicit closure/join reference" (M.notMember (CodeId name) (vContracts vEnv))
    require "global reference type disagrees with its scheme" (instanceOf sc (exprType e))
    pure used
  IntValue _ -> fixed (TC "Int")
  LinkerAddress _ -> fixed (TC "Addr")
  StringValue _ -> fixed (TC "String")
  BoolValue _ -> fixed (TC "Bool")
  EntryTick -> fixed (TC "Unit")
  ListBuilder root cursor body -> do
    require "builder parameter/result types" (case (M.lookup root env, M.lookup cursor env, exprType e) of
      (Just r, Just c, TAp (TC "List") _) -> sameType (binderType r) (exprType e) && sameType (binderType c) (exprType e)
      _ -> False)
    require "builder result type" (sameType (exprType body) (exprType e))
    check env used body
  SetField base index value -> do
    require "builder tail index" (index == 1)
    require "builder tail type" (case exprType base of
      TAp (TC "List") _ -> sameType (exprType base) (exprType value)
      _ -> False)
    require "builder store result" (sameType (exprType e) (TC "Unit"))
    check env used base >>= \u -> check env u value
  ReuseCell root body -> do
    require "reuse over an out-of-scope local" (M.member root env)
    require "reuse of a value that is not a product written in place" (case exprNode (plainExpr body) of
      Construct _ (_ : _) -> True
      TupleValue (_ : _) -> True
      RecordValue (_ : _) -> True
      RecordUpdate base _ | Var (Local uid) <- exprNode (plainExpr base) -> uid == root
      PlannedUpdate base _ | Var (Local uid) <- exprNode (plainExpr base) -> uid == root
      _ -> False)
    require "reuse changes the type" (sameType (exprType body) (exprType e))
    check env used body
  Apply fn arg -> do
    u <- check env used fn >>= \u -> check env u arg
    case exprType fn of
      TFn a r -> do
        require "application argument type" (sameType a (exprType arg))
        require "application result type" (sameType r (exprType e))
      _ -> bad "application head is not a function"
    pure u
  Lambda ps body -> do
    (scope, u) <- introduceBinders vEnv env used ps
    u' <- check scope u body
    require "lambda type" (sameType (exprType e) (foldr (TFn . binderType) (exprType body) ps))
    pure u'
  Let b rhs body -> do
    u <- checkBound vEnv env used rhs
    require "let right-hand side type" (instanceOf (binderScheme b) (exprType rhs))
    (scope, u') <- introduceBinders vEnv env u [b]
    u'' <- check scope u' body
    require "let result type" (sameType (exprType e) (exprType body))
    pure u''
  LetRec b rhs body -> do
    require "recursive initializer must be a function" (case lambdaView rhs of Just _ -> True; _ -> False)
    (scope, u) <- introduceBinders vEnv env used [b]
    require "recursive binding initializer type" (instanceOf (binderScheme b) (exprType rhs))
    u' <- check scope u rhs
    u'' <- check scope u' body
    require "recursive binding result type" (sameType (exprType e) (exprType body))
    pure u''
  If cond yes no -> do
    u <- check env used cond >>= \u -> check env u yes >>= \u -> check env u no
    require "condition is not Bool" (sameType (exprType cond) (TC "Bool"))
    require "conditional arm type" (all (sameType (exprType e) . exprType) [yes, no])
    pure u
  BoolTest _ arg -> do
    u <- check env used arg
    require "Bool test type" (sameType (exprType arg) (TC "Bool") && sameType (exprType e) (TC "Bool"))
    pure u
  Construct name xs -> do
    u <- foldM (check env) used xs
    sc <- maybe (bad ("unknown constructor " ++ name)) Right (M.lookup name (vConstructors vEnv))
    let arity (TFn _ t) = 1 + arity t
        arity _ = 0
        Forall _ _ declared = sc
    require "constructor value arity" (length xs == arity declared)
    require "constructor value signature" (instanceOf sc (foldr (TFn . exprType) (exprType e) xs))
    pure u
  TupleValue xs -> do
    u <- foldM (check env) used xs
    require "tuple type" (sameType (exprType e) (TTupT (map exprType xs)))
    pure u
  ListValue xs -> do
    u <- foldM (check env) used xs
    case exprType e of
      TAp (TC "List") t -> require "list element type" (all (sameType t . exprType) xs)
      _ -> bad "list result type"
    pure u
  RecordValue fs -> do
    u <- foldM (check env) used (map snd fs)
    let row = foldr (\(n, x) rest -> RExt n (exprType x) rest) RNil fs
    require "record type" (sameType (exprType e) (TRec row))
    pure u
  RecordField base path -> do
    u <- check env used base
    require "record projection type" (maybe False (sameType (exprType e)) (fieldType (exprType base) path))
    pure u
  RecordUpdate base fields -> do
    u <- check env used base
    require "record update result type" (sameType (exprType base) (exprType e))
    foldM (\seen (path, x) -> do
      require "record update field type" (not (null path) && maybe False (sameType (exprType x)) (fieldType (exprType base) path))
      check env seen x) u fields
  PlannedUpdate base plan -> do
    u <- check env used base
    require "planned record update result type" (sameType (exprType base) (exprType e))
    checkUpdatePlan vEnv env u (exprType base) plan
  ResultPipe a fn -> do
    u <- check env used a >>= \u -> check env u fn
    case (exprType a, exprType fn, exprType e) of
      (TAp (TAp (TC "Result") x) err, TFn arg (TAp (TAp (TC "Result") y) err'), TAp (TAp (TC "Result") out) err'') ->
        require "result pipe type" (sameType x arg && sameType y out && sameType err err' && sameType err err'')
      _ -> bad "result pipe shape"
    pure u
  Sequence a b -> do
    u <- checkBound vEnv env used a >>= \u -> check env u b
    require "sequence result type" (sameType (exprType b) (exprType e))
    pure u
  LetPattern p rhs body -> do
    u <- case exprNode rhs of
      VectorReadPair op indices handle -> do
        require "pair-free read requires a tuple pattern" (case patNode p of TuplePattern [_, _] -> True; _ -> False)
        require "pair-free read ownership shape" (exprShape rhs == linShapeT (vLinearTypes vEnv) (exprType rhs))
        require "pair-free read index arity" (length indices == Read.indexArity op)
        require "pair-free read index type" (all (sameType (TC "Int") . exprType) indices)
        require "pair-free read handle must be an evaluated local" (case exprNode handle of Var (Local _) -> True; _ -> False)
        case exprType handle of
          TAp (TC "VectorLin") element -> require "pair-free read result type"
            (sameType (exprType rhs) (TTupT [if op == Read.Length then TC "Int" else element, exprType handle]))
          _ -> bad "pair-free read handle type"
        foldM (check env) used (indices ++ [handle])
      _ -> checkBound vEnv env used rhs
    require "pattern binding input type" (sameType (patType p) (exprType rhs))
    (scope, u') <- checkPatternScope vEnv env u p
    u'' <- check scope u' body
    require "pattern binding result type" (sameType (exprType body) (exprType e))
    pure u''
  VectorReadPair {} -> bad "pair-free read pair escaped its tuple-pattern binding"
  LocalPack {} -> bad "a local pack escaped its binding"
  Match _ args alts -> do
    require "empty match" (not (null alts))
    u <- foldM (check env) used args
    foldM (checkAlternative vEnv env (map exprType args) (exprType e)) u alts
  ClosureValue label captures -> do
    checkCodeInstance vEnv env label captures ClosureCode (exprType e)
    pure used
  CodeCall label captures args -> do
    contract <- maybe (bad "unknown code identity") Right (M.lookup label (vContracts vEnv))
    require "a join requires an explicit continuation call" (contractKind contract /= JoinCode)
    require "nullary code is not a callable closure" (contractKind contract == EntryCode || not (null args))
    checkSaturated vEnv env label captures (contractKind contract) args (exprType e)
    foldM (check env) used args
  JoinCall label captures args -> do
    require "nullary join is not a callable continuation" (not (null captures && null args))
    checkSaturated vEnv env label captures JoinCode args (exprType e)
    foldM (check env) used args
  MatchTail style args alts fallback -> do
    require "empty match tail" (not (null alts))
    require "match tail arguments must be evaluated variables" (all (\x -> case exprNode x of Var (Local _) -> True; _ -> False) args)
    require "case match tail arity" (style /= CaseMatch || length args == 1)
    u <- foldM (check env) used args
    u' <- foldM (checkAlternative vEnv env (map exprType args) (exprType e)) u alts
    require "match fallback type" (sameType (exprType e) (exprType fallback))
    check env u' fallback
  Fail _ -> pure used
  LayoutLiteral spec -> do
    case exprType e of
      TLayout element -> require "layout evidence descriptor/type" (validLayout element spec)
      _ -> bad "layout evidence requires its element type"
    pure used
  VectorBuild builder evidence -> do
    u <- check env used evidence
    element <- case exprType evidence of TLayout t -> pure t; _ -> bad "vector builder requires layout evidence"
    let vector t = TAp (TC "VectorLin") t
    case builder of
      BuildEmpty -> require "vector allocation layout/result type" (sameType (exprType e) (vector element))
      BuildFromList -> require "vector from-list layout/result type"
        (sameType (exprType e) (TFn (TAp (TC "List") element) (vector element)))
      BuildMap -> case exprType e of
        TFn (TFn input output) (TFn v result) -> require "vector map layout/result type"
          (sameType output element && sameType v (vector input) && sameType result (vector element))
        _ -> bad "vector map function type"
    pure u
  Note body -> do
    u <- check env used body
    require "note changes type" (sameType (exprType body) (exprType e))
    pure u
  CallRegion body -> do
    model <- either bad Right (vRegionModel vEnv)
    require "call region result must be copyable" (Region.copyable model (exprType body))
    require "call region changes result type" (sameType (exprType body) (exprType e))
    check env used body
  where
    bad = verifyBad vEnv
    require = verifyRequire vEnv
    check = checkExpr vEnv
    fixed ty = require "literal type" (sameType ty (exprType e)) >> pure used

checkUpdatePlan :: VerifyEnv -> ScopeEnv -> UsedSet -> Type -> UpdatePlan -> Either String UsedSet
checkUpdatePlan vEnv env used input (UpdatePlan roots branches) = do
  verifyRequire vEnv "planned update branches" (not (null branches))
  verifyRequire vEnv "planned update roots" (not (null roots) && roots == nub roots)
  let ids = [tid | UpdateBranch tid _ <- branches]
  verifyRequire vEnv "planned update duplicate layout" (ids == nub ids)
  foldM branch used branches
  where
    branch seen (UpdateBranch _ fields) = do
      let names = map fst fields
      verifyRequire vEnv "planned update layout fields" (names == sort names && names == nub names && all (`elem` names) roots)
      verifyRequire vEnv "planned update replacement roots" ([n | (n, x) <- fields, case x of KeepField -> False; _ -> True] == sort roots)
      foldM field seen fields
    field seen (_, KeepField) = pure seen
    field seen (name, value) = do
      ty <- maybe (verifyBad vEnv "planned update field absent from input type") Right (fieldType input [name])
      case value of
        ReplaceField x -> do
          verifyRequire vEnv "planned update field type" (sameType ty (exprType x))
          checkExpr vEnv env seen x
        NestedUpdate p -> checkUpdatePlan vEnv env seen ty p

checkCodeInstance :: VerifyEnv -> ScopeEnv -> CodeId -> [BinderId] -> CodeKind -> Type -> Either String ()
checkCodeInstance vEnv env label captures kind actual = do
  contract <- maybe (verifyBad vEnv "unknown code identity") Right (M.lookup label (vContracts vEnv))
  verifyRequire vEnv "code kind" (contractKind contract == kind)
  verifyRequire vEnv "capture arity" (length captures == length (contractCaptures contract))
  actualCaptures <- mapM (\uid -> do
    b <- maybe (verifyBad vEnv "out-of-scope capture identity") Right (M.lookup uid env)
    pure (binderScheme b)) captures
  mapM_ (\(Forall _ _ ty, shape) -> verifyRequire vEnv "capture ownership shape" (shape == linShapeT (vLinearTypes vEnv) ty)) (contractCaptures contract)
  either (\reason -> verifyBad vEnv (reason ++ " at " ++ show label ++ "; contract " ++ show contract
    ++ "; captures " ++ show actualCaptures ++ "; occurrence " ++ show actual)) pure
    (checkInstance contract actualCaptures actual)

checkSaturated :: VerifyEnv -> ScopeEnv -> CodeId -> [BinderId] -> CodeKind -> [Expr] -> Type -> Either String ()
checkSaturated vEnv env label captures kind args result = do
  contract <- maybe (verifyBad vEnv "unknown code identity") Right (M.lookup label (vContracts vEnv))
  verifyRequire vEnv "code argument arity" (length args == length (contractParameters contract))
  checkCodeInstance vEnv env label captures kind (foldr (TFn . exprType) result args)

checkPatternScope :: VerifyEnv -> ScopeEnv -> UsedSet -> Pattern -> Either String (ScopeEnv, UsedSet)
checkPatternScope vEnv env used p = do
  case patNode p of
    Wildcard -> pure ()
    Bind b -> do
      verifyRequire vEnv "pattern binder type" (sameType (binderType b) (patType p))
      verifyRequire vEnv "pattern binder must be monomorphic" (case binderScheme b of Forall [] [] _ -> True; _ -> False)
    IntegerPattern _ -> verifyRequire vEnv "integer pattern type" (sameType (patType p) (TC "Int"))
    StringPattern _ -> verifyRequire vEnv "string pattern type" (sameType (patType p) (TC "String"))
    ConstructorPattern name ps -> do
      sc <- maybe (verifyBad vEnv ("unknown pattern constructor " ++ name)) Right (M.lookup name (vConstructors vEnv))
      let arity (TFn _ t) = 1 + arity t
          arity _ = 0
          Forall _ _ declared = sc
      verifyRequire vEnv "constructor pattern arity" (length ps == arity declared)
      verifyRequire vEnv "constructor pattern signature" (instanceOf sc (foldr (TFn . patType) (patType p) ps))
      mapM_ (\q -> checkPatternScope vEnv M.empty S.empty q >> pure ()) ps
    TuplePattern ps -> do
      verifyRequire vEnv "tuple pattern type" (sameType (patType p) (TTupT (map patType ps)))
      mapM_ (\q -> checkPatternScope vEnv M.empty S.empty q >> pure ()) ps
    RecordPattern fs -> mapM_ (\(name, b) -> verifyRequire vEnv "record pattern field type"
      (maybe False (sameType (binderType b)) (fieldType (patType p) [name]))) fs
  introduceBinders vEnv env used (patternBinders p)

checkAlternative :: VerifyEnv -> ScopeEnv -> [Type] -> Type -> UsedSet -> Alternative -> Either String UsedSet
checkAlternative vEnv env inputs result used (Alternative ps gs body) = do
  verifyRequire vEnv "match pattern arity/type" (length ps == length inputs && and (zipWith (\p t -> sameType (patType p) t) ps inputs))
  (scope, u) <- foldM (\(s, seen) p -> checkPatternScope vEnv s seen p) (env, used) ps
  (scope', u') <- foldM (checkGuardScope vEnv) (scope, u) gs
  u'' <- checkExpr vEnv scope' u' body
  verifyRequire vEnv "match alternative result type" (sameType result (exprType body))
  pure u''

checkGuardScope :: VerifyEnv -> (ScopeEnv, UsedSet) -> Guard -> Either String (ScopeEnv, UsedSet)
checkGuardScope vEnv (env, used) g = case g of
  BoolGuard e -> do
    u <- checkExpr vEnv env used e
    verifyRequire vEnv "guard is not Bool" (sameType (exprType e) (TC "Bool"))
    pure (env, u)
  PatternGuard p e -> do
    u <- checkExpr vEnv env used e
    verifyRequire vEnv "pattern guard input type" (sameType (patType p) (exprType e))
    checkPatternScope vEnv env u p
