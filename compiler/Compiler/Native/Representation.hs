-- Preserve checked interface and local aggregate evidence at ARC's erased
-- compatibility boundary. Open source slots retain their tagged fallback;
-- closed local instantiations do not depend on function specialization.
module Compiler.Native.Representation (prepareFor) where
import qualified Compiler.Native.Core as Native
import qualified Core.Typed.Syntax as Core
import Core.Typed.Walk (mapChildrenM)
import Core.Opt.Representation (filterRequirements)
import Data.Functor.Const (Const(..))
import qualified Core.Syntax as Erased
import qualified Core.Typed.Pipeline as Pipeline
import qualified Core.Typed.Program as Program
import qualified Compiler.Native.TypeLayout as Layout
import qualified Type.Substitution as Type
import Type.Syntax (Type(..))
import Representation.Types
import qualified Data.Map.Strict as M

prepareFor :: Native.NativeCore -> Either String (M.Map String CallSignature, LayoutTable, Erased.Prog)
prepareFor native=do
  (uniform,requirements)<-Native.arcProjection native
  let closed=Native.nativeClosed native
      types=Program.programTypes (Pipeline.closedInput closed)
      allTypes=concat [r:ps | (ps,r)<-M.elems interfaces]++
        concatMap (expressionTypes . Core.functionBody . Native.checkedFunction) (M.elems definitions)
  layouts<-(if uniform then Layout.layoutsFor else Layout.layoutsForRaw)
    (Pipeline.closedLayouts closed) types (if uniform then allTypes else filter closedType allTypes)
  pure (M.map (signature uniform layouts) interfaces,layouts,filterRequirements (Layout.admitted layouts) requirements)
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
    representation uniform layouts t | uniform || closedType t=Layout.representation layouts t
                             | otherwise=Nothing
    signature uniform layouts (ps,r)=(if all ((==mempty) . Type.variables) (r:ps) then ClosedSignature else CallSignature)
      (map (representation uniform layouts) ps) (representation uniform layouts r)
