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
linShapeT = shapeWith (const LU) []

-- the same for the source-level checker, which also knows the types that owe an
-- answer (Frontend.LinearTypes.answerTypes), and what a function takes and gives
sourceShapeT :: [Name] -> [Name] -> Type -> LShape
sourceShapeT answers linNs = shape
  where
    shape = shapeWith (arrow []) answers linNs
    arrow ps t = case t of
      TFn a b -> arrow (shape a : ps) b
      _ -> LFn Unknown [] (reverse ps) (shape t)

shapeWith :: (Type -> LShape) -> [Name] -> [Name] -> Type -> LShape
shapeWith arrows answers linNs = go
  where
    go t = case t of
      TLayout _ -> LU -- immutable descriptor, not an owned element value
      TTupT ts -> LTupS (map go ts)
      TRec row -> let (fs, open) = fields row in LRecS fs open
      TC n | n `elem` linNs -> LL
      TC n | n /= "Reply", n `elem` answers -> LAns n []
      TV v -> LVar ('?' : show v)
      TAp _ _ ->
        let (h, as) = unroll t []
         in case h of
              TC n | n `elem` linNs -> lown n (map go as)
              TC "Reply" | not (null answers) -> LAns "Reply" [] -- its parameter is what the answer is, not a value held
              TC n | n `elem` answers -> LAns n (map go as)
              TC n -> lcon n (map go as)
              _ -> if any (isLin . go) as then LL else LU
      TFn _ _ -> arrows t
      _ -> LU
    unroll (TAp f a) acc = unroll f (a : acc)
    unroll h acc = (h, acc)
    fields (RExt f t r) = let (fs, open) = fields r in ((f, go t) : fs, open)
    fields RNil = ([], False)
    fields (RV _) = ([], True)

