-- Kernel selection returns operands from the same tree it inspects. A
-- checked pattern test and an ordinary function call can erase identically.
module Core.Opt.Vector.Site
  (Site(..), Atom(..), kernelArity, walkSites) where

import Core.LoweringPlan (TE(..), keyName)
import Core.Syntax (Core(..), Name, spineOf)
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
  children go bound e = let walk = go bound in case e of
    CApp a b -> CApp <$> walk a <*> walk b
    CLet n a b -> CLet n <$> walk a <*> go (S.insert n bound) b
    CIf c t f -> CIf <$> walk c <*> walk t <*> walk f
    CMk t v fs -> CMk t v <$> traverse walk fs
    CTagEq t v x -> CTagEq t v <$> walk x
    CProj i x -> CProj i <$> walk x
    CLam ps b -> CLam ps <$> go (S.union bound (S.fromList ps)) b
    _ -> pure e

instance Site TE where
  siteSpine e = spine e []
    where
      spine (PCall h args) rest = spine h (args ++ rest)
      spine (PApp h args) rest = (Named h,args ++ rest)
      spine (PGlobal h) rest = (Named h,rest)
      spine (PRef k) rest = (Named (keyName k),rest)
      spine (PInt n) rest = (Number n,rest)
      spine (PStr s) rest = (Text s,rest)
      spine (PBool b) rest = (Product 1 (fromEnum b) False,rest)
      spine (PMk t v fs) rest = (Product t v (not (null fs)),rest)
      spine _ rest = (Other,rest)
  zeroCapture = PInt 0
  kernelCall = PApp
  children go bound t = let walk = go bound in case t of
    PApp h as -> PApp h <$> traverse walk as
    PIf a b c -> PIf <$> walk a <*> walk b <*> walk c
    PLet k a b -> PLet k <$> walk a <*> go (S.insert (keyName k) bound) b
    PEqInt a i -> flip PEqInt i <$> walk a
    PTag tid var a -> PTag tid var <$> walk a
    PMk tid var fs -> PMk tid var <$> traverse walk fs
    PProj i a -> PProj i <$> walk a
    PStrEq a str -> flip PStrEq str <$> walk a
    PList xs -> PList <$> traverse walk xs
    PCall f as -> PCall <$> walk f <*> traverse walk as
    PLam ks b -> PLam ks <$> go (foldr (S.insert . keyName) bound ks) b
    _ -> pure t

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
