-- Checked pattern decisions shared by closure conversion, native emission
-- and the named projection consumed by ownership and resource analysis.
module Core.Typed.Pattern (Target(..), multipleTests, match, matchCase, Binding(..), Temporary(..), bindPattern, Arms(..), caseArms, functionArms) where

import Core.Typed.Syntax
import Control.Monad (unless)
import qualified Core.VectorRead as Read

data Target m e = Target
  { bind :: Binder -> e -> e -> e,
    integer :: e -> Integer -> e,
    string :: e -> String -> e,
    branch :: e -> e -> e -> e,
    tag :: Int -> Int -> e -> e,
    project :: Int -> e -> e,
    loadI64 :: e -> e,
    recordBinding :: Pattern -> String -> Binder -> e -> m e -> m e,
    constructor :: String -> m (Int,Int,Int),
    rawFields :: String -> [Int],
    badArity :: m ()
  }

multipleTests :: [Pattern] -> [Guard] -> Bool
multipleTests ps guards = sum (map tests ps) + length guards > 1
  where
    tests p = case patNode p of
      IntegerPattern _ -> 1
      StringPattern _ -> 1
      ConstructorPattern _ fields -> 1 + sum (map tests fields)
      TuplePattern fields -> 1 + sum (map tests fields)
      _ -> 0

match :: Monad m => Target m e -> e -> Pattern -> e -> e -> m e
match t = lower t (\_ _ -> False)

-- A previous constructor covers its variant only when every field pattern
-- accepts every value. Guards can cause an otherwise covered arm to fail.
matchCase :: Monad m => Target m e -> (Int -> [String]) -> Bool ->
  [([Pattern],[Guard],a)] -> e -> Pattern -> e -> e -> m e
matchCase t family lastAfterEarlier alts = lower t covered
  where
    covered name tid = lastAfterEarlier && all (\(_,gs,_) -> null gs) alts
      && all (\sibling -> sibling == name || sibling `elem` previous) (family tid)
    previous = [name | ([p],_,_) <- alts, ConstructorPattern name fs <- [patNode p],
                       all acceptsField fs]
    acceptsField p = case patNode p of
      Bind _ -> True
      Wildcard -> True
      RecordPattern _ -> True
      _ -> False

lower :: Monad m => Target m e -> (String -> Int -> Bool) -> e -> Pattern -> e -> e -> m e
lower t covered scrut p success failure = case patNode p of
  Wildcard -> pure success
  Bind b -> pure (bind t b scrut success)
  IntegerPattern n -> test (integer t scrut n)
  StringPattern s -> test (string t scrut s)
  ConstructorPattern name fs -> do
    (tid,variant,arity) <- constructor t name
    unless (arity == length fs) (badArity t)
    inside <- fields (rawFields t name) fs
    pure (if covered name tid then inside else tagged tid variant inside)
  TuplePattern fs -> do
    (tid,variant,_) <- constructor t ("Tup" ++ show (length fs))
    tagged tid variant <$> fields [] fs
  RecordPattern fs -> foldr (\(name,b) -> recordBinding t p name b scrut) (pure success) fs
  where
    test condition = pure (branch t condition success failure)
    tagged tid variant inside = branch t (tag t tid variant scrut) inside failure
    fields raw ps = foldr field (pure success) (zip [0..] ps)
      where
        field (i,child) rest = do
          next <- rest
          let value = project t i scrut
          match t (if i `elem` raw then loadI64 t value else value) child next failure

data Temporary = SavedHandle | PatternValue

data Binding m e = Binding
  { emit :: Expr -> m e,
    temporary :: Temporary -> e -> (e -> m e) -> m e,
    reader :: String -> m ([e] -> e),
    badReadArity :: m (),
    matchValue :: e -> Pattern -> e -> e -> m e
  }

-- Snapshot the incoming handle before either pattern binder can shadow it.
-- Even a wildcard must evaluate the read and its bounds check.
bindPattern :: Monad m => Binding m e -> Pattern -> Expr -> m e -> e -> m e
bindPattern t p rhs continuation failure = case (exprNode rhs, patNode p) of
  (VectorReadPair op indices handle, TuplePattern [valuePat,handlePat]) -> do
    unless (length indices == Read.indexArity op) (badReadArity t)
    call <- reader t (Read.peekNameAs (Read.elementOf (exprType handle)) op)
    args <- traverse (emit t) indices
    original <- emit t handle
    temporary t SavedHandle original $ \saved ->
      temporary t PatternValue (call (args ++ [saved])) $ \value -> do
        next <- continuation
        afterHandle <- matchValue t saved handlePat next failure
        matchValue t value valuePat afterHandle failure
  _ -> do
    original <- emit t rhs
    temporary t PatternValue original $ \value -> do
      next <- continuation
      matchValue t value p next failure

-- A named projection can introduce a join here. Direct native entry plans
-- require closure conversion to have introduced it already.
data Arms m e a = Arms
  { trivialFallback :: e -> Bool,
    withJoin :: e -> (e -> m e) -> m e,
    guardedBody :: [Pattern] -> [Guard] -> a -> e -> m e,
    wrongArity :: m e
  }

caseArms :: Monad m => Arms m e a -> (Bool -> Pattern -> e -> e -> m e)
  -> Bool -> e -> [([Pattern],[Guard],a)] -> m e
caseArms t lowerPattern = lowerArms t clause
  where
    clause [p] = Just (\lastAfterEarlier -> lowerPattern lastAfterEarlier p)
    clause _ = Nothing

functionArms :: Monad m => Arms m e a -> (e -> Pattern -> e -> e -> m e)
  -> [e] -> Bool -> e -> [([Pattern],[Guard],a)] -> m e
functionArms t lowerPattern args = lowerArms t clause
  where
    clause ps = Just $ \_ ok failure ->
      foldr (\(x,p) rest -> rest >>= \b -> lowerPattern x p b failure)
        (pure ok) (zip args ps)

lowerArms :: Monad m => Arms m e a
  -> ([Pattern] -> Maybe (Bool -> e -> e -> m e))
  -> Bool -> e -> [([Pattern],[Guard],a)] -> m e
lowerArms t clause makeJoins bottom = loop True
  where
    loop _ [] = pure bottom
    loop first ((ps,gs,body):rest) = case clause ps of
      Nothing -> wrongArity t
      Just lowerPatterns -> do
        next <- loop False rest
        let build failure = do
              ok <- guardedBody t ps gs body failure
              lowerPatterns (null rest && not first) ok failure
        if makeJoins && multipleTests ps gs && not (trivialFallback t next)
          then withJoin t next build
          else build next
