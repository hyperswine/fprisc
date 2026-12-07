-- Codegen.Bounds: structured segment analysis over a final selected
-- stream (docs/2026-10-21-NATIVE-IR-CONTRACTS.md, "Bounds, consumers and
-- compatibility strategy", items 2 and 3).
--
-- The metric is `native-insns-v1`: the maximum number of target
-- instructions on any path between two consecutive safepoint boundaries
-- (the entry fuel tick, an inlined tick, a call to a generated function
-- whose entry ticks, a tail transfer to one), counted on the stream as it
-- is printed, after placement, frame expansion and every pseudo's
-- expansion.  Calls into C are counted separately (`ccalls`) and bound
-- nothing here: their cost is the runtime's.  A cycle with no boundary is
-- UNBOUNDED, loudly.
--
-- It is not the retired `# wcet:` metric, which counted shared-RISC lines
-- on the retired slot generator's emission.
-- Neither is elapsed time.
module Codegen.Bounds (Tok (..), Flow (..), Report (..), analyse, reportLine, tickWeights) where

import Data.List (foldl', isPrefixOf, mapAccumL)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

data Flow
  = FNext -- falls through
  | FCond [String] -- may go to these labels, else falls through
  | FJump String -- always
  | FExit -- leaves the function
  deriving (Eq, Show)

data Tok
  = TLabel String
  | TIns
      { tCost :: Int, -- target instructions this item prints
        tFlow :: Flow,
        tReset :: Bool, -- its last instruction is a safepoint boundary
        tCCalls :: Int -- calls into C inside it
      }
  deriving (Eq, Show)

data Report = Report
  { rSegMax :: Maybe Int, -- Nothing: UNBOUNDED
    rExitTail :: Maybe Int, -- the longest run from a boundary to an exit
    rCCalls :: Int
  }
  deriving (Eq, Show)

reportLine :: String -> Report -> String
reportLine name r =
  "# native-insns-v1: " ++ name ++ " segmax=" ++ bound (rSegMax r) ++ " exittail=" ++ bound (rExitTail r) ++ " ccalls=" ++ show (rCCalls r)
  where
    bound = maybe "UNBOUNDED" show

data Blk = Blk
  { bRuns :: (Int, [Int]), -- entry cost followed by one run for each boundary
    bSuccs :: [String],
    bExit :: Bool
  }

-- Final-stream control flow is shared by both cost interpretations. A transfer
-- ends its block even when the following instruction has no source label.
data StreamBlock a = StreamBlock String [a] [String] Bool

streamBlocks :: (a -> Tok) -> [a] -> Maybe [StreamBlock a]
streamBlocks token items
  | length labels /= S.size labelSet || S.member "%entry" labelSet = Nothing
  | any invalid toks = Nothing
  | otherwise = Just (split "%entry" [] (zip [0 :: Int ..] items))
  where
    toks = map token items
    labels = [l | TLabel l <- toks]
    labelSet = S.fromList labels
    invalid (TLabel _) = False
    invalid (TIns cost flow _ calls) = cost < 0 || calls < 0 || any (`S.notMember` labelSet) (targets flow)
    targets (FCond ls) = ls
    targets (FJump l) = [l]
    targets _ = []
    prefix = freshPrefix (0 :: Int)
    freshPrefix n =
      let p = "%bound" ++ show n ++ ":"
       in if any (isPrefixOf p) labels then freshPrefix (n + 1) else p
    split name acc [] = [StreamBlock name (reverse acc) [] True]
    split name acc ((i, item) : rest) = case token item of
      TLabel l -> StreamBlock name (reverse acc) [l] False : split l [] rest
      TIns _ FNext _ _ -> split name (item : acc) rest
      TIns _ flow _ _ ->
        let next = prefix ++ show i
            succs = targets flow ++ [next | FCond _ <- [flow]]
         in StreamBlock name (reverse (item : acc)) succs (flow == FExit) : split next [] rest

-- Fold paths to the next boundary. Each metric supplies its local cost
-- rule and cuts outgoing edges where its own boundary occurs. Nothing
-- means a path can loop before reaching that boundary.
boundaryPaths :: [String] -> (String -> ([String], [a] -> a)) -> String -> Maybe a
boundaryPaths names describe = (table M.!)
  where
    table = foldl' (\memo name -> fst (visit S.empty memo name)) M.empty names
    visit active memo name
      | Just result <- M.lookup name memo = (memo, result)
      | S.member name active = (memo, Nothing)
      | otherwise =
          let (edges, combine) = describe name
              active' = S.insert name active
              (memo', costs) = mapAccumL (visit active') memo edges
              result = combine <$> sequence costs
           in (M.insert name result memo', result)

longest :: [Int] -> Int
longest = foldl' max 0

-- Charge an instruction either before a boundary (safepoint report) or
-- after it (fuel tick). A missing boundary continues the current run.
costRuns :: (a -> (Int, Maybe Int)) -> [a] -> (Int, [Int])
costRuns charge = go 0
  where
    go n [] = (n, [])
    go n (item : rest) = case charge item of
      (before, Nothing) -> let total = n + before in total `seq` go total rest
      (before, Just after) ->
        let (next, later) = go after rest
         in (n + before, next : later)

-- Only the last run crosses the block boundary.
extendLast :: Int -> [Int] -> [Int]
extendLast _ [] = []
extendLast extra [cost] = [cost + extra]
extendLast extra (cost : rest) = cost : extendLast extra rest

analyse :: [Tok] -> Report
analyse toks = case streamBlocks id toks of
  Nothing -> Report Nothing Nothing ccalls
  Just blocks -> reportBlocks ccalls blocks
  where
    ccalls = sum [tCCalls t | t@TIns {} <- toks]

reportBlocks :: Int -> [StreamBlock Tok] -> Report
reportBlocks ccalls blocks = Report segMax exitTail ccalls
  where
    names = [l | StreamBlock l _ _ _ <- blocks]
    bmap = M.fromList [(l, Blk (costRuns charge ins) succs exits) | StreamBlock l ins succs exits <- blocks]
    charge t = (tCost t, if tReset t then Just 0 else Nothing)
    maxFrom = boundaryPaths names $ \l ->
      let b = bmap M.! l
          (cost, after) = bRuns b
       in (if null after then bSuccs b else [], (cost +) . longest)
    boundedBlocks = [(b, costs) | b <- M.elems bmap, let costs = snd (bRuns b), not (null costs)]
    afterResets = concat <$> mapM extend boundedBlocks
      where
        extend (b, costs) = do
          following <- longest <$> mapM maxFrom (bSuccs b)
          pure (extendLast following costs)
    segMax = do
      entry <- maxFrom "%entry"
      rest <- afterResets
      pure (maximum (entry : rest))
    -- the longest run from a block's start to an exit with no boundary on the way
    tailFrom = boundaryPaths names $ \l ->
      let b = bmap M.! l
       in case bRuns b of
            (cost, []) -> (bSuccs b, exitCost b cost)
            _ -> ([], const Nothing)
    -- No boundary-free path to an exit is distinct from one costing zero.
    exitCost b cost successors = case [0 | bExit b] ++ [v | Just v <- successors] of
      [] -> Nothing
      xs -> Just (cost + maximum xs)
    tailOf (b, costs) = exitCost b (last costs) <$> mapM tailFrom (bSuccs b)
    exitTail = do
      _ <- segMax
      starts <- sequence (tailFrom "%entry" : map tailOf boundedBlocks)
      pure (longest [v | Just v <- starts])

-- The weight of each fuel tick (docs/2026-11-11-WEIGHTED-TICKS.md): the
-- largest number of target instructions the function itself can execute
-- from that tick, the tick's own item included, to the next tick or to an
-- exit.  A call is transparent: the callee charges its own instructions at
-- its own ticks, and the instructions after the call return are this
-- function's, covered by the tick before the call.  The instructions
-- between the function's first instruction and the first tick it reaches
-- (the prologue, the stack check) have no tick before them, so every tick
-- reachable from the entry without crossing another one carries them too.
--
-- The stream is the one `analyse` reads, each item paired with whether it
-- is a tick.  The result has one weight per tick, in stream order; Nothing
-- when some cycle has no tick in it (the function is UNBOUNDED for
-- `analyse` as well, and keeps unit ticks).
tickWeights :: [(Tok, Bool)] -> Maybe [Int]
tickWeights marked = streamBlocks fst marked >>= weightsFor

weightsFor :: [StreamBlock (Tok, Bool)] -> Maybe [Int]
weightsFor blocks = do
  prefix <- startOf "%entry"
  concat <$> mapM (weights prefix) blocks
  where
    names = [l | StreamBlock l _ _ _ <- blocks]
    summaries = M.fromList [(l, (costRuns charge ins, succs)) | StreamBlock l ins succs _ <- blocks]
    charge (t, True) = (0, Just (tCost t))
    charge (t, False) = (tCost t, Nothing)
    startOf = boundaryPaths names $ \l ->
      let ((cost, ticks), succs) = summaries M.! l
       in (if null ticks then succs else [], (cost +) . longest)
    weights prefix (StreamBlock l _ _ _) = case summaries M.! l of
      ((_, []), _) -> Just []
      ((_, first : rest), succs) -> do
        following <- longest <$> mapM startOf succs
        let costs = (first + if S.member l firsts then prefix else 0) : rest
        pure (extendLast following costs)
    -- Only the first tick reached along each entry path carries the prologue.
    firsts = reach S.empty S.empty ["%entry"]
      where
        reach _ acc [] = acc
        reach seen acc (l : rest)
          | S.member l seen = reach seen acc rest
          | otherwise = case summaries M.! l of
              ((_, []), succs) -> reach seen' acc (succs ++ rest)
              _ -> reach seen' (S.insert l acc) rest
          where seen' = S.insert l seen
