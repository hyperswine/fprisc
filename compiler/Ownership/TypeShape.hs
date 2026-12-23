-- Intent: The ownership shape of a type that inference found. `linShapeT` is the
-- typed Core's view, where only a type declared linear is an owner and a function
-- is plain data; `sourceShapeT` is the source-level linearity check's, which also
-- counts what a type holds in its fields and knows what a function takes and gives.
--
-- Ownership shapes are a projection of checked types, independent of the
-- inference solver. Sharing this projection lets Core lint validate retained
-- shape annotations against the same linear-type model as source checking.
module Ownership.TypeShape (linShapeT, sourceShapeT) where
import Core.Syntax (Name)
import Type.Syntax
import Ownership.Shape

-- Infer.Type -> LShape, mirroring FPRISC.shapeOfTy's rules on the
-- inference-side type language: a linear-named TC is LL, a type variable
-- is symbolic (LVar: instantiated at each call, constrained by the body),
-- a generic type keeps its arguments' shapes (LCon), tuples/records
-- preserve their fields.  To the compiler a function is LU: that a closure
-- over an owner is used once is the source-level checker's business.
linShapeT :: [Name] -> Type -> LShape
linShapeT linNs = shapeWith (const LU) (\n -> if n `elem` linNs then lown n else lcon n)

-- the same for the source-level checker, by the types' declarations
-- (Frontend.LinearTypes.owners)
sourceShapeT :: Owners -> Type -> LShape
sourceShapeT owners = shape
  where
    shape = shapeWith (arrow []) (ofType owners)
    arrow ps t = case t of
      TFn a b -> arrow (shape a : ps) b
      _ -> LFn Unknown [] (reverse ps) (shape t)

shapeWith :: (Type -> LShape) -> (Name -> [LShape] -> LShape) -> Type -> LShape
shapeWith arrows applied = go
  where
    go t = case t of
      TLayout _ -> LU -- immutable descriptor, not an owned element value
      TTupT ts -> LTupS (map go ts)
      TRec row -> let (fs, open) = fields row in LRecS fs open
      TC n -> applied n []
      TV v -> LVar ('?' : show v)
      TAp _ _ ->
        let (h, as) = unroll t []
         in case h of
              TC n -> applied n (map go as)
              _ -> if any (isLin . go) as then LL else LU
      TFn _ _ -> arrows t
      _ -> LU
    unroll (TAp f a) acc = unroll f (a : acc)
    unroll h acc = (h, acc)
    fields (RExt f t r) = let (fs, open) = fields r in ((f, go t) : fs, open)
    fields RNil = ([], False)
    fields (RV _) = ([], True)
