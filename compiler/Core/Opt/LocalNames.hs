{-# LANGUAGE LambdaCase #-}
-- Unique local names for the erased passes that follow region placement.
-- Checked bodies arrive with every known call already resolved
-- (Core.Typed.Resolve); what the erased pipeline still needs is that no local
-- of one definition can be mistaken for a global or for another definition's
-- local, and that the private helpers the bodies name come along.
module Core.Opt.LocalNames (localNames, localizeProgram, includeAux, alpha) where

import Core.Reachability (reachableFrom)
import Core.Syntax (Core(..), Name, Prog, programReferences, definitionReferences, traverseCoreChildren)
import Data.Functor.Identity (Identity(..))
import Data.List (isPrefixOf)
import Core.Opt.ProductParameters
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- | importedCode: checked private bodies that stay at home but are read
-- through for the helpers they name. external: everything visible from
-- other units; only its "$specaux." helpers are ever copied.
localNames :: ProductParameters -> S.Set Name -> String -> Prog -> Prog -> (Prog,ProductParameters)
localNames products importedCode namespace external input =
  (includeAux importedCode external renamed,renameProductParameters (M.intersectionWith (\(ps,_) (qs,_)->(ps,qs)) input renamed) products)
  where
    renamed = localizeProgram namespace input

localizeProgram :: String -> Prog -> Prog
localizeProgram namespace = M.mapWithKey localize
  where
    localize n (ps,b) =
      let local x = "$spec.local." ++ namespace ++ "." ++ n ++ "." ++ x
          qs = map local ps
      in (qs, alpha (M.fromList (zip ps qs)) local b)

-- Follow imported templates to discover their auxiliary dependencies, but
-- emit only the auxiliaries. Local definitions take precedence at each edge.
includeAux :: S.Set Name -> Prog -> Prog -> Prog
includeAux importedCode external input = M.union input (M.restrictKeys aux reached)
  where
    aux = M.filterWithKey (\name _ -> "$specaux." `isPrefixOf` name) external
    templates = M.restrictKeys external importedCode `M.union` aux
    reached = reachableFrom deps (M.keysSet input) (S.toList (programReferences input))
    deps name = maybe [] (S.toList . definitionReferences) (M.lookup name templates)

alpha :: M.Map Name Name -> (Name -> Name) -> Core -> Core
alpha m fresh = \case
  CVar n -> CVar (M.findWithDefault n n m)
  CLet n a b -> CLet (fresh n) (alpha m fresh a) (alpha (M.insert n (fresh n) m) fresh b)
  CLam ps b -> CLam (map fresh ps) (alpha (M.union (M.fromList [(p,fresh p) | p <- ps]) m) fresh b)
  e -> runIdentity (traverseCoreChildren (\_ -> Identity . alpha m fresh) e)
