{-# LANGUAGE LambdaCase #-}
-- Intent: Which named records contain themselves (`endlessRecords`), for Infer to refuse.
-- `R = Record { ... }.` declares no type of its own: the name is short for the fields,
-- and Infer.Unify.tyToTypeA writes them out wherever a signature or a constructor names
-- it (docs/2026-12-10-RECORD-NAMES-IN-SIGNATURES.md). A record that holds itself would be
-- written out without end, and the compiler used up its memory on it. A recursive type
-- needs a name that stays, which a constructor gives: `Dir = Type (Dir { ... }).`
module Frontend.RecordNames (Endless (..), endlessRecords) where

import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Core.Syntax (Name)
import Frontend.Syntax

data Endless = Endless
  { endlessName :: Name,
    endlessField :: Name, -- the field that leads back to the record
    endlessThrough :: [Name] -- the other records on the way there, in order
  }

-- In the order of their declaration, and only those that have to change: a record that
-- is written out in full once the ones before it have a constructor is left out.
endlessRecords :: [STop] -> [Endless]
endlessRecords tops = go (M.restrictKeys fieldsOf circular) [n | TShape n _ <- tops, S.member n circular]
  where
    fieldsOf = M.fromList [(n, fs) | TShape n fs <- tops]
    circular = S.fromList $ concat
      [ns | CyclicSCC ns <- stronglyConnComp [(n, n, concatMap (names . snd) fs) | (n, fs) <- M.toList fieldsOf]]

    go _ [] = []
    go left (n : rest) = case wayBack left n of
      Just (field, through) -> Endless n field through : go (M.delete n left) rest
      Nothing -> go left rest

    -- the shortest way, breadth first
    wayBack left n = search S.empty [(m, (field, [])) | (field, m) <- steps n]
      where
        steps m = [(field, k) | (field, t) <- M.findWithDefault [] m left, k <- names t]
        search _ [] = Nothing
        search seen ((m, (field, through)) : queue)
          | m == n = Just (field, reverse through)
          | S.member m seen = search seen queue
          | otherwise = search (S.insert m seen) (queue ++ [(k, (field, m : through)) | (_, k) <- steps m])

    -- The names that tyToTypeA looks up in a type: it writes out every part of it, a
    -- function's parameters and the arguments of a generic type as well. What a declared
    -- type holds is not among them, since that type keeps its name.
    names = \case
      TCon n [] -> [n]
      TCon _ as -> concatMap names as
      TVApp _ as -> concatMap names as
      TTup ts -> concatMap names ts
      TArrT a b -> names a ++ names b
      TRecT fs _ -> concatMap (names . snd) fs
      _ -> []
