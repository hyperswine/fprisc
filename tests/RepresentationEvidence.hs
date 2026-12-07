module RepresentationEvidence (solvedValues) where

import Core.Syntax
import Data.Functor.Const (Const(..))
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Representation.Types

-- Inspect only occurrences reachable from the solved body. A missing fact
-- is a test failure even if another occurrence has the same operation.
solvedValues :: Prog -> UnitFacts -> Name -> [(Core, Kind)]
solvedValues program facts name = walk (snd (program M.! name))
  where
    walk expr = case expr of
      CRepOccurrence _ operation ->
        let fact = fromMaybe (error "missing reachable occurrence") (occurrenceFact (expressionFacts facts) expr)
        in (operation, valueKind fact) : children operation
      _ -> children expr
    children = getConst . traverseCoreChildren (const (Const . walk))
