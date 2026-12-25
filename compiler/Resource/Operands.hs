-- Intent: what an operation works on, read off the checked types of its
-- operands, where that decides its cost. Erased Core has a single `==` for every
-- type and a single `Vector.Lin.get` for every row, so an equation that charged
-- each use one step called a comparison of two lists constant, and rebuilding a
-- tuple free.
--
-- `labelOperands` writes what the types say into the operation's name where
-- typed Core is erased for the cost report, and `operands` reads it back. Only
-- the report's own copy of the program carries these names: generated code, the
-- region planner and the Sol VM keep the plain operation.
module Resource.Operands (Operands(..), Comparison(..), Row(..), labelOperands, operands, compared) where

import qualified Core.Typed.Syntax as T
import Core.Syntax (Core(..), Name)
import Core.VectorRead (Element(..), peekNameAs, reads)
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Text.Read (readMaybe)
import Prelude hiding (reads)
import Type.Syntax (Scheme(..), Type(..), mentionsFloat)
import qualified Type.Syntax as Type

data Operands
  = Compares Comparison
  -- the rows of the linear vector it reads, and of the one it answers
  | Rows Row Row
  -- a hash table whose keys are Ints
  | IntKeys
  deriving (Eq, Read, Show)

-- | One row of a linear vector: how many columns hold it, and the bytes of the
-- cells a read builds to answer it. None where the element is a single word.
data Row = Row Integer Integer deriving (Eq, Read, Show)

data Comparison
  -- A value whose type fixes how many parts it has. True: one of them is an
  -- Int, which is only a single step while one side of it stays small.
  = Parts Integer Bool
  -- A String: its length, then its bytes.
  | Text
  -- A value whose size the type does not bound, by the name of its type.
  | Walk String
  deriving (Eq, Read, Show)

-- | The annotation for an erasure of `types`' program.
labelOperands :: T.TypeContext -> T.Expr -> Core -> Core
labelOperands types = label
  where
    comparison = comparisonOf types
    label e core = case (T.exprNode e, core) of
      (T.Var (T.Global op _), CVar name)
        | name == op, Just works <- on op (arrows (T.exprType e)) -> CVar (op ++ "#" ++ show works)
      _ -> core
    on op (args, answer)
      | op `elem` ["==", "!="] = Just (Compares (case args of
          operand : _ -> comparison operand
          [] -> Walk "a value of unknown type"))
      | op `S.member` rowOperations, rows@(row : _) <- concatMap elements (args ++ [answer]) =
          Rows <$> rowOf row <*> rowOf (last rows)
      | op `S.member` keyedOperations, any intKeyed (args ++ [answer]) = Just IntKeys
      | otherwise = Nothing
    elements ty = case ty of
      TAp (TC "VectorLin") a -> [a]
      TTupT ts -> concatMap elements ts
      _ -> []
    intKeyed ty = case applied ty of
      (TC table, key : _) -> table `elem` ["MapLin", "FixedMap"] && key == TC "Int"
      (TTupT ts, _) -> any intKeyed ts
      _ -> False

-- | An operation of the cost program, and what its label says it works on.
-- A plain `==` has none: the compiler writes one for a literal pattern, against
-- the literal.  `#` cannot occur in a source name, so no program can spell one.
operands :: Name -> (Name, Maybe Operands)
operands name = case break (== '#') name of
  (op@(_ : _), _ : works) | Just known <- readMaybe works -> (op, Just known)
  _ -> (name, Nothing)

compared :: Name -> Maybe Comparison
compared name = case operands name of
  (_, Just (Compares c)) -> Just c
  _ -> Nothing

-- Helpers

-- the operations on a linear vector whose cost depends on its rows
rowOperations :: S.Set Name
rowOperations = S.fromList (
  [ "Vector.Lin." ++ op | op <- ["newAs", "fromListAs", "mapAs", "new", "push", "get", "set", "fromList", "toList", "map", "filter", "fold", "split", "dup", "freeze", "free"]]
  ++ map (peekNameAs AnyElement) reads)

keyedOperations :: S.Set Name
keyedOperations = S.fromList [table ++ op | table <- ["mapLin", "fixedmap"], op <- ["Insert", "InsertWith", "Slot", "Remove"]]

