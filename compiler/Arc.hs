{-# LANGUAGE LambdaCase #-}
-- Conservative, first-order ownership lowering. Input is lambda-lifted Core.
-- Managed local bindings own a reference; evaluating one produces a retained
-- reference. Calls/constructors consume their arguments and return owned values.
-- Cleanup is sequenced before tail transfers, never after them.
module Arc
  ( lowerUnit, lowerUnitWithEntries,
    UnitMode(..),
    arcExterns,
    arcRev,
  ) where

import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Interrupt (UnitMode(..), checkSource, checkLowered)
import Representation (solveUnit)
import qualified Arc.Products as Products
import qualified Arc.Uniform as Uniform
import Representation.Primitives (adapterArities)
import Representation.Types
import Core.Syntax (Core(..), Prog, Name, directConstructor)

arcExterns :: M.Map String Int
arcExterns = M.fromList [("$arc.retain",1),("$arc.release",1),("$arc.setLayout",2)]
  `M.union` adapterArities (const True)

-- Bump when ownership lowering or its runtime ABI changes: keys unit caches.
arcRev :: Int
arcRev = 35

lowerUnit :: UnitMode -> Int -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> Prog -> Either String (Prog, [(String,String)])
lowerUnit mode capacity layouts typeSpec pinned declarations input = do
  (result,notes,_) <- lowerUnitWithEntries mode capacity layouts typeSpec pinned declarations input
  pure (result,notes)

lowerUnitWithEntries :: UnitMode -> Int -> LayoutTable -> Bool -> S.Set String ->
  M.Map String CallSignature -> Prog -> Either String (Prog, [(String,String)], M.Map Name PhysicalEntry)
lowerUnitWithEntries mode capacity layouts typeSpec pinned declarations input = do
  let shapes = productLayouts capacity layouts
      constructors = constructorStubs shapes layouts input
      instrument = mode == OwnedUnit
  entries <- case mode of
    OwnedUnit -> Uniform.planEntries layouts pinned declarations input
    RawUnit -> pure (Uniform.directEntries declarations input)
  (prog,facts,decls) <-
    solveUnit shapes layouts typeSpec pinned constructors entries
  roots <- checkSource mode (expressionFacts facts) pinned prog
  (result, physicalEntries) <- Products.lowerProducts instrument pinned prog facts
  checkLowered mode [workerName (physicalEntries M.! root) | root<-roots] result
  let managedMain = instrument && maybe True ((== Managed) . valueKind . solvedValue facts) (snd <$> M.lookup "main" prog)
  pure (M.insert "$arc.mainManaged" ([],CInt (if managedMain then 1 else 0)) result, decls, physicalEntries)

-- Only the builtin pipeline, after scheduling decisions, may expose these
-- exact constructor bodies. No effect, entry tick or boundary adapter is
-- copied or dropped. The checked definition establishes eligible nominal ids;
-- the solver still selects each instantiated layout (including boxed ones).
constructorStubs :: M.Map String ProductShape -> LayoutTable -> Prog -> M.Map Name (Int,Int,Int)
constructorStubs shapes layouts input=M.mapMaybe stub input
  where
    eligible=S.fromList ([(tid,v) | ScalarLayoutDef tid v _<-M.elems layouts]
      ++ [(tid,v) | shape<-M.elems shapes,let (tid,v,_)=productParts shape])
    stub def = do
      con@(tid,v,_) <- directConstructor strip def
      if S.member (tid,v) eligible then Just con else Nothing
    strip (CRequireRep _ value)=strip value
    strip value=value
