module SRS.Engine where

import Control.Monad.IO.Class (liftIO)
import Control.Monad (foldM, guard, when, forM)
import Control.Monad.Except
import Control.Monad.State.Strict
import qualified Data.Map.Strict as M
import SRS.Syntax

data Problem = Invalid String | Inconclusive String deriving (Eq,Show)
type Action = ExceptT Problem IO
type Apply = Rule -> Term -> IO (Maybe Term)
data Limits = Limits { reductions :: Int, work :: Int, states :: Int, steps :: Int, timeoutMs :: Int }
  deriving Show
defaults :: Limits
defaults = Limits 10000 200000 10000 1000 10000

data Engine = Engine { model :: Model, apply :: Apply, limits :: Limits }

-- One-way matching against ground data, with no mutation across attempts.
reference :: Apply
reference r ground = pure $ do
  env <- match M.empty (lhs r) ground
  pure (instantiate env (rhs r))
  where
    match env (Var v) value = case M.lookup v env of
      Nothing -> Just (M.insert v value env)
      Just prior -> env <$ guard (prior == value)
    match env (Node a ps) (Node b ts)
      | a == b && length ps == length ts = foldM (\m (p,t) -> match m p t) env (zip ps ts)
    match _ _ _ = Nothing
    instantiate env (Var v) = env M.! v
    instantiate env (Node n xs) = Node n (map (instantiate env) xs)

-- An expansion can duplicate a very large subtree. Count visited nodes as
-- well as successful reductions. Never treat a depleted budget as a leaf.
normal :: Engine -> Term -> Action Term
normal eng initial = evalStateT (go initial) (reductions lim,work lim)
  where
    lim = limits eng
    go :: Term -> StateT (Int,Int) Action Term
    go (Var v) = throwError (Invalid ("non-ground term: " ++ v))
    go (Node n xs) = do
      (budget,left) <- get
      when (left <= 0) (throwError (Inconclusive "normalization work limit"))
      put (budget,left-1)
      t <- Node n <$> mapM go xs
      reduce t Nothing (equations (model eng))
    reduce t Nothing [] = pure t
    reduce _ (Just (r,value)) [] = do
      (budget,left) <- get
      when (budget <= 0) (throwError (Inconclusive (site r ++ ": equation reduction limit")))
      put (budget-1,left)
      go value
    reduce t found (r:rs) = do
      hit <- liftIO (apply eng r t)
      case (found,hit) of
        (_,Nothing) -> reduce t found rs
        (Nothing,Just x) -> reduce t (Just (r,x)) rs
        (Just (other,_),Just _) -> throwError (Invalid (site r ++ ": ambiguous equation, also matched " ++ site other))

initialState :: Engine -> Action Term
initialState eng = normal eng (start (model eng))

-- Keep each edge, even when multiple rules produce the same destination.
successors :: Engine -> Term -> Action [(Rule,Term)]
successors eng t = fmap concat $ forM (transitions (model eng)) $ \r -> do
  result <- liftIO (apply eng r t)
  case result of
    Nothing -> pure []
    Just u -> do next <- normal eng u; pure [(r,next)]

observe :: Engine -> Term -> String -> Action Bool
observe eng state name = do
  result <- normal eng (observeTerm state name)
  case result of
    Node "true" [] -> pure True
    Node "false" [] -> pure False
    _ -> throwError (Invalid ("observation " ++ name ++ " did not yield a Boolean at " ++ render state))
