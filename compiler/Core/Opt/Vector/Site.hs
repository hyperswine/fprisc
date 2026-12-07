-- Kernel selection returns operands from the same tree it inspects. A
-- checked pattern test and an ordinary function call can erase identically.
module Core.Opt.Vector.Site
  (Site(..), Atom(..), kernelArity, walkSites) where

import Core.LoweringPlan (TE(..), keyName, planSpine, traversePlanChildren)
import Core.Syntax (Core(..), Name, spineOf, traverseCoreChildren)
import qualified Data.Set as S

data Atom = Named Name | Number Integer | Text String | Product Int Int Bool | Other

class Site e where
  siteSpine :: e -> (Atom,[e])
  zeroCapture :: e
  kernelCall :: Name -> [e] -> e
  children :: Monad m => (S.Set Name -> e -> m e) -> S.Set Name -> e -> m e

instance Site Core where
  siteSpine e = let (hd,args) = spineOf e in (atom hd,args)
    where
      atom (CVar h) = Named h
      atom (CInt n) = Number n
      atom (CStr s) = Text s
      atom (CMk t v fs) = Product t v (not (null fs))
      atom _ = Other
  zeroCapture = CInt 0
  kernelCall h = foldl CApp (CVar h)
  children go bound = traverseCoreChildren under
    where under names = go (foldr S.insert bound names)

instance Site TE where
  siteSpine e = let (h,args) = planSpine e [] in (atom h,args)
    where
      atom (PGlobal h) = Named h
      atom (PRef k) = Named (keyName k)
      atom (PInt n) = Number n
      atom (PStr s) = Text s
      atom (PBool b) = Product 1 (fromEnum b) False
      atom (PMk t v fs) = Product t v (not (null fs))
      atom _ = Other
  zeroCapture = PInt 0
  kernelCall = PApp
  children go bound e = case planSpine e [] of
    (headExpr, args) | Just name <- headName headExpr, Just arity <- kernelArity name,
                       (prefix,rest) <- splitAt arity args, not (null rest) -> do
      -- A named application is curried. Its saturated prefix can be a site
      -- even when the caller immediately applies the result again.
      selected <- go bound (apply headExpr prefix)
      apply selected <$> traverse (go bound) rest
    _ -> traversePlanChildren under e
    where
      under keys = go (foldr (S.insert . keyName) bound keys)
      headName (PGlobal name) = Just name
      headName (PRef k) = Just (keyName k)
      headName _ = Nothing
      apply (PGlobal h) args = PApp h args
      apply (PApp h xs) args = PApp h (xs ++ args)
      apply (PCall f xs) args = PCall f (xs ++ args)
      apply f args = PCall f args


kernelArity :: Name -> Maybe Int
kernelArity h = lookup h [("Vec.map",2),("Vec.filter",2),("Vec.fold",3),("Vec.mapAs",3)]

-- Select a full call before descending so fusion can consume nested stages.
-- Publish only after walking its runtime operands in evaluation order.
walkSites :: (Monad m, Site e) =>
  (S.Set Name -> e -> m (Maybe (m Name,[e]))) -> S.Set Name -> e -> m e
walkSites select = go
  where
    go bound e = case siteSpine e of
      (Named h,args) | Just count <- kernelArity h, length args == count -> do
        selected <- select bound e
        case selected of
          Just (publish,operands) -> do
            lowered <- traverse (go bound) operands
            symbol <- publish
            pure (kernelCall ("$vkernel:" ++ symbol) lowered)
          Nothing -> descend
      _ -> descend
      where descend = children go bound e
