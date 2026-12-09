-- Kernel selection returns operands from the same tree it inspects. A
-- checked pattern test and an ordinary function call can erase identically.
module Core.Opt.Vector.Site
  (siteSpine, Atom(..), kernelArity, walkSites) where

import Compiler.VectorABI (elementCallbackArity, elementOperation)
import Core.LoweringPlan (TE(..), keyName, planSpine, traversePlanChildren)
import Core.Syntax (Name)
import qualified Data.Set as S

data Atom = Named Name | Number Integer | Text String | Product Int Int Bool | Other

siteSpine :: TE -> (Atom,[TE])
siteSpine e = let (h,args) = planSpine e [] in (atom h,args)

atom :: TE -> Atom
atom (PGlobal h) = Named h
atom (PRef k) = Named (keyName k)
atom (PInt n) = Number n
atom (PStr s) = Text s
atom (PBool b) = Product 1 (fromEnum b) False
atom (PMk t v fs) = Product t v (not (null fs))
atom _ = Other

kernelArity :: Name -> Maybe Int
kernelArity "Vector.Lin.mapAs" = Just 3
kernelArity h = (+ 1) . elementCallbackArity <$> elementOperation h

-- Select a full call before descending so fusion can consume nested stages.
-- Publish only after walking its runtime operands in evaluation order.
walkSites :: Monad m =>
  (S.Set Name -> TE -> m (Maybe (m Name,[TE]))) -> S.Set Name -> TE -> m TE
walkSites select = go
  where
    go bound e = case planSpine e [] of
      (headExpr,args) | Named name <- atom headExpr, Just count <- kernelArity name ->
        case splitAt count args of
          (prefix, rest@(_ : _)) -> do
            -- Select the saturated prefix of an immediately reapplied result.
            selected <- go bound (apply headExpr prefix)
            apply selected <$> traverse (go bound) rest
          (prefix, []) | length prefix == count -> do
            selected <- select bound e
            case selected of
              Just (publish,operands) -> do
                lowered <- traverse (go bound) operands
                symbol <- publish
                pure (PApp ("$vkernel:" ++ symbol) lowered)
              Nothing -> descend
          _ -> descend
      _ -> descend
      where
        descend = traversePlanChildren (\keys -> go (foldr (S.insert . keyName) bound keys)) e
    apply (PGlobal h) args = PApp h args
    apply (PApp h xs) args = PApp h (xs ++ args)
    apply (PCall f xs) args = PCall f (xs ++ args)
    apply f args = PCall f args
