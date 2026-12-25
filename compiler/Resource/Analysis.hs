-- Shared source-model resource analysis. CLI and editor consume the same
-- equations; size annotations enter only through independently verified facts.
module Resource.Analysis (Analysis(..), analyze, surfaceNames) where
import qualified Cost
import Resource.Operands (labelOperands)
import qualified Resource.ResultSize as ResultSize
import qualified Resource.SmallInt as SmallInt
import qualified Compiler.Native.Core as NativeCore
import qualified Core.Typed.Syntax as TCore
import Core.Syntax (Name, Prog)
import Frontend.Syntax
import Safety (Measure)
import Type.Syntax (Scheme(..), Type(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Analysis = Analysis
  { parameters :: M.Map Name [Name]
  , declarations :: M.Map Name Cost.Declared
  , declarationErrors :: [String]
  , sizes :: M.Map Name Cost.Cost
  , equations :: M.Map Name (Cost.CostEq, Cost.CostEq)
  -- what the equations of these functions assume of the Ints they compute on
  , assumptions :: S.Set Name -> M.Map Name SmallInt.Reliance
  -- a cost of a function in its source's words: its parameters, and the
  -- fields of those that are records
  , sourced :: Name -> Cost.Cost -> Cost.Cost
  }

surfaceNames :: [STop] -> M.Map Name [Name]
surfaceNames tops = M.fromList
  [(n, [case p of PVar v -> v; PSig v _ -> v; _ -> "arg" ++ show i
       | (i,p) <- zip [1 :: Int ..] ps])
  | TBind n ps _ _ <- M.elems (M.fromListWith (\_ old -> old)
      [(n,t) | t@(TBind n _ _ _) <- tops])]

-- `costProg` is what the equations price: the emitted program without its
-- assumptions. `native` is the checked program it came from, which still has
-- them, `wordBytes` the target's word, and `raw` the ABI of a Builtin image.
analyze :: Int -> Bool -> S.Set Name -> M.Map Name Measure -> M.Map Name Integer
        -> [STop] -> NativeCore.NativeCore -> Prog -> (Analysis,S.Set Name -> Analysis)
analyze wordBytes raw requested measTable coefs finalTops native costProg =
  (summary eqs,summary . more . S.union contractRoots)
  where
    summary equated = Analysis surface declared declErrs verifiedSizes equated
      (SmallInt.reliances wordBytes measTable (NativeCore.nativeProgramWith labelOperands native))
      (\n -> Cost.nameFields (fieldTypes n) . Cost.inSourceNames surface costProg n)
    surface = surfaceNames finalTops
    fieldTypes n = M.fromList
      [ (p, ty) | Just fn <- [M.lookup n sizeDefinitions]
      , (p, b) <- zip (M.findWithDefault [] n surface) (TCore.functionParameters fn)
      , Forall _ _ ty <- [TCore.binderScheme b] ]
    (declared0, declErrs) = Cost.declaredBounds (M.keysSet coefs) surface costProg finalTops
    -- the manifest binds the coefficients; without one a bound that
    -- uses them stays symbolic and cannot be judged
    declared = M.map (\d -> d {Cost.dWork = Cost.substCoefs coefs <$> Cost.dWork d, Cost.dAlloc = Cost.substCoefs coefs <$> Cost.dAlloc d, Cost.dLive = Cost.substCoefs coefs <$> Cost.dLive d, Cost.dSize = Cost.substCoefs coefs <$> Cost.dSize d}) declared0
    -- Implicit checks must verify every declared contract, including
    -- unused imports, but need no equations for unrelated functions.
    -- Reports and target judgements retain the whole-program view.
    contractRoots = M.keysSet (M.filter (\d -> Cost.dWork d /= Nothing || Cost.dAlloc d /= Nothing || Cost.dLive d /= Nothing) declared)
    sizeDefinitions = M.map NativeCore.checkedFunction
      (NativeCore.nativeDefinitions native)
    sizeCandidates = M.mapMaybeWithKey (\n d -> do
      bound <- Cost.dSize d
      fn <- M.lookup n sizeDefinitions
      (ps,_) <- M.lookup n costProg
      let qs = map TCore.binderName (TCore.functionParameters fn)
      Cost.rebindSizeBound ps qs bound) declared
    sizeProofs = ResultSize.proveSizes measTable sizeCandidates native
    verifiedSizes = ResultSize.verifiedBounds sizeProofs
    -- by position: the emitted program may have renamed the checked one's
    ints = M.mapMaybeWithKey (\n (ps,_) -> do
      fn <- M.lookup n sizeDefinitions
      let checked = TCore.functionParameters fn
      if length checked == length ps
        then Just (S.fromList [p | (p,b) <- zip ps checked, Forall _ _ (TC "Int") <- [TCore.binderScheme b]])
        else Nothing) costProg
    (eqs,more) = Cost.costQueries (Cost.ForReport (Cost.numbersOn wordBytes raw) ints) verifiedSizes
      (S.union requested contractRoots)
      measTable declared costProg
