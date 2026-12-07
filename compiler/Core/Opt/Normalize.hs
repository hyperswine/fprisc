{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE RankNTypes #-}
module Core.Opt.Normalize (normArc, normIn, normalizePlan, indexedMemory, indexedPlan) where
import Core.Syntax
import Core.LoweringPlan
import Data.Functor.Const (Const(..))
import Data.Functor.Identity (Identity(..))
import Data.Monoid (Any(..), Endo(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.List (isPrefixOf)

normArc :: Core -> Core
normArc = normIn S.empty

-- Both IRs expose the constructs needed for let scheduling. Other nodes
-- retain their own syntax and are reached through the scoped child traversal.
data Node k e = Let k e e | Branch e e e | Tag Int Int e | Ref k | Literal | Other

data LetSyntax k e = LetSyntax
  { node :: e -> Node k e
  , bind :: k -> e -> e -> e
  , branch :: e -> e -> e -> e
  , tag :: Int -> Int -> e -> e
  , children :: forall f. Applicative f => ([k] -> e -> f e) -> e -> f e
  , freeUse :: k -> e -> Bool
  , aliasAllowed :: S.Set k -> k -> e -> Bool
  }

normIn :: S.Set Name -> Core -> Core
normIn = normalize coreSyntax

coreSyntax :: LetSyntax Name Core
coreSyntax = LetSyntax view CLet CIf CTagEq traverseCoreChildren occurs canAlias
  where
    view = \case
      CLet k a b -> Let k a b
      CIf c t f -> Branch c t f
      CTagEq t v a -> Tag t v a
      CVar k -> Ref k
      CInt _ -> Literal
      CStr _ -> Literal
      _ -> Other
    -- A global of arity zero evaluates when named. Only substitute an alias
    -- for a lexical local, and only where its name cannot be captured.
    canAlias scope k body = S.member k scope && not (rebinds k body)
    rebinds k = getAny . getConst . traverseCoreChildren
      (\ks e -> Const (Any (k `elem` ks || rebinds k e)))

normalizePlan :: TE -> TE
normalizePlan = normalize planSyntax S.empty

planSyntax :: LetSyntax Key TE
planSyntax = LetSyntax view PLet PIf PTag traversePlanChildren free alias
  where
    -- Source binders have distinct identities. Ownership locals and other
    -- named keys can shadow one another, so moving an alias must avoid capture.
    alias _ k@(KFact _) body = not (rebinds k body)
    alias _ _ _ = True
    rebinds k = getAny . getConst . traversePlanChildren
      (\ks e -> Const (Any (k `elem` ks || rebinds k e)))
    free k (PRef v) = k == v
    free k e = getAny (getConst (traversePlanChildren
      (\ks x -> Const (Any (k `notElem` ks && free k x))) e))
    view = \case
      PLet k a b -> Let k a b
      PIf c t f -> Branch c t f
      PTag t v a -> Tag t v a
      PRef k -> Ref k
      PInt _ -> Literal
      PStr _ -> Literal
      _ -> Other

-- A chain is walked top down. Counts track remaining uses, and retained
-- bindings wait innermost first until the next initializer can absorb them.
-- This avoids rescanning the remainder at every binding in generated blocks.
normalize :: Ord k => LetSyntax k e -> S.Set k -> e -> e
normalize syntax = go M.empty
  where
    view = node syntax
    go env scope e = case view e of
      Let k a b -> chain env scope (counts e) [] k a b
      Ref k -> M.findWithDefault e k env
      _ -> rewrite (runIdentity (children syntax child e))
      where child ks = Identity . go (foldr M.delete env ks) (foldr S.insert scope ks)

    chain env scope left pending k a b =
      let a' = go env scope a
          here = counts a
          left' = M.differenceWith (\l h -> Just (l - h)) left here
          next env' remaining kept = case view b of
            Let y c rest -> chain env' scope' remaining kept y c rest
            _ -> foldl (\body (x,rhs) -> rewrite (bind syntax x rhs body)) (go env' scope' b) kept
          scope' = S.insert k scope
      in case view a' of
        Literal -> next (M.insert k a' env) left' pending
        Ref y | aliasAllowed syntax scope y b ->
          next (M.insert k a' env) (M.insertWith (+) y (M.findWithDefault 0 k left') left') pending
        _ -> let (rhs,rest) = absorb pending a'
                 absorb ((y,c):more) n | usedHere y && M.findWithDefault 0 y left' == 0 =
                   absorb more (rewrite (bind syntax y c n))
                 absorb kept n = (n,kept)
                 usedHere y = M.member y here || any (aliases y) (M.keys here)
                 aliases y v = case view <$> M.lookup v env of Just (Ref x) -> x == y; _ -> False
             in next (M.delete k env) left' ((k,rhs):rest)

    counts = referenceCounts syntax

    absent k t f = not (freeUse syntax k t || freeUse syntax k f)
    rewrite e = case view e of
      Let k a b -> case view b of
        Ref y | k == y -> a
        Branch c t f -> case view c of
          Ref y | k == y, absent k t f -> rewrite (branch syntax a t f)
          Tag tid v arg | Ref y <- view arg, k == y, absent k t f -> rewrite (branch syntax (tag syntax tid v a) t f)
          _ -> e
        _ -> e
      Branch c t f | Let k a b <- view c, absent k t f ->
        rewrite (bind syntax k a (rewrite (branch syntax b t f)))
      _ -> e

referenceCounts :: Ord k => LetSyntax k e -> e -> M.Map k Int
referenceCounts syntax e = M.fromListWith (+) [(k,1) | k <- appEndo (refs e) []]
  where
    refs expr = case node syntax expr of
      Ref k -> Endo (k:)
      _ -> getConst (children syntax (const (Const . refs)) expr)

-- Manual Builtin only: a private address used for one volatile access and
-- immediately released has no observable identity. Keep the base/offset
-- evaluation order, access checks and result representation, but avoid the
-- temporary box. No alias, intervening effect, shadowed primitive, retained
-- address or effectful write argument is accepted by this deliberately small
-- pattern. The release still yields Unit when its result is used.
indexedMemory :: S.Set String -> S.Set String -> Core -> Core
indexedMemory = indexedAccess coreSyntax named call unit isInt
  where
    named scope e = case spineOf e of
      (CVar h,args) | S.notMember h scope -> Just (h,args)
      _ -> Nothing
    call h = foldl CApp (CVar h)
    unit = CMk 0 0 []
    isInt (CInt _) = True
    isInt _ = False

indexedPlan :: S.Set String -> S.Set Key -> TE -> TE
indexedPlan = indexedAccess planSyntax named PApp (PMk 0 0 []) isInt
  where
    named _ e = case planSpine e [] of
      (PGlobal h,args) -> Just (h,args)
      _ -> Nothing
    isInt (PInt _) = True
    isInt _ = False

indexedAccess :: Ord k => LetSyntax k e -> (S.Set k -> e -> Maybe (String,[e]))
  -> (String -> [e] -> e) -> e -> (e -> Bool) -> S.Set String -> S.Set k -> e -> e
indexedAccess syntax named call unit isInt globals initial body = go initial body
  where
    uses = referenceCounts syntax body
    view = node syntax
    letIn = bind syntax
    primitive bound e = do
      (h,args) <- named bound e
      if S.member h globals then Nothing else Just (h,args)
    access h = lookup h [("Mem." ++ op ++ width, "$mem." ++ op ++ width ++ "at")
                        | op <- ["read", "write"], width <- ["8", "16", "32", "Word"]]
    releases bound addr e = case primitive bound e of
      Just ("Rc.release",[arg]) | Ref p <- view arg -> p == addr
      _ -> False
    release bound addr e = case view e of
      Let r a rest | r /= addr, releases bound addr a -> Just (letIn r unit rest)
      _ | releases bound addr e -> Just unit
      _ -> Nothing
    pureArg bound e = case view e of
      Ref k -> S.member k bound
      _ -> isInt e
    fuse bound e = case view e of
      Let addr a inner
        | Let v mem rest <- view inner, addr /= v,
          Just ("Addr.add",[base,offset]) <- primitive bound a,
          M.findWithDefault 0 addr uses == 2,
          Just (h,arg:values) <- primitive (S.insert addr bound) mem,
          Just fused <- access h, Ref p <- view arg, p == addr,
          (null values && "Mem.read" `isPrefixOf` h)
            || (length values == 1 && "Mem.write" `isPrefixOf` h && all (pureArg bound) values),
          Just tail' <- release (S.insert v (S.insert addr bound)) addr rest ->
            letIn v (call fused (base : offset : values)) tail'
      _ -> e
    go bound e = fuse bound (runIdentity (children syntax child e))
      where child ks = Identity . go (foldr S.insert bound ks)
