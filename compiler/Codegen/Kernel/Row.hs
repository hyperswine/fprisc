-- A strict tag test on a conditional product can precede every field.
-- Execute its decision tree once per row and pass the selected arm to the
-- field callbacks. The actual column stores still follow all callbacks.
module Codegen.Kernel.Row (mapCalls) where

import Codegen.IR (arityCeiling)
import Codegen.Kernel.Plan (RowArg(..),RowCall(..))
import Core.Primitives (uPrims)
import Core.LoweringPlan
import Core.Opt.Vector.Plan (Projected(..))
import Data.Functor.Identity
import qualified Data.Map.Strict as M
import qualified Data.Set as S

type Field = (([Int],[Int]),([String],Projected))

mapCalls :: String -> S.Set String -> [Field] -> ([RowCall],[RowCall],M.Map String ([String],TE))
mapCalls prefix globals fields =
  let originals = [projectedBody p | (_,(_,p)) <- fields]
      inputs = [zip ps (map CaptureField ms ++ map RowColumn cs) | ((ms,cs),(ps,_)) <- fields]
      fieldNames = [prefix++"_"++show i | i <- [0::Int ..]]
      outputs slots values = zipWith3 (\name args -> make name (args++slots)) fieldNames inputs values
      assemble bindings results =
        (map fst bindings,map fst results,M.fromList (map snd (bindings++results)))
      plain = assemble [] (zipWith3 wire fieldNames inputs originals)
      go n defs slots (PLet k test first:rest)
        | k == KFact "$shapeTest", not (planOccurs k first)
        , Just conditions <- tests test
        , all stable conditions
        , let key = KFact ("$row.test."++show n)
              values = first:rest
              changed = map (replace conditions key) values
        , changed /= values =
            let selector = foldr (\(i,c) next -> PIf c (PInt i) next)
                             (PInt (toInteger (length conditions))) (zip [0..] conditions)
                def = make (prefix++"_test"++show n) (concat (take 1 inputs)++slots) selector
            in go (n+1) (def:defs) (slots++[(keyName key,RowTemp n)]) changed
      go _ [] _ _ = plain
      go _ defs slots values =
        let bindings = reverse defs
            results = outputs slots values
        in if any (\(_,(_, (ps,_))) -> length ps > arityCeiling) (bindings++results)
           then plain else assemble bindings results
  in go 0 [] [] originals
  where
    wire name args body = (RowCall name (map snd args),(name,(map fst args,body)))
    make name args body = wire name (filter (\(param,_) -> planOccurs (KFact param) body) args) body
    -- Only the compiler's pure scalar primitives can be replayed from the
    -- cached decision. A source definition may shadow a primitive.
    stable e = case e of
      PRef (KFact _) -> True
      PInt _ -> True
      PBool _ -> True
      PTag 1 _ x -> stable x
      PEqInt x _ -> stable x
      PApp op xs -> S.notMember op globals && op `elem` uPrims && all stable xs
      _ -> False
    tests (PIf c (PBool b) rest) = (c:) <$> tailTests b rest
    tests _ = Nothing
    tailTests b (PBool end) | end == b = Just []
    tailTests b (PIf c (PBool arm) rest) | arm == b = (c:) <$> tailTests b rest
    tailTests _ _ = Nothing

-- Match exactly the tests the strict prefix performed. Every comparison in
-- the replacement reads a small tagged arm number. Stop at lexical binders
-- that could change a condition's meaning.
replace :: [TE] -> Key -> TE -> TE
replace conditions slot = walk
  where
    walk e | Just body <- match 0 conditions e = body
    walk e = runIdentity (traversePlanChildren visit e)
    visit bound e
      | any (\k -> k == slot || any (planOccurs k) conditions) bound = Identity e
      | otherwise = Identity (walk e)
    match _ [] e = Just (walk e)
    match i (c:cs) (PIf test yes no) | test == c =
      PIf (PEqInt (PRef slot) i) (walk yes) <$> match (i+1) cs no
    match _ _ _ = Nothing
