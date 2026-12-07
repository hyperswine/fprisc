{-# LANGUAGE FlexibleContexts #-}
-- Test support: run checked selection and native erasure inside the layout
-- state (Frontend.Desugar's DEnv) the typed unit tests already build.
module CheckedProducts
  (Desugared,desugaredCore,desugaredTyped,desugaredClosed,desugaredTypeContext,
   desugarCheckedUnit,lowerCheckedUnit,desugarCheckedUnitWith,lowerCheckedUnitWith,
   desugarSpecialized,lowerSpecialized,desugarSpecializedWith,lowerSpecializedWith,
   compileTopChecked,lowerToUntyped) where
import Compiler.DataLayout (Layouts(..))
import Compiler.Native.Core
import Control.Monad.State.Strict
import Core.Syntax (Prog)
import qualified Core.Typed.Callback as Callback
import Core.Typed.Close
import Core.Typed.Program
import Core.Typed.Pipeline
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Frontend.Desugar as Legacy
import qualified Frontend.Desugar.Typed as TypedDesugar
import Frontend.Syntax (STop)

newtype Desugared=Desugared NativeCore
desugaredCore (Desugared p)=nativeProgram p
desugaredTyped (Desugared p)=programFunctions (closedInput (nativeClosed p))
desugaredClosed (Desugared p)=closedDefinitions (nativeClosed p)
desugaredTypeContext (Desugared p)=programTypes (closedInput (nativeClosed p))

bridge :: Callback.CallbackMode -> (S.Set String -> Either String TypedDesugar.SourceSelection) -> Legacy.D Desugared
bridge mode select=do
  state<-get
  selected<-either error pure (select (M.keysSet (Legacy.dCons state)))
  output<-either error pure (compileSelectionAt (Legacy.dFresh state) mode (Layouts (Legacy.dCons state) (Legacy.dShapes state) (Legacy.dI64 state)) selected)
  modify (\s->s {Legacy.dFresh=nativeFresh output,Legacy.dJoins=S.toList (nativeJoins output)++Legacy.dJoins s})
  pure (Desugared output)

desugarCheckedUnit :: TypedDesugar.CheckedUnit -> Legacy.D Desugared
desugarCheckedUnit=desugarCheckedUnitWith Callback.PreserveCallbacks
desugarCheckedUnitWith :: Callback.CallbackMode -> TypedDesugar.CheckedUnit -> Legacy.D Desugared
desugarCheckedUnitWith mode unit=bridge mode (\constructors->TypedDesugar.selectUnit constructors unit)
lowerCheckedUnit :: TypedDesugar.CheckedUnit -> Legacy.D Prog
lowerCheckedUnit=lowerCheckedUnitWith Callback.PreserveCallbacks
lowerCheckedUnitWith :: Callback.CallbackMode -> TypedDesugar.CheckedUnit -> Legacy.D Prog
lowerCheckedUnitWith mode=fmap desugaredCore . desugarCheckedUnitWith mode

desugarSpecialized :: TypedDesugar.SpecializedSource -> S.Set String -> Legacy.D Desugared
desugarSpecialized=desugarSpecializedWith Callback.PreserveCallbacks
desugarSpecializedWith :: Callback.CallbackMode -> TypedDesugar.SpecializedSource -> S.Set String -> Legacy.D Desugared
desugarSpecializedWith mode source names=bridge mode (\constructors->TypedDesugar.selectSpecialized constructors source names)
lowerSpecialized :: TypedDesugar.SpecializedSource -> S.Set String -> Legacy.D Prog
lowerSpecialized=lowerSpecializedWith Callback.PreserveCallbacks
lowerSpecializedWith :: Callback.CallbackMode -> TypedDesugar.SpecializedSource -> S.Set String -> Legacy.D Prog
lowerSpecializedWith mode source names=desugaredCore <$> desugarSpecializedWith mode source names

compileTopChecked :: TypedDesugar.CheckedPlans -> [STop] -> Legacy.D Desugared
compileTopChecked plans tops=bridge Callback.PreserveCallbacks (\constructors->TypedDesugar.selectClauses constructors plans tops)
lowerToUntyped :: TypedDesugar.CheckedPlans -> [STop] -> Legacy.D Prog
lowerToUntyped plans tops=desugaredCore <$> compileTopChecked plans tops
