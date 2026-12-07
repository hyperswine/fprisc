module KernelFixtures (callbacksFor) where

import Core.LoweringPlan (Key(KFact), ownershipExpression)
import Core.Opt.Vector (Callbacks, checkedCallbacks)
import Core.Syntax (Prog)
import qualified Data.Map.Lazy as M
import qualified Data.Set as S

-- Tests specify source templates concisely and give the planner their
-- corresponding scoped bodies, as the native preparation step does.
callbacksFor :: Prog -> Callbacks
callbacksFor prog = checkedCallbacks prog (M.map scoped prog)
  where
    scoped (params, expr) = Right (map KFact params, ownershipExpression (S.fromList params) expr)
