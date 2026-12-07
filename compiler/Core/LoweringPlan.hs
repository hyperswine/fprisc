-- Expression plans consumed by native lowering. Source binders keep their
-- checked identity; compiler-generated entries may use reserved names.
module Core.LoweringPlan (Key(..), TE(..), keyName, toCore, substitutePlan) where

import Core.Identity (BinderId(..), Namespace(..))
import Core.Primitives (entryTickName)
import Core.Syntax (Core(..))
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
  deriving (Eq)

keyName :: Key -> String
keyName k = case k of
  KBinder (BinderId (Namespace ns) i) -> "%typed.binder." ++ ns ++ "." ++ show i
  KScrut n -> "%typed.scrut." ++ show n
  KField (BinderId (Namespace ns) i) -> "%typed.field." ++ ns ++ "." ++ show i
  KFact s -> s

-- the erased form a plan node stands for
toCore :: TE -> Core
toCore t = case t of
  PRef k -> CVar (keyName k)
  PGlobal g -> CVar g
  PInt i -> CInt i
  PBool b -> CMk 1 (if b then 1 else 0) []
  PApp h as -> foldl CApp (CVar h) (map toCore as)
  PTick -> CApp (CVar entryTickName) (CInt 0)
  PIf a b c -> CIf (toCore a) (toCore b) (toCore c)
  PLet k a b -> CLet (keyName k) (toCore a) (toCore b)
  PErr m -> CErr m
  PEqInt a i -> CApp (CApp (CVar "==") (toCore a)) (CInt i)
  PTag tid var a -> CTagEq tid var (toCore a)
  PMk tid var fs -> CMk tid var (map toCore fs)
  PProj i a -> CProj i (toCore a)
  PStr str -> CStr str
  PStrEq a str -> CApp (CApp (CVar "==") (toCore a)) (CStr str)
  PCall f as -> foldl CApp (toCore f) (map toCore as)
  PLam ks b -> CLam (map keyName ks) (toCore b)
  PList xs -> foldr (\x rest -> CApp (CApp (CVar "Cons") (toCore x)) rest) (CVar "Nil") xs

-- Simultaneous substitution of plan locals. An inserted expression keeps
-- its original references. Callers choose whether rebuilding a let folds it.
substitutePlan :: (Key -> TE -> TE -> TE) -> M.Map Key TE -> TE -> TE
substitutePlan bind = go
  where
    go env t | M.null env = t
    go env t = case t of
      PRef k -> M.findWithDefault t k env
      PApp h as -> PApp h (map walk as)
      PIf c a b -> PIf (walk c) (walk a) (walk b)
      PLet k a b -> bind k (walk a) (go (M.delete k env) b)
      PEqInt a i -> PEqInt (walk a) i
      PTag tid var a -> PTag tid var (walk a)
      PMk tid var fs -> PMk tid var (map walk fs)
      PProj i a -> PProj i (walk a)
      PStrEq a str -> PStrEq (walk a) str
      PList xs -> PList (map walk xs)
      PCall f as -> PCall (walk f) (map walk as)
      PLam ks b -> PLam ks (go (foldr M.delete env ks) b)
      _ -> t
      where walk = go env
