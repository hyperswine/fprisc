{-# LANGUAGE FlexibleContexts #-}
-- Representation requirements belong to occurrences, including nested
-- requirements on the same value. Paths use Core's operand evaluation order.
module Core.Opt.Representation (Requirements, separateRequirements, applyRequirements) where

import Control.Monad.State.Strict
import Core.Syntax
import qualified Data.IntMap.Strict as IM
import Representation.Contract (Rep)

-- Only paths leading to a requirement have entries. The evidence holds no
-- Core values, and unchanged operands can be shared with the ordinary body.
data Requirements = Requirements [Rep] (IM.IntMap Requirements)

separateRequirements :: Core -> (Core, Maybe Requirements)
separateRequirements = gather []
  where
    gather pending (CRequireRep rep value) = gather (rep:pending) value
    gather pending expr =
      let visit _ child = state $ \(index,paths) ->
            case gather [] child of
              (plain,Nothing) -> (plain,(index+1,paths))
              (plain,Just req) -> (plain,(index+1,IM.insert index req paths))
          (plain,(_,paths)) = runState (traverseCoreChildren visit expr) (0,IM.empty)
      in if IM.null paths
         then (expr, if null pending then Nothing else Just (Requirements (reverse pending) IM.empty))
         else (plain, Just (Requirements (reverse pending) paths))

applyRequirements :: (Rep -> Bool) -> Requirements -> Core -> Core
applyRequirements keep (Requirements here paths) expr =
  foldr CRequireRep body (filter keep here)
  where
    body | IM.null paths = expr
         | otherwise = evalState (traverseCoreChildren visit expr) 0
    visit _ child = state $ \index ->
      (maybe child (\req -> applyRequirements keep req child) (IM.lookup index paths), index+1)
