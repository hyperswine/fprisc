{-# LANGUAGE LambdaCase #-}

-- Infer.Pretty — zonking, type pretty-printing, canonical type keys, and float-field checks.
module Infer.Pretty
  ( zonk,
    zonkR,
    prettyT, renderType,
    canonicalType,
    canonicalTypeWith,
    prettyAsWritten,
    prettyTogether,
    prettyRow,
    constructorsByType,
    floatOutsideRawField,
    holdsFunction,
  )
where

import Control.Monad.State.Strict (State, evalState, get, gets, put)
import qualified Data.IntMap.Strict as IM
import Data.List (intercalate, nub, sortOn)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Core.Syntax (Name)
import Type.Syntax
import Infer.State

-- ---- zonking (chase solutions) ----------------------------------------------

zonk :: Type -> I Type
zonk = \case
  TV v -> do
    sub <- gets iSub
    case IM.lookup v sub of
      Just t -> zonk t
      Nothing -> pure (TV v)
  TAp a b -> TAp <$> zonk a <*> zonk b
  TFn a b -> TFn <$> zonk a <*> zonk b
  TRec r -> TRec <$> zonkR r
  TTupT ts -> TTupT <$> mapM zonk ts
  TLayout t -> TLayout <$> zonk t
  t -> pure t

zonkR :: Row -> I Row
zonkR = \case
  RV v -> do
    sub <- gets iRSub
    case IM.lookup v sub of
      Just r -> zonkR r
      Nothing -> pure (RV v)
  RExt l t r -> RExt l <$> zonk t <*> zonkR r
  RNil -> pure RNil


-- ---- pretty printing --------------------------------------------------------

prettyT :: Type -> I String
prettyT t0 = renderType <$> zonk t0

-- Builtin schemes have no pending substitutions.
renderType :: Type -> String
renderType = go 0
  where
    go :: Int -> Type -> String
    go p = \case
      TV v -> tvName v
      TC n -> n
      TAp a b -> paren (p > 9) (go 9 a ++ " " ++ go 10 b)
      TFn a b -> paren (p > 0) (go 1 a ++ " -> " ++ go 0 b)
      TTupT ts -> "(" ++ intercalate ", " (map (go 0) ts) ++ ")"
      TLayout t -> "<layout " ++ go 0 t ++ ">"
      TRec r -> "{" ++ rowStr r ++ "}"
    rowStr = \case
      RNil -> ""
      RV v -> tvName v
      RExt l t r -> l ++ " : " ++ go 0 t ++ next r
    next = \case
      RNil -> ""
      RV v -> " | " ++ tvName v
      r@RExt {} -> ", " ++ rowStr r
    paren True s = "(" ++ s ++ ")"
    paren False s = s
    tvName v = let l = ['a' ..] !! (v `mod` 26) in l : (if v >= 26 then show (v `div` 26) else "")

-- Interface identity must not depend on fresh solver IDs or record order.
-- Type and row variables have separate namespaces, preserving repeated uses.
canonicalType :: Type -> String
canonicalType = canonicalTypeWith id

canonicalTypeWith :: (Name -> Name) -> Type -> String
canonicalTypeWith nameOf t = evalState (go t) (IM.empty, IM.empty)
  where
    var :: Bool -> Int -> State (IM.IntMap Int, IM.IntMap Int) String
    var row v = do
      (ts, rs) <- get
      let m = if row then rs else ts
          k = IM.findWithDefault (IM.size m) v m
          m' = IM.insert v k m
      put (if row then (ts, m') else (m', rs))
      pure ((if row then "r" else "t") ++ show k)
    go :: Type -> State (IM.IntMap Int, IM.IntMap Int) String
    go = \case
      TV v -> var False v
      TC n -> pure (show (nameOf n))
      TAp a b -> binary "app" a b
      TFn a b -> binary "fn" a b
      TTupT xs -> do ys <- mapM go xs; pure ("tuple(" ++ intercalate "," ys ++ ")")
      TLayout x -> (\s -> "layout("++s++")") <$> go x
      TRec r -> do
        let (fields, tailVar) = flatten r
        fs <- mapM (\(n, x) -> do y <- go x; pure (show n ++ ":" ++ y)) (sortOn fst fields)
        tailS <- maybe (pure "closed") (var True) tailVar
        pure ("record(" ++ intercalate "," fs ++ "|" ++ tailS ++ ")")
    binary k a b = do x <- go a; y <- go b; pure (k ++ "(" ++ x ++ "," ++ y ++ ")")
    flatten = \case
      RNil -> ([], Nothing)
      RV v -> ([], Just v)
      RExt n x r -> let (fs, end) = flatten r in ((n, x) : fs, end)

-- A type as a SIGNATURE is written: variables named a, b, c in order of
-- appearance rather than by their internal numbers, so that a message
-- about a declared type shows the reader what they wrote (`a -> a`) and
-- not the solver's bookkeeping (`e35 -> e35`).
prettyAsWritten :: Type -> I String
prettyAsWritten t0 = concat <$> prettyTogether [t0]

-- Several types of one message, with one naming: a variable they share has
-- the same letter in each.
prettyTogether :: [Type] -> I [String]
prettyTogether ts0 = do
  ts <- mapM zonk ts0
  let names = IM.fromList (zip (nub (concatMap order ts)) [TC [c] | c <- ['a' .. 'z']])
      sub = \case
        TV v -> fromMaybe (TV v) (IM.lookup v names)
        TAp a b -> TAp (sub a) (sub b)
        TFn a b -> TFn (sub a) (sub b)
        TTupT ts -> TTupT (map sub ts)
        TLayout t -> TLayout (sub t)
        TRec r -> TRec (subR r)
        o -> o
      subR = \case
        RExt l ty r -> RExt l (sub ty) (subR r)
        o -> o
  pure (map (go . sub) ts)
  where
    order = \case
      TV v -> [v]
      TAp a b -> order a ++ order b
      TFn a b -> order a ++ order b
      TTupT ts -> concatMap order ts
      TLayout t -> order t
      TRec r -> orderR r
      _ -> []
    orderR = \case
      RExt _ ty r -> order ty ++ orderR r
      _ -> []
    -- the same shape prettyT prints, on an already-zonked type
    go = goP (0 :: Int)
    goP p = \case
      TV v -> "t" ++ show v
      TC n -> n
      TAp a b -> par (p > 9) (goP 9 a ++ " " ++ goP 10 b)
      TFn a b -> par (p > 0) (goP 1 a ++ " -> " ++ goP 0 b)
      TTupT ts -> "(" ++ intercalate ", " (map (goP 0) ts) ++ ")"
      TLayout t -> "<layout " ++ goP 0 t ++ ">"
      TRec r -> "{" ++ rowS r ++ "}"
    rowS = \case
      RNil -> ""
      RV v -> "r" ++ show v
      RExt l t r -> l ++ " : " ++ goP 0 t ++ nxt r
    nxt = \case
      RNil -> ""
      RV v -> " | r" ++ show v
      r@RExt {} -> ", " ++ rowS r
    par True s = "(" ++ s ++ ")"
    par False s = s

prettyRow :: Row -> I String
prettyRow r = do
  s <- prettyT (TRec r)
  pure s

-- each nominal type's constructor types (fields -> result), keyed by the
-- type's name: the print guard reads the declared field types through it.
constructorsByType :: M.Map Name Scheme -> M.Map Name [Type]
constructorsByType cons = M.fromListWith (++)
  [ (n, [ty]) | Forall _ _ ty <- M.elems cons, Just n <- [headName (result ty)] ]
  where
    result (TFn _ b) = result b
    result t = t
    headName (TAp f _) = headName f
    headName (TC n) = Just n
    headName _ = Nothing

-- does a value of this type hold a float in a word the runtime cannot tell
-- from a pointer?  A constructor field the definition itself names F64 or
-- F32 sits in the raw-field mask (C6 stage 3a) and renders; a float anywhere
-- else -- inside a List, a tuple, a record, a closure, or a type parameter
-- instantiated at F64 -- does not.  Looks through nominal definitions, each
-- name once.
-- Does this type name a function where `==` would have to compare it?
-- A function is a closure: comparing two answered whether they were the same
-- object, which is false for two functions that do the same thing, so `==`
-- on one is refused (inconsistency audit item 23, decided 30 Dec 2026).
-- It reads the type as written: a function itself, one in a tuple, a record
-- or a list, and one given to a type as an argument (`Option (Int -> Int)`).
-- It does not open a named type to read its own fields. `SortedMap` keeps its
-- ordering function in one, and `Json.Value` holds a SortedMap: refusing
-- those refused `==` on every JSON value (measured the same day, 28 checks).
holdsFunction :: Type -> Bool
holdsFunction = \case
  TFn _ _ -> True
  TAp a b -> holdsFunction a || holdsFunction b
  TTupT ts -> any holdsFunction ts
  TRec r -> row r
  _ -> False
  where
    row = \case
      RExt _ t rest -> holdsFunction t || row rest
      _ -> False

floatOutsideRawField :: M.Map Name [Type] -> Type -> Bool
floatOutsideRawField byType = go S.empty
  where
    go seen t = case t of
      TC "F64" -> True
      TC "F32" -> True
      _ | Just (n, args) <- spine t [], Just ctys <- M.lookup n byType ->
            not (S.member n seen) && any (con (S.insert n seen) args) ctys
      TAp a b -> go seen a || go seen b
      TFn a b -> go seen a || go seen b
      TTupT ts -> any (go seen) ts
      TRec r -> row seen r
      _ -> False
    row seen = \case
      RExt _ t rest -> go seen t || row seen rest
      _ -> False
    con seen args cty =
      let (fields, res) = split cty
          params = case spine res [] of
            Just (_, ps) -> [v | TV v <- ps]
            Nothing -> []
          sub = IM.fromList (zip params args)
          rawDeclared f = f == TC "F64" || f == TC "F32"
      in or [ go seen (subst sub f) | (i, f) <- zip [0 :: Int ..] fields, not (rawDeclared f && i < 64) ]
    split (TFn a b) = let (as, r) = split b in (a : as, r)
    split r = ([], r)
    spine (TAp f a) acc = spine f (a : acc)
    spine (TC n) acc = Just (n, acc)
    spine _ _ = Nothing
    subst sub = \case
      TV v -> IM.findWithDefault (TV v) v sub
      TAp a b -> TAp (subst sub a) (subst sub b)
      TFn a b -> TFn (subst sub a) (subst sub b)
      TTupT ts -> TTupT (map (subst sub) ts)
      TRec r -> TRec (srow sub r)
      x -> x
    srow sub = \case
      RExt l t rest -> RExt l (subst sub t) (srow sub rest)
      x -> x
