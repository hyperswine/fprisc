{-# LANGUAGE LambdaCase #-}
-- Use-site linearity (Jack, 8 Dec 2026, D1 (b)).
--
-- `T 1 args` in a type position names the LINEAR form of T; `T args` the
-- persistent form.  A module may declare both under one name:
--
--     Map k v = Type (...).          -- persistent
--     Map k v = Type 1 (...).        -- linear
--
-- Then plain `Map k v` is the persistent type and `Map 1 k v` the linear
-- one: two distinct types (no subtyping; convert with functions).  When a
-- name declares only one form, plain `T` means that form, and `T 1` is
-- allowed exactly when that form is linear (so `Vector 1 a` and
-- `Vector a` are the same type).  `T 1` on a persistent-only type is an
-- error.
--
-- Representation: the parser reads `T 1` as the type name "T 1".  Only a
-- name that declares both forms keeps "T 1" as a real type (its linear
-- declaration is renamed to it); otherwise "T 1" resolves to "T".  Module
-- qualification appends "@hash" ("T 1@h"), so the mark is found before it.
module Frontend.LinearForms (linMark, linearName, unmarkLinear, localForms, resolveForms) where

import Data.List (isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Frontend.Syntax
import Core.Syntax (Name)

linMark :: String
linMark = " 1"

linearName :: Name -> Name
linearName n = n ++ linMark

-- "Map 1" -> Just "Map"; "Map 1@h" -> Just "Map@h"; "M.Map 1" -> Just "M.Map"
unmarkLinear :: Name -> Maybe Name
unmarkLinear n =
  let (a, b) = break (== '@') n
   in if linMark `isSuffixOf` a then Just (take (length a - length linMark) a ++ b) else Nothing

-- the forms each type name declares: (persistent?, linear?)
formsOf :: [STop] -> M.Map Name (Bool, Bool)
formsOf tops =
  M.fromListWith both $
    [(n, if lin then (False, True) else (True, False)) | TType n lin _ _ <- tops]
      ++ [(b, (False, True)) | TAlias a _ <- tops, Just b <- [unmarkLinear a]]
  where both (a, b) (c, d) = (a || c, b || d)

-- One module, before qualification: rename the linear declaration of a
-- name that declares both forms to "T 1", and resolve every `T 1` that
-- names a type of this module.  A `T 1` naming another module's type (or
-- the prelude's) is left for resolveForms.
localForms :: [STop] -> Either String [STop]
localForms tops = mapM top tops
  where
    forms = formsOf tops
    dual n = M.lookup n forms == Just (True, True)
    top = \case
      TType n True ps cs | dual n -> TType (linearName n) True ps <$> mapM con cs
      TType n lin ps cs -> TType n lin ps <$> mapM con cs
      t -> mapTopTys (resolveWith (M.keysSet forms) local) t
    con (c, ts) = (,) c <$> mapM (resolveWith (M.keysSet forms) local) ts
    -- `T 1 = Target.`: the linear form is an alias, which qualification resolves
    aliased = S.fromList [a | TAlias a _ <- tops]
    local m = do
      b <- unmarkLinear m
      if S.member m aliased then Nothing else Just ()
      fs <- M.lookup b forms
      pure (b, fs)

-- After qualification: every remaining `T 1` in tops, against the type
-- declarations of the whole program ctx and the units' exported linear
-- aliases (`Map 1 = MapLin.` in a unit: "Map 1@h" -> "MapLin").
resolveForms :: M.Map Name Name -> [STop] -> [STop] -> Either String [STop]
resolveForms aliases ctx tops = mapM (mapTopTys (resolveWith declared global)) tops
  where
    forms = M.union (formsOf ctx) (M.fromList [(b, (True, True)) | a <- M.keys aliases, Just b <- [unmarkLinear a]])
    declared = M.keysSet forms
    persistent = S.fromList [n | TType n False _ _ <- ctx]
    -- D1 (b) for an aliased linear form: where T declares no persistent
    -- form, plain T is the alias too (the prelude's `Vector 1 = VectorLin.`
    -- makes `Vector a` the linear vector)
    plain = M.fromList [(b, t) | (a, t) <- M.toList aliases, Just b <- [unmarkLinear a], S.notMember b persistent]
    global m
      | Just t <- M.lookup m aliases = Just (t, (False, True))
      | Just t <- M.lookup m plain = Just (t, (False, True))
      | S.member m declared = Nothing -- a dual name's linear form
      | otherwise = do
          b <- unmarkLinear m
          -- a name with no Type declaration (a builtin like Int, a refined
          -- alias, a struct) has no linear form either
          pure (b, M.findWithDefault (True, False) b forms)

-- resolve one name: Nothing from the lookup leaves it as written
resolveWith :: S.Set Name -> (Name -> Maybe (Name, (Bool, Bool))) -> Ty -> Either String Ty
resolveWith declared look = go
  where
    go = \case
      TCon m ts -> do
        ts' <- mapM go ts
        case look m of
          Just (_, (True, True)) -> pure (TCon m ts')
          Just (b, (False, True)) -> pure (TCon b ts')
          Just (b, _) ->
            let name = shown b
                 repair | b `S.member` declared = "Use `" ++ name ++ "` here, or declare a linear form with `Type 1`."
                       | otherwise = "Use `" ++ name ++ "` here if you meant the plain type."
             in Left ("`" ++ name ++ " 1` asks for the linear form of `" ++ name ++ "`. I can't find that form. "
                      ++ repair)
          Nothing -> pure (TCon m ts')
      TTup ts -> TTup <$> mapM go ts
      TArrT a b -> TArrT <$> go a <*> go b
      TVApp n ts -> TVApp n <$> mapM go ts
      TRecT fs tl -> (\fs' -> TRecT fs' tl) <$> mapM (\(f, t) -> (,) f <$> go t) fs
      t -> pure t
    shown = takeWhile (/= '@')

mapTopTys :: (Ty -> Either String Ty) -> STop -> Either String STop
mapTopTys f = \case
  TType n lin ps cs -> TType n lin ps <$> mapM (\(c, ts) -> (,) c <$> mapM f ts) cs
  TShape n fs -> TShape n <$> mapM (\(x, t) -> (,) x <$> f t) fs
  TSig n (as, r) pres -> (\as' r' -> TSig n (as', r') pres) <$> mapM f as <*> f r
  TSigDef n fs -> TSigDef n <$> mapM (\(x, mt) -> (,) x <$> traverse f mt) fs
  TRefine n v t p -> (\t' -> TRefine n v t' p) <$> f t
  TCoeffect n t -> TCoeffect n <$> f t
  TEffect n ops -> TEffect n <$> mapM (\(x, t) -> (,) x <$> f t) ops
  t -> pure t

