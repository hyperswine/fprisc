-- Expression plans consumed by native lowering. Source binders keep their
-- checked identity; compiler-generated entries may use reserved names.
module Core.LoweringPlan (Key(..), TE(..), keyName, samePlan, ownershipExpression, planSpine, traversePlanChildren, foldPlanChildren, planOccurs, substitutePlan) where

import Core.Syntax (Core(..), Name, spineOf)
import qualified Data.Set as S
import Core.Identity (BinderId(..), Namespace(..))
import Data.Functor.Const (Const(..))
import Data.Functor.Identity (Identity(..))
import Data.Monoid (Endo(..))
import qualified Data.Map.Strict as M

-- A local the lowering bound: a checked binder, or a scrutinee the match
-- plan names (erasure's fresh `scrut`).
data Key = KBinder BinderId | KScrut Int | KField BinderId | KFact String deriving (Eq, Ord, Show)

-- The planned body: the shapes erasure produces for S1, with typed leaves.
data TE
  = PRef Key
  | PGlobal String
  | PInt Integer
  | PBool Bool
  | PApp String [TE]
  | PTick
  | PIf TE TE TE
  | PLet Key TE TE
  | PErr String
  | PEqInt TE Integer -- erased `(==) scrutinee n`
  | PTag Int Int TE -- erased `CTagEq tid variant scrutinee`
  | PMk Int Int [TE] -- erased `CMk tid variant fields` (slice 3d)
  | PProj Int TE -- erased `CProj index value`
  | PStr String -- erased `CStr s` (slice 3d: an atom's name; 3e: a string literal)
  | PStrEq TE String -- erased `(==) scrutinee "s"` (a string pattern)
  | PList [TE] -- erased `Cons x (Cons y .. Nil)` (slice 3f: a list literal)
  | PCall TE [TE] -- erased `f a b`: an application Lower dispatches itself (slice 3g: closures, code calls, a local head)
  | PLam [Key] TE -- erased `\x y -> body` (Lower refuses it, as it refuses the erased lambda)
  deriving (Eq, Show)

keyName :: Key -> String
keyName k = case k of
  KBinder (BinderId (Namespace ns) i) -> "%typed.binder." ++ ns ++ "." ++ show i
  KScrut n -> "%typed.scrut." ++ show n
  KField (BinderId (Namespace ns) i) -> "%typed.field." ++ ns ++ "." ++ show i
  KFact s -> s

-- Compare two arms under the same outer environment. A renamed local must
-- refer to the same lexical depth in both arms. Free references must match
-- exactly, even when one side shadows a name used by the other.
samePlan :: TE -> TE -> Bool
samePlan = go (0::Int) M.empty M.empty
  where
    go depth left right a b = case (a,b) of
      (PRef x,PRef y) -> case (M.lookup x left,M.lookup y right) of
        (Nothing,Nothing) -> x == y
        (l,r) -> l == r
      (PLet x u v,PLet y w z) -> same u w &&
        go (depth+1) (M.insert x depth left) (M.insert y depth right) v z
      (PIf c t f,PIf d u v) -> same c d && same t u && same f v
      (PApp h xs,PApp k ys) -> h == k && args xs ys
      (PCall f xs,PCall g ys) -> same f g && args xs ys
      (PTag i j u,PTag k l v) -> i == k && j == l && same u v
      (PMk i j xs,PMk k l ys) -> i == k && j == l && args xs ys
      (PProj i u,PProj j v) -> i == j && same u v
      (PEqInt u i,PEqInt v j) -> i == j && same u v
      (PStrEq u i,PStrEq v j) -> i == j && same u v
      (PList xs,PList ys) -> args xs ys
      (PLam{},_) -> False
      _ -> a == b
      where
        same = go depth left right
        args xs ys = length xs == length ys && and (zipWith same xs ys)

-- Ownership instrumentation produces named Core. Resolve its lexical locals
-- once before kernel analysis or SSA emission, including local call heads.
ownershipExpression :: S.Set Name -> Core -> TE
ownershipExpression scope e = case e of
  CVar n | S.member n scope -> PRef (KFact n)
         | otherwise -> PGlobal n
  CInt n -> PInt n
  CStr s -> PStr s
  CApp {} -> case spineOf e of
    (CVar h,args) | S.notMember h scope -> PApp h (map walk args)
    (h,args) -> PCall (walk h) (map walk args)
  CLet n a b -> PLet (KFact n) (walk a) (ownershipExpression (S.insert n scope) b)
  CLam ps b -> PLam (map KFact ps) (ownershipExpression (S.union scope (S.fromList ps)) b)
  CIf c a b -> PIf (walk c) (walk a) (walk b)
  CMk 1 0 [] -> PBool False
  CMk 1 1 [] -> PBool True
  CMk t v xs -> PMk t v (map walk xs)
  CTagEq t v x -> PTag t v (walk x)
  CProj i x -> PProj i (walk x)
  CErr msg -> PErr msg
  where walk = ownershipExpression scope

-- Peel nested applications while retaining the identity of a local head.
planSpine :: TE -> [TE] -> (TE,[TE])
planSpine (PCall h prefix) rest = planSpine h (prefix ++ rest)
planSpine (PApp h prefix) rest = (PGlobal h,prefix ++ rest)
planSpine h rest = (h,rest)

-- Visit immediate children in evaluation order, with the keys newly bound
-- at each child. Consumers decide how to combine those keys with their scope.
traversePlanChildren :: Applicative f => ([Key] -> TE -> f TE) -> TE -> f TE
traversePlanChildren visit t = case t of
  PApp h as -> PApp h <$> traverse walk as
  PIf c a b -> PIf <$> walk c <*> walk a <*> walk b
  PLet k a b -> PLet k <$> walk a <*> visit [k] b
  PEqInt a i -> flip PEqInt i <$> walk a
  PTag tid var a -> PTag tid var <$> walk a
  PMk tid var fs -> PMk tid var <$> traverse walk fs
  PProj i a -> PProj i <$> walk a
  PStrEq a str -> flip PStrEq str <$> walk a
  PList xs -> PList <$> traverse walk xs
  PCall f as -> PCall <$> walk f <*> traverse walk as
  PLam ks b -> PLam ks <$> visit ks b
  PRef _ -> pure t
  PGlobal _ -> pure t
  PInt _ -> pure t
  PBool _ -> pure t
  PTick -> pure t
  PErr _ -> pure t
  PStr _ -> pure t
  where walk = visit []

foldPlanChildren :: (TE -> a -> a) -> a -> TE -> a
foldPlanChildren step acc t =
  appEndo (getConst (traversePlanChildren (const (Const . Endo . step)) t)) acc

-- Syntactic occurrence of a resolved reference, including under binders.
planOccurs :: Key -> TE -> Bool
planOccurs key (PRef k) = k == key
planOccurs key e = foldPlanChildren (\x rest -> planOccurs key x || rest) False e

-- Simultaneous substitution of plan locals. An inserted expression keeps
-- its original references. Callers choose whether rebuilding a let folds it.
substitutePlan :: (Key -> TE -> TE -> TE) -> M.Map Key TE -> TE -> TE
substitutePlan bind = go
  where
    go env t | M.null env = t
    go env t = case t of
      PRef k -> M.findWithDefault t k env
      PLet k a b -> bind k (go env a) (go (M.delete k env) b)
      _ -> runIdentity (traversePlanChildren child t)
      where child ks = Identity . go (foldr M.delete env ks)