-- The runtime's rule (fix_layout, tree_get, runtime/vec.c; Compiler.VectorLayout
-- for floats): a tuple or a record has a column per field and is rebuilt when it
-- is read, a product inside it is a pointer unless there is a float in it, and
-- any other value is one word. Nothing where the type does not say.
rowOf :: Type -> Maybe Row
rowOf ty = case ty of
  TLayout t -> rowOf t
  TTupT ts@(_ : _) -> product' ts
  TRec row | Just fs@(_ : _) <- fieldsOf row -> product' fs
  _ | known ty -> Just word
  _ -> Nothing
  where
    word = Row 1 0
    product' fields = foldr add (Row 0 (8 + 8 * fromIntegral (length fields))) <$> mapM field fields
    add (Row c b) (Row c' b') = Row (c + c') (b + b')
    field t = if mentionsFloat t then rowOf t else if known t then Just word else Nothing
    known t = case applied t of
      (TV _, _) -> False
      (TRec row, _) -> fieldsOf row /= Nothing
      _ -> True

-- The runtime (veq, runtime/prims.inc) compares headers and then every field,
-- so a type with no recursion in it has a fixed number of parts: one for the
-- value and those of its fields, taking the largest constructor.
comparisonOf :: T.TypeContext -> Type -> Comparison
comparisonOf (T.TypeContext _ constructors) = go S.empty
  where
    go seen ty = case ty of
      TV _ -> Walk "a type parameter"
      TLayout t -> go seen t
      TFn _ _ -> Parts 1 False -- by identity
      TTupT ts -> together (map (go seen) ts)
      TRec row -> maybe (Walk "a record with unknown fields") (together . map (go seen)) (fieldsOf row)
      _ | Just simple <- scalar ty -> simple
        | S.member ty seen || S.size seen >= nesting -> Walk (headName ty)
        | (TC name, args) <- applied ty, Just cons <- M.lookup name families ->
            largest [together (map (go (S.insert ty seen)) (fields args)) | fields <- cons]
        | otherwise -> Walk (headName ty)
    scalar ty = case applied ty of
      (TC "String", []) -> Just Text
      (TC "Int", []) -> Just (Parts 1 True)
      (TC name, _) | name `elem` byIdentity -> Just (Parts 1 False)
      _ -> Nothing
    -- one compare of a word: fixed widths, floats, handles and linear owners
    byIdentity = ["Bool", "Unit", "I32", "I64", "F32", "F64", "Word", "Addr", "Atom", "Actor", "VectorLin"]
    -- a type may contain itself at a different instance, without end
    nesting = 8
    together parts = foldr add (Parts 1 False) parts
    add (Parts n a) (Parts m b) = Parts (n + m) (a || b)
    add w@(Walk _) _ = w
    add _ w@(Walk _) = w
    add _ _ = Walk "a value holding a String"
    largest = foldr widest (Parts 1 False)
    widest (Parts n a) (Parts m b) = Parts (max n m) (a || b)
    widest w@(Walk _) _ = w
    widest _ w = w
    headName ty = case applied ty of
      (TC name, _) -> takeWhile (/= '@') name
      _ -> "a value of unknown type"
    -- each type's constructors, as the field types of an instance
    families = M.fromListWith (++)
      [ (name, [\args -> map (instantiate (M.fromList (zip params args))) fields])
        | Forall _ _ ty <- M.elems constructors,
          let (fields, result) = arrows ty,
          (TC name, params) <- [applied result] ]
    instantiate params ty = case M.lookup ty params of
      Just t -> t
      Nothing -> case ty of
        TAp a b -> TAp (instantiate params a) (instantiate params b)
        TFn a b -> TFn (instantiate params a) (instantiate params b)
        TTupT ts -> TTupT (map (instantiate params) ts)
        TRec row -> TRec (instantiateRow params row)
        TLayout t -> TLayout (instantiate params t)
        _ -> ty
    instantiateRow params row = case row of
      Type.RExt l t rest -> Type.RExt l (instantiate params t) (instantiateRow params rest)
      _ -> row

fieldsOf :: Type.Row -> Maybe [Type]
fieldsOf = fmap (map snd . sortOn fst) . go
  where
    go row = case row of
      Type.RNil -> Just []
      Type.RExt l t rest -> ((l, t) :) <$> go rest
      Type.RV _ -> Nothing

arrows :: Type -> ([Type], Type)
arrows (TFn a b) = let (args, result) = arrows b in (a : args, result)
arrows t = ([], t)

applied :: Type -> (Type, [Type])
applied = go []
  where
    go args (TAp f a) = go (a : args) f
    go args t = (t, args)
