-- Preserve checked interface and local aggregate evidence at ARC's erased
-- compatibility boundary. Open source slots retain their tagged fallback;
-- closed local instantiations do not depend on function specialization.
module Compiler.Native.Representation (prepareFor) where
import qualified Compiler.Native.Core as Native
import qualified Core.Typed.Syntax as Core
import Core.Typed.Walk (mapChildrenM)
import Data.Functor.Const (Const(..))
import qualified Core.Syntax as Erased
import qualified Core.Typed.Pipeline as Pipeline
import qualified Core.Typed.Program as Program
import qualified Compiler.Native.TypeLayout as Layout
import qualified Type.Substitution as Type
import Type.Syntax (Type(..))
import Representation.Types
import qualified Data.Map.Strict as M

prepareFor :: Bool -> Native.NativeCore -> Either String (M.Map String CallSignature, LayoutTable, Erased.Prog)
prepareFor uniform native=do
  let closed=Native.nativeClosed native
      types=Program.programTypes (Pipeline.closedInput closed)
      allTypes=concat [r:ps | (ps,r)<-M.elems interfaces]++
        concatMap (expressionTypes . Core.functionBody . Native.checkedFunction) (M.elems definitions)
  layouts<-(if uniform then Layout.layoutsFor else Layout.layoutsForRaw)
    (Pipeline.closedLayouts closed) types (if uniform then allTypes else filter closedType allTypes)
  let annotation e value = case representation layouts (Core.exprType e) of
        Just rep@LayoutRep{} -> Erased.CRequireRep rep value
        Just UniformRep | uniform && Layout.openRecord (Core.exprType e) -> Erased.CRequireRep UniformRep value
        Just (DataRep 1) | uniform && hasBool -> Erased.CRequireRep (DataRep 1) value
        _ -> value
      hasBool = TC "Bool" `elem` allTypes
      hasEvidence = not (M.null layouts) || uniform && (hasBool || any Layout.openRecord allTypes)
  program<-if hasEvidence then Native.annotatedProgram annotation native else pure (Native.nativeProgram native)
  pure (M.map (signature layouts) interfaces,layouts,program)
  where
    expressionTypes e=Core.exprType e:getConst (mapChildrenM (Const . expressionTypes) e)
    definitions=Native.nativeDefinitions native
    interfaces=M.mapWithKey checked definitions
    checked name definition=
      let fn=Native.checkedFunction definition
          ps=map Core.binderType (Core.functionParameters fn)
          r=Core.exprType (Core.functionBody fn)
      -- Runtime roots have no source caller. Their ABI supplies otherwise
      -- unconstrained slots, while concrete incompatible evidence must still
      -- reach the representation check and fail.
      in if name=="machineInterrupt"
         then (map (rootSlot (TC "I64")) ps,rootSlot (TC "Unit") r)
         else (ps,r)
    rootSlot expected (TV _)=expected
    rootSlot _ concrete=concrete
    closedType t=Type.variables t==mempty
    representation layouts t | uniform || closedType t=Layout.representation layouts t
                             | otherwise=Nothing
    signature layouts (ps,r)=(if all ((==mempty) . Type.variables) (r:ps) then ClosedSignature else CallSignature)
      (map (representation layouts) ps) (representation layouts r)
