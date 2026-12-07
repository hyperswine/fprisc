{-# LANGUAGE LambdaCase #-}
-- Conservative, first-order ownership lowering. Input is lambda-lifted Core.
-- Managed local bindings own a reference; evaluating one produces a retained
-- reference. Calls/constructors consume their arguments and return owned values.
-- Cleanup is sequenced before tail transfers, never after them.
module Arc
  ( lowerArc,
    lowerArcWith,
    lowerArcWithOptions,
    lowerArcWithLayouts,
    lowerArcWithEvidence,
    lowerArcWithProductEvidence,
    lowerRawWithEvidence,
    lowerRawWithProductEvidence,
    lowerRawWithLayouts,
    arcExterns,
    arcRev,
    primitiveContracts,
  ) where

import Control.Monad (unless)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Interrupt (checkInterruptWithProducts, checkRawUnitWithProducts, checkLoweredProducts)
import Representation (representWithProductLayouts)
import qualified Arc.Products as Products
import qualified Arc.Uniform as Uniform
import Representation.Primitives (primitiveContracts)
import Representation.Types
import Core.Syntax (Core(..), Prog, Name)

arcExterns :: M.Map String Int
arcExterns = M.fromList $ [("$arc.retain",1),("$arc.release",1),("$arc.setLayout",2),("$arc.rawEq",2),("$arc.rawNe",2),("$arc.wordStr",1),("$arc.wordPrint",1)] ++
  [("$arc.F64print",1),("$arc.F32print",1)] ++
  [("$arc." ++ adapter,arity) | (_,arity,adapter) <- primitiveContracts]

-- Bump when ownership lowering or its runtime ABI changes: keys unit caches.
arcRev :: Int
arcRev = 28

lowerArc :: M.Map String Int -> Prog -> Either String Prog
lowerArc = lowerArcWith M.empty

lowerArcWith :: M.Map String CallSignature -> M.Map String Int -> Prog -> Either String Prog
lowerArcWith declarations external input =
  fst <$> lowerArcWithOptions True S.empty declarations external input

lowerArcWithOptions :: Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerArcWithOptions = lowerArcWithLayouts M.empty

lowerArcWithLayouts :: LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerArcWithLayouts=lowerArcWithEvidence M.empty

lowerArcWithEvidence :: M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerArcWithEvidence=lowerArcWithProductEvidence 0

lowerArcWithProductEvidence :: Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerArcWithProductEvidence = lowerUnit OwnedUnit

-- a raw unit: representation kinds as under --arc (Word/Addr/floats
-- unboxed, prims through the raw adapters), the allocation-free contract
-- on every function (Interrupt.checkRawUnit), and NO ownership
-- instrumentation -- nothing here owns anything
lowerRawWithLayouts :: LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String, String)])
lowerRawWithLayouts=lowerRawWithEvidence M.empty

lowerRawWithEvidence :: M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerRawWithEvidence=lowerRawWithProductEvidence 0

lowerRawWithProductEvidence :: Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerRawWithProductEvidence = lowerUnit RawUnit

data UnitMode = OwnedUnit | RawUnit deriving Eq

lowerUnit :: UnitMode -> Int -> M.Map String Rep -> LayoutTable -> Bool -> S.Set String -> M.Map String CallSignature -> M.Map String Int -> Prog -> Either String (Prog, [(String,String)])
lowerUnit mode capacity evidence layouts typeSpec pinned declarations _external input = do
  let shapes = productLayouts capacity layouts
      constructors = constructorStubs shapes evidence layouts input
      instrument = mode == OwnedUnit
  (signatures, entries) <- case mode of
    OwnedUnit -> Uniform.entriesWithConstructors layouts constructors pinned declarations input
    RawUnit -> pure (declarations, Uniform.prepareBodies constructors M.empty input)
  ((prog,ann,paramKinds,immortals,immortalArgs,scalars,decls),products) <-
    representWithProductLayouts shapes evidence layouts typeSpec pinned signatures entries
  let values = productValues products
  roots <- case mode of
    OwnedUnit -> checkInterruptWithProducts scalars values prog
    RawUnit -> checkRawUnitWithProducts scalars values pinned prog
  (result, entryNames) <- Products.lowerProducts instrument pinned prog ann paramKinds immortals immortalArgs scalars products primitiveContracts
  unless (M.null values) $
    checkLoweredProducts instrument primitiveContracts (map (entryNames M.!) roots) result
  let managedMain = instrument && maybe True ((== Managed) . (ann M.!)) (snd <$> M.lookup "main" prog)
  pure (M.insert "$arc.mainManaged" ([],CInt (if managedMain then 1 else 0)) result, decls)

-- Only the builtin pipeline, after scheduling decisions, may expose these
-- exact constructor bodies. No effect, entry tick or boundary adapter is
-- copied or dropped. The checked definition establishes eligible nominal ids;
-- the solver still selects each instantiated layout (including boxed ones).
constructorStubs :: M.Map String ProductShape -> M.Map String Rep -> LayoutTable -> Prog -> M.Map Name (Int,Int,Int)
constructorStubs shapes evidence layouts input=M.mapMaybe stub input
  where
    eligible=S.fromList ([(tid,v) | ScalarLayoutDef tid v _<-M.elems layouts]
      ++ [(tid,v) | shape<-M.elems shapes,let (tid,v,_)=productParts shape])
    stub (ps,b)=case strip b of
      CMk tid v fs | S.member (tid,v) eligible,map strip fs==map CVar ps->Just (tid,v,length ps)
      _->Nothing
    strip (CApp (CVar marker) value) | M.member marker evidence=strip value
    strip value=value
