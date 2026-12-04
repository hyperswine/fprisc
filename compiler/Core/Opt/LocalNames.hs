{-# LANGUAGE LambdaCase #-}
-- Unique local names for the erased passes that follow region placement.
-- Checked bodies arrive with every known call already resolved
-- (Core.Typed.Resolve); what the erased pipeline still needs is that no local
-- of one definition can be mistaken for a global or for another definition's
-- local, and that the private helpers the bodies name come along.
module Core.Opt.LocalNames (localNames) where

import Core.Syntax (Core(..), Name, Prog, freeVars)
import Core.Opt.ProductParameters
import qualified Data.Map.Strict as M
import qualified Data.Set as S

-- | importedCode: checked private bodies that stay at home but are read
-- through for the helpers they name. external: everything visible from
-- other units; only its "$specaux." helpers are ever copied.
localNames :: ProductParameters -> S.Set Name -> String -> Prog -> Prog -> (Prog,ProductParameters)
localNames products importedCode namespace external input =
  (includeAux renamed,renameProductParameters (M.intersectionWith (\(ps,_) (qs,_)->(ps,qs)) input renamed) products)
  where
    renamed = M.mapWithKey localize input
    localize n (ps,b) =
      let local x = "$spec.local." ++ namespace ++ "." ++ n ++ "." ++ x
          qs = map local ps
      in (qs, alpha (M.fromList (zip ps qs)) local b)
    aux = M.filterWithKey (\n _ -> take 9 n == "$specaux.") external
    references ps b = S.fromList (freeVars b) S.\\ S.fromList ps
    -- Only private imported helpers referenced by emitted bodies are copied.
    -- Ordinary imported globals still link against their cached home units.
    includeAux p = let missing = S.unions [references ps b | (ps,b) <- M.elems p] S.\\ M.keysSet p
                       reach seen pending
                         | S.null pending=seen
                         | otherwise=let more=S.unions [references ps b | name<-S.toList pending,
                                                name `S.member` importedCode || name `M.member` aux,
                                                Just (ps,b)<-[M.lookup name external]] S.\\ M.keysSet p
                                     in reach (seen<>pending) (more S.\\ (seen<>pending))
                       extra = M.restrictKeys aux (reach S.empty missing)
                   in if M.null extra then p else includeAux (M.union p extra)

alpha :: M.Map Name Name -> (Name -> Name) -> Core -> Core
alpha m fresh = \case
  CVar n -> CVar (M.findWithDefault n n m)
  CApp f a -> CApp (alpha m fresh f) (alpha m fresh a)
  CLet n a b -> CLet (fresh n) (alpha m fresh a) (alpha (M.insert n (fresh n) m) fresh b)
  CLam ps b -> CLam (map fresh ps) (alpha (M.union (M.fromList [(p,fresh p) | p <- ps]) m) fresh b)
  CIf c t f -> CIf (alpha m fresh c) (alpha m fresh t) (alpha m fresh f)
  CMk t v xs -> CMk t v (map (alpha m fresh) xs)
  CTagEq t v x -> CTagEq t v (alpha m fresh x)
  CProj i x -> CProj i (alpha m fresh x)
  e -> e
