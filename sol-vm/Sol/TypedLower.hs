{-# LANGUAGE LambdaCase #-}

-- Sol.TypedLower — lower a checked Sol script from Typed Core into the erased
-- Core `Prog` consumed by `Sol.Bytecode.compileProg`.
--
-- Shares `Frontend.Desugar.Typed`, `Core.Typed.Pipeline`, and `Core.Typed.Erase`
-- with the native compiler, running only portable passes (`PassCaseKnown`,
-- `PassNormalize`, `PassResolveKnown`) and supplying Sol's per-run sequential
-- constructor/shape layouts (`constructorStores = const []`).
module Sol.TypedLower
  ( lowerTypedSol,
    lowerTypedSolWithSigs,
    solTypedPasses,
  )
where

import Compiler.DataLayout (Layouts (..), constructorStubs, wideTup)
import Control.Monad (unless)
import Control.Monad.State.Strict (StateT, evalStateT, lift, state)
import Core.Identity (freshLocalName)
import Core.Region.Flow (references)
import Core.Syntax (Core (..), Name, Prog)
import Core.Typed.Callback (CallbackMode (PreserveCallbacks, SpecializeCallbacks))
import Core.Typed.Close (ClosedFunction, closedCode, closedContracts, closedRoot)
import Core.Typed.Erase (Layout (..), eraseVerifiedFunctionWithCasts)
import qualified Core.Typed.Layout as Layout
import Core.Typed.Pipeline
  ( ClosedProgram,
    TypedPass (..),
    closeProgram,
    closedDefinitions,
    closedInput,
    closedLayouts,
    runTypedPasses,
  )
import Core.Typed.Program (programSchemas, programTypes)
import qualified Core.Typed.Syntax as T
import Core.Typed.Walk (allBinders)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Frontend.Desugar.Typed
  ( SpecializedSource,
    reachableSpecialized,
    selectSpecialized,
    selectionProgram,
    specializedArities,
  )
import Sol.Lang (decodeProgStrings)
import Type.Syntax (Type)

solTypedPasses :: M.Map Name Int -> [TypedPass]
solTypedPasses halArities =
  [ PassCaseKnown,
    PassNormalize,
    PassResolveKnown halArities
  ]

lowerTypedSol ::
  Bool ->
  S.Set Name ->
  M.Map Name Int ->
  M.Map Name (Int, Int, Int) ->
  M.Map [Name] Int ->
  SpecializedSource ->
  Either String Prog
lowerTypedSol specializeCallbacks runRoots halArities cons shapes specSource =
  fst <$> lowerTypedSolWithSigs specializeCallbacks runRoots halArities cons shapes specSource

-- Lower a checked Sol script and also return the checked Core.Typed binder
-- signatures `(paramTypes, resultType)` for J1 cross-checking against
-- `Sol.JitCore`'s `JTy` inference.
lowerTypedSolWithSigs ::
  Bool ->
  S.Set Name ->
  M.Map Name Int ->
  M.Map Name (Int, Int, Int) ->
  M.Map [Name] Int ->
  SpecializedSource ->
  Either String (Prog, M.Map Name ([Type], Type))
lowerTypedSolWithSigs specializeCallbacks runRoots halArities cons shapes specSource = do
  let names
        | S.null runRoots = M.keysSet (specializedArities specSource)
        | otherwise = reachableSpecialized specSource runRoots
  selection <- selectSpecialized S.empty specSource names
  let layouts = Layouts cons shapes M.empty
      callbackMode = if specializeCallbacks then SpecializeCallbacks else PreserveCallbacks
  closed0 <- closeProgram callbackMode layouts (selectionProgram selection)
  closed <- runTypedPasses (solTypedPasses halArities) closed0
  erased <- eraseClosedSol closed
  unless (all (noLambda . snd) (M.elems erased)) $
    Left "sol typed Core: implicit lambda remains at erasure boundary"
  let withStubs = M.union erased (constructorStubs cons M.empty erased)
  pure (plainSolFloatOps (decodeProgStrings withStubs), closedBinderSigs closed)

closedBinderSigs :: ClosedProgram -> M.Map Name ([Type], Type)
closedBinderSigs closed =
  M.fromList
    [ (T.functionName fn, (map T.binderType (T.functionParameters fn), T.exprType (T.functionBody fn)))
    | cf <- M.elems (closedDefinitions closed),
      fn <- closedRoot cf : map T.codeAsFunction (M.elems (closedCode cf))
    ]

eraseClosedSol :: ClosedProgram -> Either String Prog
eraseClosedSol closed = M.traverseWithKey eraseOne entries
  where
    input = closedInput closed
    types = programTypes input
    layouts = closedLayouts closed
    entries = M.fromList (concatMap flatten (M.toList (closedDefinitions closed)))
    flatten (_, cf) =
      let contracts = closedContracts cf
          root = closedRoot cf
          codes = map T.codeAsFunction (M.elems (closedCode cf))
       in [(T.functionName fn, (fn, contracts)) | fn <- root : codes]
    identityCast e = case T.exprNode (T.unNote e) of
      T.Var (T.Global n _) | n == "Handle.toMe" || n == "Handle.ofMe" -> False
      _ -> Layout.isLayoutCast e
    eraseOne name (fn, contracts) = do
      let prefix = "$sol.erase." ++ show (length name) ++ "." ++ name ++ "."
          reserved =
            M.keysSet (programSchemas input)
              <> references (T.functionBody fn)
              <> S.fromList (map T.binderName (T.functionParameters fn ++ allBinders (T.functionBody fn)))
          fresh :: String -> StateT Int (Either String) String
          fresh stem = freshLocalName (prefix ++ stem ++ ".") (`S.member` reserved) (state (\n -> (n, n + 1)))
          constructor n = case M.lookup n (constructorLayouts layouts) of
            Just c -> Just c
            Nothing -> wideTup n
          layout =
            Layout
              { freshName = fresh,
                constructorLayout = constructor,
                recordLayouts = shapeLayouts layouts,
                registerJoin = \_ _ _ -> lift (Left "sol typed Core: erasure manufactured an implicit join"),
                constructorStores = const []
              }
      evalStateT (eraseVerifiedFunctionWithCasts identityCast contracts types layout fn) 0 >>= id

-- Keep a rounding boundary at each binary32 operation using ordinary
-- binary opcodes (`+`, `-`, `*`, `/`, `<`, `<=`, `>`, `>=`, `==`, `!=`).
plainSolFloatOps :: Prog -> Prog
plainSolFloatOps = M.map (\(ps, b) -> (ps, go b))
  where
    go = \case
      CApp (CApp (CVar op) x) y
        | op `elem` ["F32.+","F32.-","F32.*","F32./"] ->
          CApp (CVar "F32.ofF64") (CApp (CApp (CVar (drop 4 op)) (go x)) (go y))
      CVar v | Just o <- floatOp v -> CVar o
      CApp a b -> CApp (go a) (go b)
      CLam ps e -> CLam ps (go e)
      CLet n a b -> CLet n (go a) (go b)
      CIf c t e -> CIf (go c) (go t) (go e)
      CMk t v fs -> CMk t v (map go fs)
      CTagEq t v e -> CTagEq t v (go e)
      CProj i e -> CProj i (go e)
      e -> e
    floatOp op = case break (== '.') op of
      (w, '.' : o)
        | w `elem` ["F64", "F32"],
          o `elem` ["+", "-", "*", "/", "<", "<=", ">", ">=", "==", "!="] ->
            Just o
      _ -> Nothing

noLambda :: Core -> Bool
noLambda = \case
  CLam _ _ -> False
  CApp a b -> noLambda a && noLambda b
  CLet _ a b -> noLambda a && noLambda b
  CIf a b c -> all noLambda [a, b, c]
  CMk _ _ xs -> all noLambda xs
  CTagEq _ _ x -> noLambda x
  CProj _ x -> noLambda x
  _ -> True
