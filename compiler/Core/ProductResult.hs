-- Rewrite only the returned products. Preserve the evaluation of let
-- initializers, conditions and fields, and leave failing arms alone.
module Core.ProductResult (packCore, reuseCore, packPlan, reusePlan) where

import Core.LoweringPlan (TE(..))
import Core.Syntax (Core(..),packName)

packCore :: (String -> Bool) -> Core -> Either String Core
packCore available=pack coreResult "typed Core erasure: " emit
  where
    emit name fs | available name = Right (foldl CApp (CVar name) fs)
                 | otherwise = Left "typed Core erasure: display spelling would capture a pack"

reuseCore :: Core -> Core -> Either String Core
reuseCore=reuse coreResult "typed Core erasure: " (foldl CApp . CVar)

packPlan :: TE -> Either String TE
packPlan=pack planResult "typed lowering: " (\name fs->Right (PApp name fs))

reusePlan :: TE -> TE -> Either String TE
reusePlan=reuse planResult "typed lowering: " PApp

-- Helpers

data Result e = Under (e -> e) e | Branch (e -> e -> e) e e
              | Fields [e] | Failure | Other

coreResult :: Core -> Result Core
coreResult e=case e of
  CRequireRep rep value -> Under (CRequireRep rep) value
  CLet n rhs body -> Under (CLet n rhs) body
  CIf test yes no -> Branch (CIf test) yes no
  CMk _ _ fields -> Fields fields
  CErr _ -> Failure
  _ -> Other

planResult :: TE -> Result TE
planResult e=case e of
  PLet k rhs body -> Under (PLet k rhs) body
  PIf test yes no -> Branch (PIf test) yes no
  PMk _ _ fields -> Fields fields
  PErr _ -> Failure
  _ -> Other

rewrite :: (e -> Result e) -> String -> (e -> [e] -> Either String e) -> e -> Either String e
rewrite view invalid leaf=go
  where
    go expr=case view expr of
      Under rebuild value -> rebuild <$> go value
      Branch rebuild yes no -> rebuild <$> go yes <*> go no
      Failure -> Right expr
      Fields fs -> leaf expr fs
      Other -> Left invalid

pack :: (e -> Result e) -> String -> (String -> [e] -> Either String e) -> e -> Either String e
pack view prefix emit=rewrite view invalid build
  where
    invalid=prefix++"a local pack that does not end in products"
    build _ fs | width>=2 && width<=8 = emit (packName width) fs
               | otherwise = Left invalid
      where width=length fs

reuse :: (e -> Result e) -> String -> (String -> [e] -> e) -> e -> e -> Either String e
reuse view prefix call root=rewrite view invalid build
  where
    invalid=prefix++"reuse of a value that is not written in place"
    build _ []=Left invalid
    build expr _=Right (call "$reuse.fresh" [root,expr])
