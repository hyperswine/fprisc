-- Let scheduling and indexed accesses on the expression consumed by SSA lowering.
module Core.LoweringPlan.Normalize (normalizePlan, indexedPlan) where

import Core.LoweringPlan
import Data.Functor.Const (Const(..))
import Data.Functor.Identity (Identity(..))
import Data.Monoid (Any(..), Endo(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (isPrefixOf)

-- Named ownership locals may shadow one another. Checked keys are unique.
safeAlias :: Key -> TE -> Bool
safeAlias k@(KFact _) = not . rebinds
  where rebinds = getAny . getConst . traversePlanChildren
          (\ks e -> Const (Any (k `elem` ks || rebinds e)))
safeAlias _ = const True

freeRef :: Key -> TE -> Bool
freeRef k (PRef v) = k == v
freeRef k e = getAny (getConst (traversePlanChildren
  (\ks x -> Const (Any (k `notElem` ks && freeRef k x))) e))

-- A chain is walked top down. Counts track remaining uses, and retained
-- bindings wait innermost first until the next initializer can absorb them.
-- This avoids rescanning the remainder at every binding in generated blocks.
normalizePlan :: TE -> TE
normalizePlan = go M.empty
  where
    go env e = case e of
      PLet k a b -> chain env (counts e) [] k a b
      PRef k -> M.findWithDefault e k env
      _ -> rewrite (runIdentity (traversePlanChildren child e))
      where child ks = Identity . go (foldr M.delete env ks)

    chain env left pending k a b =
      let a' = go env a
          here = counts a
          left' = M.differenceWith (\l h -> Just (l - h)) left here
          next env' remaining kept = case b of
            PLet y c rest -> chain env' remaining kept y c rest
            _ -> foldl (\body (x,rhs) -> rewrite (PLet x rhs body)) (go env' b) kept
      in case a' of
        PStr _ -> next (M.insert k a' env) left' pending
        PInt _ -> next (M.insert k a' env) left' pending
        PRef y | safeAlias y b ->
          next (M.insert k a' env) (M.insertWith (+) y (M.findWithDefault 0 k left') left') pending
        _ -> let (rhs,rest) = absorb pending a'
                 absorb ((y,c):more) n | usedHere y && M.findWithDefault 0 y left' == 0 =
                   absorb more (rewrite (PLet y c n))
                 absorb kept n = (n,kept)
                 usedHere y = M.member y here || any (aliases y) (M.keys here)
                 aliases y v = case M.lookup v env of Just (PRef x) -> x == y; _ -> False
             in next (M.delete k env) left' ((k,rhs):rest)

    counts = referenceCounts

    absent k t f = not (freeRef k t || freeRef k f)
    rewrite e = case e of
      PLet k a b -> case b of
        PRef y | k == y -> a
        PIf c t f -> case c of
          PRef y | k == y, absent k t f -> rewrite (PIf a t f)
          PTag tid v arg | PRef y <- arg, k == y, absent k t f -> rewrite (PIf (PTag tid v a) t f)
          _ -> e
        _ -> e
      PIf c t f | PLet k a b <- c, absent k t f ->
        rewrite (PLet k a (rewrite (PIf b t f)))
      _ -> e

referenceCounts :: TE -> M.Map Key Int
referenceCounts e = M.fromListWith (+) [(k,1) | k <- appEndo (refs e) []]
  where
    refs expr = case expr of
      PRef k -> Endo (k:)
      _ -> getConst (traversePlanChildren (const (Const . refs)) expr)

-- Manual Builtin only: a private address used for exactly one volatile
-- access has no observable identity, so the access goes through the indexed
-- entry and the temporary box is never made. Keep the base/offset evaluation
-- order, access checks and result representation. No alias, intervening
-- effect, shadowed primitive or effectful write argument is accepted by this
-- deliberately small pattern. The address must have no other use: since
-- Rc.release went (ARC amendment A4) nothing frees a boxed Addr but the
-- enclosing arena, so this shape is what keeps an indexed loop from filling
-- the heap.
indexedPlan :: S.Set String -> S.Set Key -> TE -> TE
indexedPlan globals initial body = go initial body
  where
    uses = referenceCounts body
    primitive e = case planSpine e [] of
      (PGlobal h,args) | S.notMember h globals -> Just (h,args)
      _ -> Nothing
    access h = lookup h [("Mem." ++ op ++ width, "$mem." ++ op ++ width ++ "at")
                        | op <- ["read", "write"], width <- ["8", "16", "32", "Word"]]
    pureArg bound e = case e of
      PRef k -> S.member k bound
      PInt _ -> True
      _ -> False
    -- the access, given what its address argument may be
    indexed bound isAddr mem = case primitive mem of
      Just (h,arg:values)
        | Just fused <- access h, Just (base,offset) <- isAddr arg,
          (null values && "Mem.read" `isPrefixOf` h)
            || (length values == 1 && "Mem.write" `isPrefixOf` h && all (pureArg bound) values)
        -> Just (PApp fused (base : offset : values))
      _ -> Nothing
    addAddr e = case primitive e of
      Just ("Addr.add",[base,offset]) -> Just (base,offset)
      _ -> Nothing
    fuse bound e = case e of
      -- a = Addr.add p i; v = Mem.read8 a; ... (a used once)
      PLet addr a inner
        | Just (base,offset) <- addAddr a,
          M.findWithDefault 0 addr uses == 1 ->
            let named arg = case arg of
                  PRef p | p == addr -> Just (base,offset)
                  _ -> Nothing
            in case inner of
                 PLet v mem rest | addr /= v, Just fused <- indexed bound named mem -> PLet v fused rest
                 mem | Just fused <- indexed bound named mem -> fused
                 _ -> e
      -- Mem.read8 (Addr.add p i)
      _ | Just fused <- indexed bound addAddr e -> fused
      _ -> e
    go bound e = fuse bound (runIdentity (traversePlanChildren child e))
      where child ks = Identity . go (foldr S.insert bound ks)
