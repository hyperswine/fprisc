-- Intent: name the places where a run can stop itself, for the report of a
-- bound.
--
-- A bound is for a run that returns. One that stops at a failed check, an
-- index out of range or `error` has left the function, and what the panic path
-- costs is no part of its equation (docs/2026-12-12-WCET-TARGET-MANIFEST-INTENT.md,
-- D5). So the report says so, and names the sites. They are read from the
-- program as it was written: a check the compiler inserts stands under the
-- function whose precondition it tests.
module Resource.Traps (Traps, traps, sitesFrom, obligationsFrom) where

import Core.Reachability (reachableFrom)
import Core.Syntax (Name)
import qualified Data.Map.Lazy as M
import qualified Data.Set as S
import Frontend.Syntax (SGuard (..), STop (..))
import Frontend.Traverse (sFree)
import Precond (PreNote (..), PreStatus (..), preNote)
import Resource.SmallInt (Operation (..))

data Traps = Traps
  { siteTable :: M.Map Name (S.Set Operation) -- what each function's own body can stop at
  , openTable :: M.Map Name [PreNote]         -- the obligations among them, unproved
  , callTable :: M.Map Name [Name] }

-- | From the precondition notes, the integer divisions inference found open
-- (owner and operator: a note does not know what `/` divides) and the program
-- before any check was inserted.
traps :: [PreNote] -> [(Name, Name)] -> [STop] -> Traps
traps notes divisions program = Traps
  { siteTable = M.fromListWith S.union
      ( [(pnCaller n, site (pnCaller n) (pnCallee n)) | n <- open ++ [i | i <- notes, pnStatus i == IndexTrap]]
          ++ [(f, site f "error") | (f, names) <- M.toList called, "error" `elem` names] )
  , openTable = M.fromListWith (flip (++)) [(pnCaller n, [n]) | n <- open]
  , callTable = called }
  where
    site f o = S.singleton (Operation f o)
    open = [n | n <- notes, pnStatus n `elem` [RuntimeCheck, BuiltinTrap], pnCallee n `notElem` ["(/)", "(%)"]]
      ++ [preNote f ("(" ++ op ++ ")") "divisor != 0" BuiltinTrap | (f, op) <- divisions]
    called = M.fromListWith (++)
      [ (f, sFree body ++ concat [sFree e | g <- guards, e <- case g of GBool e -> [e]; GPat _ e -> [e]])
      | TBind f _ guards body <- program ]

-- | Every site a call of the function can reach.
sitesFrom :: Traps -> Name -> S.Set Operation
sitesFrom t f = S.unions [M.findWithDefault S.empty g (siteTable t) | g <- S.toList (reached t f)]

-- | The unproved preconditions and divisors among them.
obligationsFrom :: Traps -> Name -> [PreNote]
obligationsFrom t f = concat [M.findWithDefault [] g (openTable t) | g <- S.toList (reached t f)]

-- Helpers

reached :: Traps -> Name -> S.Set Name
reached t f = reachableFrom (\n -> M.findWithDefault [] n (callTable t)) S.empty [f]
