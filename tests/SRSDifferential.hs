-- Intent: compare the SRS engine with a second one that shares only its term
-- type. The plain engine below is written from the guide
-- (docs/2026-12-20-SOL-REWRITING-SYSTEM-PROPOSAL.md, "What counts as one
-- step?"). It has no rule index and forgets which parts it knows to be normal,
-- so a shortcut in sol-vm/SRS/Engine.hs that loses a redex, an edge or an
-- ambiguous equation shows up here as a difference. tests/SRS.hs runs two
-- matchers under that one driver, so it sees such a loss only where an answer
-- was worked out by hand.
--
-- 'main' compares both matchers on random models and on every model file in
-- examples/srs and models: normal forms, ordered edges, observations, the
-- numbered graph, a run, a sampled trace, and which kind of failure ends each.
-- A model is a function of its number. A difference prints the model as a file
-- that can be saved and run. SRS_MODELS=N tries N random models.
module Main where

import Control.Monad (forM, forM_, replicateM, unless, when)
import Control.Monad.Except (runExceptT)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import Data.Bits (shiftR)
import qualified Data.IntMap.Strict as IM
import Data.IORef
import Data.List (elemIndex, intercalate, isInfixOf, nub, sort)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Data.Word (Word64)
import System.Directory (listDirectory)
import System.Environment (lookupEnv)
import System.FilePath (takeExtension, (</>))
import System.Timeout (timeout)
import SRS.Bytecode (withVM)
import SRS.Engine
import SRS.Graph
import SRS.Main (simulate)
import SRS.Syntax

-- ---- the plain engine ------------------------------------------------------

-- Why a computation has no answer. 'Endless' is the reduction limit, which
-- both engines must reach on the same reduction, and 'Capped' the limit on
-- states or steps. 'Huge' is the limit on visited nodes: the plain engine
-- visits the most, so where it stops there is nothing to compare, but where
-- it finishes the SRS engine must finish too.
data Stop = Ambiguous | NotBoolean | Endless | Capped | Huge | Other String deriving (Eq, Show)

-- Every way to bind the variables of a pattern: none or one.
bindings :: Term -> Term -> [(String, Term)] -> [[(String, Term)]]
bindings (Var v) t env = case lookup v env of
  Nothing -> [(v, t) : env]
  Just u -> [env | u == t]
bindings (Node f ps) (Node g ts) env
  | f == g && length ps == length ts =
      foldl (\envs (p, t) -> concatMap (bindings p t) envs) [env] (zip ps ts)
bindings _ _ _ = []

fill :: [(String, Term)] -> Term -> Term
fill env (Var v) = fromMaybe (error ("unbound " ++ v)) (lookup v env)
fill env (Node f xs) = Node f (map (fill env) xs)

results :: [Rule] -> Term -> [(Rule, Term)]
results rules t = [(r, fill env (rhs r)) | r <- rules, env <- bindings (lhs r) t []]

-- The normal form and how many equations it took: children first, left to
-- right, then the node itself. A result is normalized again from the start.
normalForm :: Limits -> Model -> Term -> Either Stop (Term, Int)
normalForm lim m t0 = do
  (t, (left, _)) <- runStateT (go t0) (reductions lim, work lim)
  pure (t, reductions lim - left)
  where
    go (Var v) = error ("not ground: " ++ v)
    go (Node f xs) = do
      (_, nodes) <- get
      when (nodes == 0) (lift (Left Huge))
      modify (fmap (subtract 1))
      t <- Node f <$> mapM go xs
      (left, _) <- get
      case results (equations m) t of
        [] -> pure t
        [_] | left == 0 -> lift (Left Endless)
        [(_, u)] -> modify (first (subtract 1)) >> go u
        _ -> lift (Left Ambiguous)

plainSteps :: Limits -> Model -> Term -> Either Stop [(Rule, Term)]
plainSteps lim m t = sequence [(,) r . fst <$> normalForm lim m u | (r, u) <- results (transitions m) t]

plainObserve :: Limits -> Model -> Term -> String -> Either Stop Bool
plainObserve lim m t name = normalForm lim m asked >>= \(answer, _) -> case answer of
  Node "true" [] -> Right True
  Node "false" [] -> Right False
  _ -> Left NotBoolean
  where
    asked = case t of
      Node "$seq" xs -> Node "$seq" (xs ++ [Node name []])
      _ -> Node "$seq" [t, Node name []]

-- States numbered in the order breadth-first search meets them, each with its
-- edges in rule order.
plainGraph :: Limits -> Model -> Either Stop [(Term, [(Int, Int)])]
plainGraph lim m = normalForm lim m (start m) >>= \(root, _) -> go [root] 0 []
  where
    go known i done
      | i == length known = Right (reverse done)
      | otherwise = do
          next <- plainSteps lim m (known !! i)
          let known' = foldl (\ks (_, u) -> if u `elem` ks then ks else ks ++ [u]) known next
              number u = fromMaybe (error "unnumbered") (elemIndex u known')
          when (length known' > states lim) (Left Capped)
          go known' (i + 1) ((known !! i, [(rid r, number u) | (r, u) <- next]) : done)

-- The first enabled edge at every state.
plainRun :: Limits -> Model -> Either Stop Term
plainRun lim m = normalForm lim m (start m) >>= go (steps lim) . fst
  where
    go left t = plainSteps lim m t >>= \next -> case next of
      [] -> Right t
      _ | left == 0 -> Left Capped
      (_, u) : _ -> go (left - 1) u

-- ---- random models ---------------------------------------------------------

type Gen = State Word64

below :: Int -> Gen Int
below n = state $ \s ->
  let s' = s * 6364136223846793005 + 1442695040888963407
   in (fromIntegral ((s' `shiftR` 33) `mod` fromIntegral n), s')

oneOf :: [a] -> Gen a
oneOf xs = (xs !!) <$> below (length xs)

-- A term of bounded depth over the given leaves. Calls of f and g are what the
-- equations of a model rewrite, at any depth and inside each other.
termOver :: [Term] -> Int -> Gen Term
termOver leaves depth = do
  k <- if depth == 0 then pure 0 else below 9
  let sub = termOver leaves (depth - 1)
      call arity = (\xs f -> sequenceTerm (xs ++ [atom f])) <$> replicateM arity sub <*> oneOf ["f", "g"]
  case k of
    3 -> Node "s" <$> replicateM 1 sub
    4 -> Node "$cons" <$> replicateM 2 sub
    5 -> sequenceTerm <$> replicateM 2 sub
    6 -> call 2
    _ | k > 6 -> call 1
      | otherwise -> oneOf leaves

constants :: [Term]
constants = map atom ["a", "b", "z", "$nil"]

-- Put variables in place of some parts. A name used twice where the parts
-- differ is wanted: that pattern must not match the term it came from.
patternOf :: Term -> Gen Term
patternOf (Var v) = pure (Var v)
patternOf (Node f xs) = do
  k <- below 5
  if k < 2 then Var <$> oneOf ["X", "Y"] else Node f <$> mapM patternOf xs

-- A right side moves, drops and copies what its left side bound.
template :: Int -> Term -> Gen Term
template depth left = termOver (constants ++ bound ++ bound) depth
  where
    bound = map Var (nub (variables left))
    variables (Var v) = [v]
    variables (Node _ xs) = concatMap variables xs

randomModel :: Int -> Model
randomModel number = flip evalState (fromIntegral number * 0x9e3779b97f4a7c15 + 1) $ do
  let field = patternOf =<< termOver constants 1
      several most make = below most >>= \k -> replicateM (k + 1) make
      -- One or two fields and an event, the shape the guide recommends.
      stateOf part = do
        event <- oneOf ["go", "go", "turn"]
        fields <- replicateM (if event == "go" then 1 else 2) part
        pure (sequenceTerm (fields ++ [atom event]))
      numbered base sides = [Rule i ("r" ++ show i) ("random:" ++ show i) a b | (i, (a, b)) <- zip [base ..] sides]
  initial <- stateOf (termOver constants 3)
  calls <- several 5 $ do
    name <- oneOf ["f", "f", "g", "g", "even"]
    pair <- below 3
    args <- replicateM (if pair == 0 && name /= "even" then 2 else 1) field
    let left = sequenceTerm (args ++ [atom name])
    right <- if name == "even" then atom <$> oneOf ["true", "false"] else template 2 left
    pure (left, right)
  predicates <- forM ["even", "odd"] $ \name ->
    (,) (sequenceTerm [Var "S", atom "go", atom name]) . atom <$> oneOf ["true", "false"]
  -- Now and then an equation that no function name announces.
  inner <- field
  other <- oneOf $ replicate 6 [] ++
    [ [(Node "s" [Node "s" [inner]], Node "s" [atom "a"])]                         -- on a constructor
    , [(atom "b", atom "a")]                                                       -- on an atom inside any part
    , [(atom "odd", atom "even")]                                                  -- on the name of an observation
    , [(sequenceTerm [Var "X", Var "Y", atom "turn"], sequenceTerm [Var "X", atom "go"])] -- on a whole state
    , [(Var "X", Var "X")] ]                                                       -- on everything, so without end
  let eqs = numbered 0 (calls ++ predicates ++ other)
      -- Most left sides come from the state the model starts in.
      settled = either (const initial) fst (normalForm (Limits 40 3000 0 0 0) (Model initial eqs [] []) initial)
  moves <- several 4 $ do
    from <- below 9
    source <- if from < 3 then stateOf (termOver constants 2) else pure settled
    left <- case source of
      Node f xs | from < 8 -> Node f . (++ [last xs]) <$> mapM patternOf (init xs)
      _ -> pure (Var "X")
    -- Half of the fields are a call, so a step often leaves something to do.
    right <- stateOf $ below 2 >>= \plain ->
      if plain == 0 then template 2 left else (\x f -> sequenceTerm [x, atom f]) <$> template 1 left <*> oneOf ["f", "g"]
    pure (left, right)
  pure (Model initial eqs (numbered 100 moves) [])

-- The model as a file. A label that the parser made up is left out.
listing :: Model -> String
listing m = unlines $
  ("init = " ++ render (start m) ++ ".")
    : [render (lhs r) ++ " = " ++ render (rhs r) ++ "." | r <- equations m]
    ++ [ render (lhs r) ++ " --> " ++ render (rhs r) ++ "." ++ concat [" [" ++ label r ++ "]" | take 1 (label r) /= "@"]
       | r <- transitions m ]

-- ---- comparing -------------------------------------------------------------

stopOf :: Problem -> Stop
stopOf (Invalid why)
  | "ambiguous equation" `isInfixOf` why = Ambiguous
  | "did not yield a Boolean" `isInfixOf` why = NotBoolean
stopOf (Inconclusive why)
  | "equation reduction limit" `isInfixOf` why = Endless
  | "normalization work limit" `isInfixOf` why = Huge
  | "state limit" `isInfixOf` why || "step limit" `isInfixOf` why = Capped
stopOf problem = Other (show problem)

type Tally = IORef (M.Map String Int)

-- Every comparison on one model, with each matcher. The first difference
-- prints the model and fails the suite. A model takes milliseconds, so one
-- that is still going after half a minute has lost a limit: a rule that copies
-- the state for free, say, builds a term without end.
compareModel :: Tally -> Limits -> String -> [String] -> Model -> IO ()
compareModel tally lim title names m =
  timeout 30000000 everything >>= maybe (fail (title ++ " has no answer:\n" ++ listing m)) pure
  where
    everything = withVM m $ \vm -> do
      let sides model' = (start model', [(lhs r, rhs r) | r <- equations model'], [(lhs r, rhs r) | r <- transitions model'])
      unless ((sides <$> (parseClauses title (listing m) >>= validate)) == Right (sides m)) $
        fail (title ++ " does not read back as it is printed:\n" ++ listing m)
      count "models" 1
      forM_ [("ref", reference), ("vm", vm)] $ \(matcher, fn) -> do
        let eng = Engine m fn lim
            differ rows = do
              putStr (unlines ((title ++ ", --engine " ++ matcher) : rows) ++ listing m)
              fail "the SRS engine and the plain engine differ"
            agree :: (Eq a, Show a) => String -> String -> Either Stop a -> Action a -> IO ()
            agree kind which want action = do
              got <- first stopOf <$> runExceptT action
              unless (want == Left Huge || got == want) $
                differ [kind ++ " " ++ which, "plain engine: " ++ take 600 (show want), "SRS engine:   " ++ take 600 (show got)]
              count (if want == Left Huge then "too large to compare" else either show (const kind) want) 1
        agree "initial states" "" root (initialState eng)
        -- The reduction limit counts the same equations: enough is just enough.
        forM_ [n | Right (_, n) <- [normalForm lim m (start m)]] $ \n -> do
          let within k = initialState eng { limits = lim { reductions = k } }
          agree "reduction limits" ("of " ++ show n) root (within n)
          when (n > 0) $ agree "reduction limits" ("of " ++ show (n - 1)) (Left Endless) (within (n - 1))
        forM_ reached $ \t -> do
          let want = plainSteps lim m t
              ids = map (\(r, u) -> (rid r, u))
          agree "edge lists" ("from " ++ render t) (ids <$> want) (ids <$> successors eng t)
          count "edges" (length (concat want))
          count "edges still to rewrite" $
            length [() | (_, u) <- results (transitions m) t, Right (_, n) <- [normalForm lim m u], n > 0]
          forM_ names $ \name ->
            agree "observations" (name ++ " at " ++ render t) (plainObserve lim m t name) (observe eng t name)
        agree "graphs" "" graph $
          (\g -> [(termAt v, [(rid r, j) | (r, j) <- outgoing v]) | v <- IM.elems g]) <$> explore eng
        agree "runs" "" ((: []) . render <$> final) (simulate eng Nothing)
        -- A sample has no plain counterpart to equal, but each of its lines must be
        -- an edge the plain engine allows, and it may stop only where it must.
        sample <- runExceptT (simulate eng (Just 7))
        forM_ [(t, rows) | Right t <- [root], Right (_ : rows) <- [sample]] $ \(t0, rows) -> do
          let follow t i (row : rest) = case (rest, plainSteps lim m t) of
                ([], Right []) | row == "terminal" -> pure ()
                ([], Right (_ : _)) | row == "sample limit" && i == steps lim -> pure ()
                (_ : _, Right next)
                  | [u] <- [u | (r, u) <- next, row == unwords [show (i + 1), show (rid r), "[" ++ label r ++ "]", render u]] ->
                      follow u (i + 1) rest
                (_, Left Huge) -> pure ()
                _ -> differ ("trace, not a possible line: " : row : rows)
              follow _ _ [] = differ ("trace without an ending" : rows)
          unless (take 1 rows == ["0 init " ++ render t0]) (differ ("trace starts elsewhere" : rows))
          follow t0 (0 :: Int) (drop 1 rows)
          count "traces" 1
    count what n = modifyIORef' tally (M.insertWith (+) what n)
    root = fst <$> normalForm lim m (start m)
    graph = plainGraph lim m
    final = plainRun lim m
    -- The states to look at one by one, also when the whole graph has no end.
    reached = take (states lim) (either (const []) (\t -> walk [t] [t]) root)
    walk _ [] = []
    walk known (t : queue) = t : walk (known ++ new) (queue ++ new)
      where new = nub [u | (_, u) <- concat (plainSteps lim m t), u `notElem` known]

modelFiles :: IO [(FilePath, Model)]
modelFiles = fmap concat $ forM ["examples/srs", "models"] $ \dir -> do
  files <- sort . filter ((== ".srs") . takeExtension) <$> listDirectory dir
  fmap concat $ forM files $ \file -> loadModel (dir </> file) >>= \loaded -> case loaded of
    Right m -> pure [(dir </> file, m)]
    Left "missing init" -> pure [] -- rules for other models to import
    Left why -> fail (dir </> file ++ ": " ++ why)

main :: IO ()
main = do
  models <- maybe 1500 read <$> lookupEnv "SRS_MODELS"
  tally <- newIORef M.empty
  let report what = do
        counts <- atomicModifyIORef' tally ((,) M.empty)
        putStrLn (what ++ ", both matchers agree: " ++ intercalate ", " [show n ++ " " ++ kind | (kind, n) <- M.toList counts])
        pure counts
  forM_ [1 .. models] $ \i ->
    compareModel tally (Limits 40 3000 8 8 0) ("random model " ++ show i) ["even", "odd"] (randomModel i)
  counts <- report "random models"
  -- Models in which nothing happens would agree too. Each floor is about half
  -- of what the usual number of models reaches.
  when (models >= (1500 :: Int)) $ forM_
    [ ("edges", 5000), ("edges still to rewrite", 1400), ("observations", 6000), ("reduction limits", 1200)
    , ("graphs", 800), ("runs", 500), ("Ambiguous", 250), ("NotBoolean", 2000), ("Endless", 1000) ] $ \(kind, least) ->
      let n = M.findWithDefault 0 kind counts
       in unless (n >= least) (fail ("only " ++ show n ++ " " ++ kind ++ ": the random models have become too plain"))
  files <- modelFiles
  unless (length files >= 10) (fail "the model files are missing: run this from the root of the repository")
  forM_ files $ \(file, m) ->
    compareModel tally defaults { states = 400, steps = 400 } file (S.toAscList (S.unions (map (atoms . snd) (properties m)))) m
  () <$ report "model files"
