{-# OPTIONS_GHC -O2 #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE LambdaCase #-}
-- The native Core syntax and lexical queries, independent of parsing/inference.
-- Constructor order and Binary encoding remain compatible with FPRISC.Core.
module Core.Syntax (Name, isTypeName, isValueName, Core(..), Prog, directConstructor, representationNode, traverseCoreChildren, substituteCore, occurs, freeVars, definitionReferences, programReferences, assumptionText, isAssumption, pastAssumption, withoutAssumptions,
  ProductMarker(..), productMarker, packName, valueName, spineOf, floatLitBits
) where
import Representation.Contract (Rep)
import Data.Char (isDigit, isLower, isUpper)
import Data.Functor.Identity (Identity(..))
import Data.List (isPrefixOf, stripPrefix)
import Control.DeepSeq (NFData)
import Data.Binary (Binary)
import GHC.Generics (Generic)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

type Name = String

-- | Whether a name is a type's, constructor's or module's, or a value's; of a dotted
-- name, its first part. One leading `_` marks a name as not for use elsewhere (a
-- convention, not enforced) and does not count: `_Node` is a type's name, `_go` a
-- value's. A lone `_` is the wildcard, which is neither.
isTypeName, isValueName :: Name -> Bool
isTypeName n = case n of
  '_' : c : _ -> isUpper c
  c : _ -> isUpper c
  [] -> False
isValueName n = case n of
  '_' : c : _ -> isLower c || isDigit c
  c : _ -> isLower c
  [] -> False

data Core
  = CVar Name
  | CInt Integer
  | CStr String
  | CApp Core Core
  | CLam [Name] Core
  | CLet Name Core Core
  | CIf Core Core Core
  | CMk Int Int [Core]
  | CTagEq Int Int Core
  | CProj Int Core
  | CErr String
  | CRequireRep Rep Core -- checked requirement, consumed by ARC inference
  | CConvertRep Int Core -- deferred conversion, resolved before ownership lowering
  | CRepOccurrence Int Core -- identity assigned during inference, consumed by ownership lowering
  deriving (Show, Eq, Ord, Generic, NFData, Binary)

type Prog = M.Map Name ([Name], Core)

-- Recognize a constructor forwarding its parameters once, in source order.
-- Each phase specifies which representation annotations it may look through.
directConstructor :: (Core -> Core) -> ([Name],Core) -> Maybe (Int,Int,Int)
directConstructor inspect (params,body) = case inspect body of
  CMk tid variant fields | map inspect fields == map CVar params ->
    Just (tid,variant,length params)
  _ -> Nothing

-- Inspect the operation while keeping the original occurrence for evidence lookup.
representationNode :: Core -> Core
representationNode (CRepOccurrence _ value) = value
representationNode value = value

-- Visit immediate operands in evaluation order. The names at an operand
-- are the binders introduced by its parent and visible in that operand.
traverseCoreChildren :: Applicative f => ([Name] -> Core -> f Core) -> Core -> f Core
traverseCoreChildren visit e = case e of
  CVar _ -> pure e
  CInt _ -> pure e
  CStr _ -> pure e
  CApp a b -> CApp <$> walk a <*> walk b
  CLam ps b -> CLam ps <$> visit ps b
  CLet n a b -> CLet n <$> walk a <*> visit [n] b
  CIf c a b -> CIf <$> walk c <*> walk a <*> walk b
  CMk t v xs -> CMk t v <$> traverse walk xs
  CTagEq t v a -> CTagEq t v <$> walk a
  CProj i a -> CProj i <$> walk a
  CRequireRep r x -> CRequireRep r <$> walk x
  CConvertRep k x -> CConvertRep k <$> walk x
  CRepOccurrence k x -> CRepOccurrence k <$> walk x
  CErr _ -> pure e
  where walk = visit []

-- Simultaneous substitution under lexical binders. Callers freshen names
-- first when a binder could capture a free name from a replacement.
substituteCore :: M.Map Name Core -> Core -> Core
substituteCore m = \case
  CVar n -> M.findWithDefault (CVar n) n m
  e -> runIdentity (traverseCoreChildren child e)
  where child ps = Identity . substituteCore (foldr M.delete m ps)

-- An assumption (docs/2026-12-01-ASSUME-FACTS.md) is a test whose failing
-- arm is a dead arm with this text: the precondition pass proved the test,
-- or a caller checked it. Only the compiler writes a CErr, so the prefix
-- cannot be forged from source.
assumptionText :: String -> String
assumptionText t = assumptionPrefix ++ t

assumptionPrefix :: String
assumptionPrefix = "assumption violated: "

isAssumption :: String -> Bool
isAssumption = isPrefixOf assumptionPrefix

-- An expression without its assumptions: each test goes and its passing arm
-- stays, with the binding of a scrutinee only the test read. For analyses
-- that price the code: an assumption emits none.
withoutAssumptions :: Core -> Core
withoutAssumptions = go
  where
    go = \case
      CLet s _ b | Just x <- pastAssumption b, not (occurs s x) -> go x
      e | Just x <- pastAssumption e -> go x
      CApp a b -> CApp (go a) (go b)
      CLam ps b -> CLam ps (go b)
      CLet x a b -> CLet x (go a) (go b)
      CIf c a b -> CIf (go c) (go a) (go b)
      CMk t v fs -> CMk t v (map go fs)
      CTagEq t v x -> CTagEq t v (go x)
      CProj i x -> CProj i (go x)
      e -> e

-- the arm an assumption passes to, when the expression is one
pastAssumption :: Core -> Maybe Core
pastAssumption = \case
  CIf _ x (CErr m) | isAssumption m -> Just x
  CIf _ (CErr m) x | isAssumption m -> Just x
  _ -> Nothing

-- does `x` occur free in `e`?  Stops at the first occurrence, where
-- `freeVars` lists every one (and filters the list at every lambda).
occurs :: Name -> Core -> Bool
occurs x = \case
  CVar n -> n == x
  CApp a b -> occurs x a || occurs x b
  CLam ps b -> x `notElem` ps && occurs x b
  CLet y a b -> occurs x a || (y /= x && occurs x b)
  CIf c t e -> occurs x c || occurs x t || occurs x e
  CMk _ _ fs -> any (occurs x) fs
  CTagEq _ _ e -> occurs x e
  CRequireRep _ e -> occurs x e
  CConvertRep _ e -> occurs x e
  CRepOccurrence _ e -> occurs x e
  CProj _ e -> occurs x e
  _ -> False

freeVars :: Core -> [Name]
freeVars = foldFreeVars (:) [] S.empty

definitionReferences :: ([Name], Core) -> S.Set Name
definitionReferences (ps,body) = foldFreeVars S.insert S.empty (S.fromList ps) body

programReferences :: Prog -> S.Set Name
programReferences = foldMap definitionReferences

foldFreeVars :: (Name -> a -> a) -> a -> S.Set Name -> Core -> a
foldFreeVars collect end scope body = walk scope body end
  where
    -- Preserve occurrence order and duplicates. Filtering the whole suffix
    -- at every let copied the same free occurrences repeatedly; record the
    -- lexical scope instead, and append each free occurrence only once.
    walk bound expr rest = case expr of
      CVar n | S.notMember n bound -> collect n rest
      CApp a b -> walk bound a (walk bound b rest)
      CLam ps b -> walk (S.union bound (S.fromList ps)) b rest
      CLet x a b -> walk bound a (walk (S.insert x bound) b rest)
      CIf c t f -> walk bound c (walk bound t (walk bound f rest))
      CMk _ _ fs -> foldr (walk bound) rest fs
      CTagEq _ _ x -> walk bound x rest
      CRequireRep _ x -> walk bound x rest
      CConvertRep _ x -> walk bound x rest
      CRepOccurrence _ x -> walk bound x rest
      CProj _ x -> walk bound x rest
      _ -> rest

-- Product ABI markers (formerly Core.Syntax)
data ProductMarker = PackWords Int | JoinWords Int deriving (Eq,Show)
packName :: Int -> Name
packName n = "$product.pack"++show n
valueName :: Int -> Name
valueName n = "$product.value"++show n
productMarker :: Name -> Maybe ProductMarker
productMarker name = do
  suffix <- stripPrefix "$product." name
  lookup suffix ([("pack"++show n,PackWords n) | n<-[2..8]]
    ++ [("value"++show n,JoinWords n) | n<-[2..8]])

-- Core utilities (formerly Core.Syntax)
spineOf :: Core -> (Core, [Core])
spineOf = go []
  where
    go acc (CApp f a) = go (a : acc) f
    go acc f = (f, acc)

-- a float LITERAL inside an unboxable body: the desugarer emits
-- f64frombits hi lo (or f32frombits bits) with constant arguments, so
-- it folds to one `li` of the bit pattern.  Without this, any body
-- mentioning 2.0 would fail admission and lose its specialized loop.
floatLitBits :: Core -> Maybe Integer
floatLitBits e = case spineOf e of
  (CVar "f64frombits", [CInt hi, CInt lo]) -> Just ((hi * 4294967296) + (lo `mod` 4294967296))
  (CVar "f32frombits", [CInt b]) -> Just b
  _ -> Nothing

