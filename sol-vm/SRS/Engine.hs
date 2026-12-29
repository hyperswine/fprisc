-- Intent: the one driver behind every SRS command. 'initialState' normalizes
-- the start term, 'successors' lists every enabled transition in source order
-- and 'observe' answers a predicate. Each state they return is in normal form,
-- and the last two expect one: they look again only at what a rule built.
-- tests/SRSDifferential.hs compares this file with an engine written
-- separately from the guide, so a shortcut taken here has a check there.
module SRS.Engine where

import Control.Monad.IO.Class (liftIO)
import Control.Monad (foldM, guard, when, forM)
import Control.Monad.Except
import Control.Monad.State.Strict
import qualified Data.Map.Strict as M
import qualified Data.Set as S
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

-- A cheap index, never a verdict: compare the symbol and arity of the root
-- and of its direct children. A rule that fails here cannot match, so the
-- engine skips the call. Variables, deeper structure and repeated variables
-- are left to the engine's own matcher.
plausible :: Rule -> Term -> Bool
plausible r = shape (2 :: Int) (lhs r)
  where
    shape _ (Var _) _ = True
    shape depth (Node a ps) (Node b ts) =
      a == b && length ps == length ts && (depth <= 1 || and (zipWith (shape (depth-1)) ps ts))
    shape _ _ _ = False

attempt :: Engine -> Rule -> Term -> IO (Maybe Term)
attempt eng r t
  | plausible r t = apply eng r t
  | otherwise = pure Nothing

-- An expansion can duplicate a very large subtree. Count visited nodes as
-- well as successful reductions. Never treat a depleted budget as a leaf.
normal :: Engine -> Term -> Action Term
normal eng = normalize eng Nothing

-- Normalize an instance of a template whose variables stand for terms that
-- are already in normal form. Equations look only at the subterm they match,
-- never at its surroundings, so a normal part stays normal wherever a rule
-- puts it. The cost is the size of the template, not of the instance.
normalAround :: Engine -> Term -> Term -> Action Term
normalAround eng template = normalize eng (Just template)

normalize :: Engine -> Maybe Term -> Term -> Action Term
normalize eng shape initial = evalStateT whole (reductions lim,work lim)
  where
    whole = case shape of
      Nothing -> go initial
      Just template -> fst <$> rebuilt S.empty template initial
    lim = limits eng
    visit :: StateT (Int,Int) Action ()
    visit = do
      (budget,left) <- get
      when (left <= 0) (throwError (Inconclusive "normalization work limit"))
      put (budget,left-1)
    -- Charge the full node count of a duplicated subtree so nonlinear rules
    -- (e.g. dup X = pair X X) cannot build an exponential DAG under the budget.
    chargeTree :: Term -> StateT (Int,Int) Action ()
    chargeTree (Var _) = visit
    chargeTree (Node _ xs) = visit >> mapM_ chargeTree xs
    go :: Term -> StateT (Int,Int) Action Term
    go (Var v) = throwError (Invalid ("non-ground term: " ++ v))
    go (Node n xs) = do
      visit
      t <- Node n <$> mapM go xs
      reduce t Nothing (equations (model eng))
    -- The children of a redex are normal, and so is every part of them.
    -- A variable on the right therefore stands for a normal term: only the
    -- nodes the equation itself builds need another look. Nonlinear copies
    -- still pay for the duplicated subtree's nodes against the work budget.
    -- An equation whose left side is a bare variable binds the redex and is
    -- walked whole.
    rebuilt :: S.Set String -> Term -> Term -> StateT (Int,Int) Action (Term, S.Set String)
    rebuilt seen (Var _) value@(Node _ []) = visit >> pure (value, seen) -- a copy of a leaf costs no more
    rebuilt seen (Var v) value
      | S.member v seen = chargeTree value >> pure (value, seen)
      | otherwise = visit >> pure (value, S.insert v seen)
    rebuilt seen (Node _ ps) (Node n xs) | length ps == length xs = do
      visit
      (ys, seen') <- foldM (\(acc, s) (p, x) -> do (y, s') <- rebuilt s p x; pure (y:acc, s')) ([], seen) (zip ps xs)
      t <- reduce (Node n (reverse ys)) Nothing (equations (model eng))
      pure (t, seen')
    rebuilt seen _ value = (,) <$> go value <*> pure seen
    reduce t Nothing [] = pure t
    reduce _ (Just (r,value)) [] = do
      (budget,left) <- get
      when (budget <= 0) (throwError (Inconclusive (site r ++ ": equation reduction limit")))
      put (budget-1,left)
      case lhs r of
        Var _ -> go value
        _ -> fst <$> rebuilt S.empty (rhs r) value
    reduce t found (r:rs) = do
      hit <- liftIO (attempt eng r t)
      case (found,hit) of
        (_,Nothing) -> reduce t found rs
        (Nothing,Just x) -> reduce t (Just (r,x)) rs
        (Just (other,_),Just _) -> throwError (Invalid (site r ++ ": ambiguous equation, also matched " ++ site other))

initialState :: Engine -> Action Term
initialState eng = normal eng (start (model eng))

-- Keep each edge, even when multiple rules produce the same destination.
-- The state is normal, so every part a rule bound is normal too: a step costs
-- what its rule writes, however large the state around it is.
successors :: Engine -> Term -> Action [(Rule,Term)]
successors eng t = fmap concat $ forM (transitions (model eng)) $ \r -> do
  result <- liftIO (attempt eng r t)
  case result of
    Nothing -> pure []
    Just u -> do next <- normalAround eng (rhs r) u; pure [(r,next)]

-- Only the appended name and the sequence around it are new.
observe :: Engine -> Term -> String -> Action Bool
observe eng state name = do
  result <- normalAround eng (holes whole) whole
  case result of
    Node "true" [] -> pure True
    Node "false" [] -> pure False
    _ -> throwError (Invalid ("observation " ++ name ++ " did not yield a Boolean at " ++ render state))
  where
    whole = observeTerm state name
    holes (Node n fields) = Node n ([Var (show i) | i <- [2 .. length fields]] ++ [atom name])
    holes v = v
